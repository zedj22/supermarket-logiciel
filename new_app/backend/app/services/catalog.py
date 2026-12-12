"""Catalog services: products and categories (Phase 5).

Business orchestration, validation beyond schema constraints, and
transaction boundaries. Archive (soft-delete) is the default removal
path. An explicit permanent (hard) delete exists for variants and
selling/purchase units, but ONLY when no historical or operational
record references the row — see each service's ``_blocking_references``
for the exhaustive foreign-key inventory.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timezone
from decimal import Decimal
from typing import Any, Sequence

import structlog
from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app.core.exceptions import (
    BusinessRuleError,
    ConflictError,
    NotFoundError,
    ValidationError,
)
from app.domain.barcode import generate_internal_ean13
from app.domain.packaging import (
    PackagingError,
    PackagingState,
    PurchaseUnitDef,
    receive_packages,
    sell_base_units,
)
from app.domain.packaging import sell_packages as sell_pkg
from app.domain.unit_conversions import (
    base_to_selling_available,
    effective_unit_price,
    to_decimal,
)
from app.models.catalog import (
    Category,
    PackItem,
    Product,
    ProductBarcode,
    ProductPurchaseUnit,
    ProductSellingUnit,
    ProductStockPackage,
    ProductVariant,
)
from app.models.enums import StockMovementType
from app.models.facturation import InvoiceDocumentLine
from app.models.inventory import InventoryMovement
from app.models.purchase import PurchaseLine
from app.models.return_doc import ReturnLine
from app.models.sale import SaleLine
from app.repositories.catalog import (
    DEFAULT_SEARCH_LIMIT,
    CategoryRepository,
    ProductBarcodeRepository,
    ProductRepository,
    ProductVariantRepository,
    PurchaseUnitRepository,
    SellingUnitRepository,
    StockPackageRepository,
)
from app.schemas.catalog import (
    BarcodeLookupResponse,
    CategoryCreateRequest,
    CategoryUpdateRequest,
    PackagingStateResponse,
    ProductBarcodesReplaceRequest,
    ProductCreateRequest,
    ProductUpdateRequest,
    ProductVariantCreateRequest,
    ProductVariantUpdateRequest,
    PurchaseUnitCreateRequest,
    PurchaseUnitResponse,
    PurchaseUnitUpdateRequest,
    SellingUnitCreateRequest,
    SellingUnitUpdateRequest,
    SellingUnitResponse,
)
from app.services.base import BaseService

logger = structlog.get_logger(__name__)

VALID_STATUS_FILTERS = frozenset({"active", "archived", "all"})

#: Automatic barcode generation: how many distinct codes one create may try
#: before giving up.  A collision needs two simultaneous creations to draw
#: the same 11 random digits (10^11 space), so even a handful of attempts is
#: astronomically safe; the bound exists so a bug can never loop forever.
MAX_BARCODE_ATTEMPTS = 10
BARCODE_GENERATION_FAILED_CODE = "BARCODE_GENERATION_FAILED"
BARCODE_GENERATION_FAILED_KEY = "errors.barcodeGenerationFailed"


def _is_barcode_conflict(exc: ConflictError) -> bool:
    """True when [exc] is the unique-barcode race the retry loop exists for."""
    details = exc.details if isinstance(exc.details, dict) else {}
    return bool(details.get("barcode")) or details.get("kind") == "unique"


def normalise_barcode(value: str | None) -> str | None:
    """One definition of "the operator supplied no barcode".

    ``None``, ``""`` and whitespace-only input all mean *missing*: they must
    trigger automatic generation, never be stored, and never be mistaken for
    a hand-typed code.  A real value is returned stripped, which is what the
    request schemas already do — this second pass makes the SERVICE
    authoritative too, so no caller (a future import, a transfer, a request
    model built by hand) can save an empty barcode or defeat generation by
    sending blanks.
    """
    if value is None:
        return None
    stripped = value.strip()
    return stripped or None


def _normalize_status(status: str) -> str:
    normalized = (status or "active").strip().lower()
    if normalized not in VALID_STATUS_FILTERS:
        raise ValidationError(
            message="status must be one of: active, archived, all",
            details={"status": status},
        )
    return normalized


def _reference_count(db: Session, model: Any, column: Any, entity_id: uuid.UUID) -> int:
    """Count rows in ``model`` whose ``column`` points at ``entity_id``."""
    return (
        db.scalar(
            select(func.count()).select_from(model).where(column == entity_id)
        )
        or 0
    )


# ---------------------------------------------------------------------------
# TASK 5 — Variants XOR selling units (approved business rule)
#
# A product is EITHER a variant product (S/M/L, 500g/1kg, …) OR a
# selling-unit product (Piece/Box/Carton) — never both. Archived rows
# (archived_at IS NOT NULL) are historical records the data model
# explicitly distinguishes, so they never block the other category.
# ---------------------------------------------------------------------------

VARIANTS_EXCLUSIVE_CODE = "PRODUCT_VARIANTS_EXCLUSIVE"
VARIANTS_EXCLUSIVE_MESSAGE_KEY = "errors.productVariantsExclusive"

# ONE selling unit per product (replacement requires deleting the current one).
SELLING_UNIT_LIMIT_CODE = "SELLING_UNIT_LIMIT"
SELLING_UNIT_LIMIT_MESSAGE_KEY = "errors.sellingUnitLimit"


def _lock_product_row(db: Session, product_id: uuid.UUID) -> None:
    """Take the product row lock (SELECT … FOR UPDATE).

    Serializes concurrent child creation for ONE product: a variant
    create and a selling-unit create racing on the same product both
    lock this row, so the second request validates against the first
    one's committed state and is rejected. No global locks.
    """
    db.execute(
        select(Product.id).where(Product.id == product_id).with_for_update()
    )


def _active_variant_count(db: Session, product_id: uuid.UUID) -> int:
    return int(
        db.scalar(
            select(func.count())
            .select_from(ProductVariant)
            .where(
                ProductVariant.product_id == product_id,
                ProductVariant.archived_at.is_(None),
            )
        )
        or 0
    )


def _active_selling_unit_count(db: Session, product_id: uuid.UUID) -> int:
    return int(
        db.scalar(
            select(func.count())
            .select_from(ProductSellingUnit)
            .where(
                ProductSellingUnit.product_id == product_id,
                ProductSellingUnit.archived_at.is_(None),
            )
        )
        or 0
    )


class CategoryService(BaseService):
    """Application service for category master data."""

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = CategoryRepository(db)

    def list(
        self,
        *,
        page: int = 1,
        page_size: int = 100,
        search: str | None = None,
        status: str = "all",
        sort_by: str = "sort_order",
        sort_order: str = "asc",
    ) -> tuple[list[tuple[Category, int]], int]:
        status = _normalize_status(status)
        return self.repo.list_with_counts(
            page=page,
            page_size=page_size,
            search=search,
            status=status,
            sort_by=sort_by,
            sort_order=sort_order,
        )

    def get(self, category_id: uuid.UUID) -> Category:
        return self.repo.get_by_id_or_none(category_id)

    def _ensure_name_available(
        self, name: str, exclude_id: uuid.UUID | None = None
    ) -> None:
        if self.repo.name_exists(name, exclude_id=exclude_id):
            raise ConflictError(
                message="A category with this name already exists",
                details={"name": name},
            )

    def _ensure_parent_valid(
        self,
        parent_id: uuid.UUID | None,
        exclude_id: uuid.UUID | None = None,
    ) -> None:
        if parent_id is None:
            return
        if exclude_id is not None and parent_id == exclude_id:
            raise ValidationError(
                message="A category cannot be its own parent",
                details={"parent_id": str(parent_id)},
            )
        parent = self.repo.get_by_id(parent_id)
        if parent is None:
            raise ValidationError(
                message="Parent category not found",
                details={"parent_id": str(parent_id)},
            )

    def create(self, request: CategoryCreateRequest) -> Category:
        self._ensure_name_available(request.name)
        self._ensure_parent_valid(request.parent_id)

        with self.transaction():
            category = Category(
                name=request.name,
                parent_id=request.parent_id,
                sort_order=request.sort_order,
            )
            self.repo.create(category)
        logger.info("category_created", category_id=str(category.id), name=category.name)
        return category

    def update(
        self, category_id: uuid.UUID, request: CategoryUpdateRequest
    ) -> Category:
        category = self.get(category_id)
        updates: dict[str, Any] = request.model_dump(exclude_unset=True)

        if "name" in updates and updates["name"] != category.name:
            self._ensure_name_available(updates["name"], exclude_id=category_id)
        if "parent_id" in updates:
            self._ensure_parent_valid(
                updates["parent_id"], exclude_id=category_id
            )

        with self.transaction():
            for key, value in updates.items():
                setattr(category, key, value)
        logger.info("category_updated", category_id=str(category.id))
        return category

    def archive(self, category_id: uuid.UUID) -> Category:
        """Soft-archive a category. Product links are preserved."""
        category = self.get(category_id)
        if category.archived_at is None:
            with self.transaction():
                category.archived_at = datetime.now(timezone.utc)
            logger.info("category_archived", category_id=str(category.id))
        return category


class ProductService(BaseService):
    """Application service for product master data."""

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = ProductRepository(db)
        self.categories = CategoryRepository(db)
        self.barcodes = ProductBarcodeRepository(db)

    def list(
        self,
        *,
        page: int = 1,
        page_size: int = 40,
        search: str | None = None,
        category_id: uuid.UUID | None = None,
        status: str = "active",
        sort_by: str = "name",
        sort_order: str = "asc",
        exclude_ids: list[uuid.UUID] | None = None,
    ) -> tuple[Sequence[Product], int]:
        status = _normalize_status(status)
        return self.repo.list_products(
            page=page,
            page_size=page_size,
            search=search,
            category_id=category_id,
            status=status,
            sort_by=sort_by,
            sort_order=sort_order,
            exclude_ids=exclude_ids,
        )

    def get(self, product_id: uuid.UUID) -> Product:
        return self.repo.get_by_id_or_none(product_id)

    def search(
        self,
        *,
        text: str | None = None,
        barcode: str | None = None,
        include_archived: bool = False,
        limit: int = DEFAULT_SEARCH_LIMIT,
        exclude_ids: list[uuid.UUID] | None = None,
    ) -> tuple[Sequence[Product], int]:
        return self.repo.search(
            text=text,
            barcode=barcode,
            include_archived=include_archived,
            limit=limit,
            exclude_ids=exclude_ids,
        )

    def list_low_stock(
        self,
        *,
        page: int = 1,
        page_size: int = 40,
        threshold: Decimal | None = None,
    ) -> tuple[Sequence[Product], int]:
        return self.repo.list_low_stock(
            page=page, page_size=page_size, threshold=threshold
        )

    def _ensure_barcode_available(
        self, barcode: str | None, exclude_id: uuid.UUID | None = None
    ) -> None:
        """The MAIN barcode must be unique across every product barcode.

        A main barcode that equals another product's SECONDARY code would
        make one scan ambiguous, so both namespaces are checked here.
        """
        if not barcode:
            return
        if self.repo.barcode_exists(barcode, exclude_id=exclude_id):
            raise ConflictError(
                message="A product with this barcode already exists",
                details={"barcode": barcode},
            )
        if self.barcodes.exists(barcode, exclude_product_id=exclude_id):
            raise ConflictError(
                message="This barcode is already assigned to a product",
                details={"barcode": barcode},
            )

    def _ensure_additional_barcodes_available(
        self,
        barcodes: list[str],
        *,
        primary: str | None,
        product_id: uuid.UUID | None = None,
    ) -> None:
        """Every additional code must resolve to exactly one product.

        Rejected: the product's own main barcode (one code, one role), and
        any code already carried by a different product — as main or as
        secondary. `product_id` is the product being edited, so its own
        existing secondary rows never block re-saving the same set.
        """
        for code in barcodes:
            if primary and code == primary:
                raise ConflictError(
                    message=(
                        "A barcode cannot be both the main and an "
                        "additional barcode of the same product"
                    ),
                    details={"barcode": code},
                )
            if self.repo.barcode_exists(code, exclude_id=product_id):
                raise ConflictError(
                    message="A product with this barcode already exists",
                    details={"barcode": code},
                )
            if self.barcodes.exists(code, exclude_product_id=product_id):
                raise ConflictError(
                    message="This barcode is already assigned to a product",
                    details={"barcode": code},
                )

    def _barcode_taken_by_any_article(self, barcode: str) -> bool:
        """True when ANY scannable record already carries [barcode].

        A product barcode is not unique in a vacuum: the POS resolves a scan
        through selling unit → variant → product, so a generated code that
        already belongs to a selling unit or variant would make the scanner
        open the wrong article.  Purchase units are included for the same
        reason (they are scanned on receipts).
        """
        return bool(
            self.repo.barcode_exists(barcode)
            or ProductVariantRepository(self.db).barcode_exists(barcode)
            or SellingUnitRepository(self.db).barcode_exists(barcode)
            or PurchaseUnitRepository(self.db).barcode_exists(barcode)
        )

    def _generate_unique_barcode(
        self, avoid: frozenset[str] = frozenset()
    ) -> str:
        """A checksum-valid internal EAN-13 not used by any existing article.

        This is a *pre-check* only — two concurrent creates can still pick
        the same code between the check and the insert, which the unique
        index then rejects; :meth:`create` catches that and retries.
        """
        for _ in range(MAX_BARCODE_ATTEMPTS):
            candidate = generate_internal_ean13()
            if candidate not in avoid and not self._barcode_taken_by_any_article(
                candidate
            ):
                return candidate
        raise BusinessRuleError(
            message=(
                "Could not generate a unique barcode for this product. "
                "Please try again."
            ),
            details={"attempts": MAX_BARCODE_ATTEMPTS},
            code=BARCODE_GENERATION_FAILED_CODE,
            message_key=BARCODE_GENERATION_FAILED_KEY,
        )

    def _ensure_category_usable(self, category_id: uuid.UUID | None) -> None:
        """Category must exist; archived categories reject new products."""
        if category_id is None:
            return
        category = self.categories.get_by_id(category_id)
        if category is None:
            raise ValidationError(
                message="Category not found",
                details={"category_id": str(category_id)},
            )
        if category.archived_at is not None:
            raise BusinessRuleError(
                message="Cannot assign a product to an archived category",
                details={"category_id": str(category_id)},
            )

    def create(self, request: ProductCreateRequest) -> Product:
        """Create a product, optionally with staged children, atomically.

        Children (variants / selling units / purchase units) are created in
        the SAME transaction as the product. Any child validation failure
        rolls back the product — never a half-created catalog entry.

        Barcode: a code the operator typed is used verbatim and is never
        replaced. When none was given, a checksum-valid internal EAN-13 is
        generated, proven unused by every scannable article and stored on the
        product, so the article is immediately scannable and printable.
        Generation failure is a 4xx — a product is never saved without it.
        """
        self._ensure_category_usable(request.category_id)
        requested_barcode = normalise_barcode(request.barcode)
        self._ensure_barcode_available(requested_barcode)
        additional_barcodes = list(request.barcodes or [])
        self._ensure_additional_barcodes_available(
            additional_barcodes, primary=requested_barcode
        )

        product_fields = request.model_dump(
            exclude={
                "variants",
                "selling_units",
                "purchase_units",
                "barcode",
                "barcodes",
                # Request-only flag (purchase quick-create): not a column.
                "create_mode",
            }
        )
        # Purchase quick-create may omit the selling price. The column is NOT
        # NULL and 0 is the catalog's "not configured" value — no price is
        # invented, and the purchase line (not this row) supplies the real
        # figures at receipt.
        if product_fields.get("price") is None:
            product_fields["price"] = Decimal("0")
        variants = list(request.variants or [])
        selling_units = list(request.selling_units or [])
        purchase_units = list(request.purchase_units or [])

        # Validate staged children BEFORE opening the transaction so clear
        # 4xx errors surface without touching the DB.
        self._validate_staged_children(variants, selling_units, purchase_units)

        avoid = frozenset(additional_barcodes)
        barcode = requested_barcode or self._generate_unique_barcode(avoid)
        # A typed barcode is never retried (the conflict is the operator's to
        # resolve); a generated one is redrawn when the unique index rejects
        # it, which is exactly the concurrent-create race.
        attempts = 1 if requested_barcode else MAX_BARCODE_ATTEMPTS
        for attempt in range(attempts):
            try:
                product = self._persist_new_product(
                    request,
                    product_fields,
                    barcode,
                    variants,
                    selling_units,
                    purchase_units,
                    additional_barcodes,
                )
            except ConflictError as exc:
                if requested_barcode or not _is_barcode_conflict(exc):
                    raise
                logger.warning(
                    "product_barcode_collision",
                    barcode=barcode,
                    attempt=attempt + 1,
                )
                barcode = self._generate_unique_barcode(
                    frozenset(additional_barcodes)
                )
                continue
            break
        else:
            raise BusinessRuleError(
                message=(
                    "Could not generate a unique barcode for this product. "
                    "Please try again."
                ),
                details={"attempts": MAX_BARCODE_ATTEMPTS},
                code=BARCODE_GENERATION_FAILED_CODE,
                message_key=BARCODE_GENERATION_FAILED_KEY,
            )

        logger.info(
            "product_created",
            product_id=str(product.id),
            name=product.name,
            barcode=product.barcode,
            variants=len(variants),
            selling_units=len(selling_units),
            purchase_units=len(purchase_units),
            barcodes=len(additional_barcodes),
        )

        # Phase 7: seed an ADJUSTMENT movement for create-with-quantity so
        # stock is movement-audited from the first write (PMP already seeded).
        if product.quantity and float(product.quantity) > 0:
            from app.services.inventory import InventoryService

            InventoryService(self.db).seed_initial_stock(product)

        return product

    def _persist_new_product(
        self,
        request: ProductCreateRequest,
        product_fields: dict[str, Any],
        barcode: str,
        variants: list[Any],
        selling_units: list[Any],
        purchase_units: list[Any],
        additional_barcodes: list[str],
    ) -> Product:
        """One insert attempt: product + its staged children, one transaction."""
        with self.transaction():
            product = Product(**product_fields, barcode=barcode)
            # Phase 7: seed PMP from nominal cost at create (updated by receipts).
            product.avg_cost = float(request.cost or 0)
            self.repo.create(product)
            self.db.flush()  # assign product.id for child FKs

            # Secondary barcodes commit with the product: a rejected code
            # rolls back the product too (never a half-created entry).
            for code in additional_barcodes:
                self.db.add(
                    ProductBarcode(product_id=product.id, barcode=code)
                )

            for v in variants:
                self.db.add(
                    ProductVariant(
                        product_id=product.id,
                        name=v.name,
                        barcode=v.barcode,
                        sku=v.sku,
                        price=v.price,
                        cost=v.cost,
                        quantity=v.quantity,
                    )
                )

            base_seen = False
            for su in selling_units:
                is_base = su.is_base_unit
                if not is_base and su.multiplier == 1 and not base_seen:
                    # First unit with multiplier 1 becomes base implicitly
                    # (matches SellingUnitService.create).
                    is_base = True
                if is_base:
                    if su.multiplier != 1:
                        raise ValidationError(
                            message="Base unit multiplier must be 1",
                            details={"multiplier": str(su.multiplier)},
                        )
                    if base_seen:
                        raise ConflictError(
                            message="Product already has a base selling unit",
                            details={"product_id": str(product.id)},
                        )
                    base_seen = True
                self.db.add(
                    ProductSellingUnit(
                        product_id=product.id,
                        name=su.name,
                        unit_type=su.unit_type,
                        multiplier=su.multiplier,
                        barcode=su.barcode,
                        selling_price=su.selling_price,
                        is_base_unit=is_base,
                    )
                )

            default_seen = False
            for pu in purchase_units:
                is_default = pu.is_default
                if is_default and default_seen:
                    # Only the first staged default wins (matches service).
                    is_default = False
                if is_default:
                    default_seen = True
                self.db.add(
                    ProductPurchaseUnit(
                        product_id=product.id,
                        name=pu.name,
                        unit_type=pu.unit_type,
                        multiplier=pu.multiplier,
                        barcode=pu.barcode,
                        is_default=is_default,
                    )
                )
        return product

    def _validate_staged_children(
        self,
        variants: list[Any],
        selling_units: list[Any],
        purchase_units: list[Any],
    ) -> None:
        """Raise 4xx for duplicate names/barcodes among staged children."""
        # TASK 5 XOR: a product is EITHER variant-based OR selling-unit
        # based — staging both kinds in one create would build a product
        # that violates the rule, so it is rejected before any DB write.
        if variants and selling_units:
            raise BusinessRuleError(
                message=(
                    "A product cannot have both variants and selling units. "
                    "Create the product with children of only one kind."
                ),
                details={
                    "variants": len(variants),
                    "selling_units": len(selling_units),
                },
                code=VARIANTS_EXCLUSIVE_CODE,
                message_key=VARIANTS_EXCLUSIVE_MESSAGE_KEY,
            )
        v_names = [v.name for v in variants]
        if len(v_names) != len(set(v_names)):
            raise ConflictError(
                message="Duplicate variant name in staged children",
                details={"field": "variants"},
            )
        v_barcodes = [v.barcode for v in variants if v.barcode]
        if len(v_barcodes) != len(set(v_barcodes)):
            raise ConflictError(
                message="Duplicate variant barcode in staged children",
                details={"field": "variants"},
            )

        su_names = [s.name for s in selling_units]
        if len(su_names) != len(set(su_names)):
            raise ConflictError(
                message="Duplicate selling unit name in staged children",
                details={"field": "selling_units"},
            )
        su_barcodes = [s.barcode for s in selling_units if s.barcode]
        if len(su_barcodes) != len(set(su_barcodes)):
            raise ConflictError(
                message="Duplicate selling unit barcode in staged children",
                details={"field": "selling_units"},
            )
        # ONE selling unit per product — enforced atomically with the
        # product insert (no separate create request can race it).
        if len(selling_units) > 1:
            raise ConflictError(
                message=(
                    "A product can have only one selling unit. "
                    "Delete the existing selling unit before adding "
                    "a new one."
                ),
                details={
                    "field": "selling_units",
                    "selling_units": len(selling_units),
                },
                code=SELLING_UNIT_LIMIT_CODE,
                message_key=SELLING_UNIT_LIMIT_MESSAGE_KEY,
            )
        # At most one explicit base flag among staged units.
        explicit_bases = sum(1 for s in selling_units if s.is_base_unit)
        if explicit_bases > 1:
            raise ConflictError(
                message="Only one base selling unit is allowed",
                details={"field": "selling_units"},
            )

        pu_names = [p.name for p in purchase_units]
        if len(pu_names) != len(set(pu_names)):
            raise ConflictError(
                message="Duplicate purchase unit name in staged children",
                details={"field": "purchase_units"},
            )
        pu_barcodes = [p.barcode for p in purchase_units if p.barcode]
        if len(pu_barcodes) != len(set(pu_barcodes)):
            raise ConflictError(
                message="Duplicate purchase unit barcode in staged children",
                details={"field": "purchase_units"},
            )

    def update(
        self, product_id: uuid.UUID, request: ProductUpdateRequest
    ) -> Product:
        product = self.get(product_id)
        updates: dict[str, Any] = request.model_dump(exclude_unset=True)

        # Additional barcodes. `None`/absent = preserve (partial update);
        # an explicit list replaces the secondary set exactly.
        replace_barcodes = updates.pop("barcodes", None)

        if "barcode" in updates:
            # An edit never invents a barcode, and a blank/None field is not a
            # request to destroy one: an existing code (auto-generated or
            # typed) survives any edit that does not supply a real replacement.
            new_barcode = normalise_barcode(updates["barcode"])
            if new_barcode is None:
                updates.pop("barcode")
            elif new_barcode != product.barcode:
                updates["barcode"] = new_barcode
                self._ensure_barcode_available(
                    new_barcode, exclude_id=product_id
                )
                # The code already identifies this product as a secondary;
                # promoting it must not leave it in both roles at once —
                # unless this same request removes it from the set.
                if (
                    new_barcode
                    and new_barcode in self.barcodes.codes_for_product(product_id)
                    and (
                        replace_barcodes is None
                        or new_barcode in replace_barcodes
                    )
                ):
                    raise ConflictError(
                        message=(
                            "This barcode is already an additional barcode "
                            "of the product; remove it there first"
                        ),
                        details={"barcode": new_barcode},
                    )
        if "category_id" in updates and updates["category_id"] != product.category_id:
            self._ensure_category_usable(updates["category_id"])

        if replace_barcodes is not None:
            self._ensure_additional_barcodes_available(
                replace_barcodes,
                primary=updates["barcode"]
                if "barcode" in updates
                else product.barcode,
                product_id=product_id,
            )

        # Phase 7 PMP: while the average still MIRRORS the nominal cost no
        # receipt has ever priced this stock, so editing `cost` reseeds it —
        # the same rule `create` applies. Once receipts own the average a
        # cost edit never rewrites it (that would invent a new PMP).
        pmp_still_nominal = to_decimal(product.avg_cost) == to_decimal(
            product.cost
        )

        with self.transaction():
            for key, value in updates.items():
                setattr(product, key, value)
            if "cost" in updates and pmp_still_nominal:
                product.avg_cost = float(to_decimal(product.cost))
            if replace_barcodes is not None:
                self.barcodes.replace_for_product(product_id, replace_barcodes)
        # Phase 17: every product mutation (price, cost, wholesale, TVA, …)
        # travels through this one update path, so naming the changed fields
        # here keeps the existing audit trail complete without introducing a
        # second audit system.
        logger.info(
            "product_updated",
            product_id=str(product.id),
            changed_fields=sorted(updates.keys())
            + (["barcodes"] if replace_barcodes is not None else []),
        )
        return product

    def archive(self, product_id: uuid.UUID) -> Product:
        """Soft-archive a product (DELETE endpoint — never a hard delete).

        Archiving IS this application's product deletion, so the same
        transaction releases the product's barcodes: every secondary row is
        deleted and ``products.barcode`` is cleared. Both barcode namespaces
        carry a GLOBAL unique index and the POS lookup already hides
        archived products, so codes kept on a deleted row would block those
        values for every future article (the reported "Product with this
        barcode already exists" when re-creating a deleted product).

        History is untouched: the archived product row, its stock and every
        sale/invoice/purchase line snapshot survive (those lines store the
        barcode text they were created with). Only the product's live code
        assignments are released.
        """
        product = self.get(product_id)
        with self.transaction():
            released = self._archive_row(product)
            self.db.flush()
        logger.info(
            "product_archived",
            product_id=str(product.id),
            released_barcodes=released,
        )
        return product

    def _archive_row(self, product: Product) -> int:
        """Archive ONE product inside the caller's transaction.

        The single-product ``archive`` and the bulk archive share this exact
        routine, so the two paths can never drift apart on the two rules
        that matter: the row is only ever soft-deleted (history preserved)
        and its live barcode assignments are released for reuse.

        Returns the number of barcode values released; 0 means the product
        was already archived and held no codes (an idempotent no-op).
        """
        already_clear = (
            product.archived_at is not None and product.barcode is None
        )
        if already_clear and not self.barcodes.codes_for_product(product.id):
            return 0
        released = self.barcodes.delete_for_product(product.id)
        if product.archived_at is None:
            product.archived_at = datetime.now(timezone.utc)
        if product.barcode is not None:
            released += 1
            product.barcode = None
        return released

    # -- Bulk catalog operations -------------------------------------------

    def _bulk_targets(
        self, product_ids: Sequence[uuid.UUID]
    ) -> tuple[list[Product], list[dict[str, Any]]]:
        """Resolve one bulk selection into (products, rejections).

        Ids are de-duplicated in request order (a repeated id is ONE
        product — never two updates), and every requested id that does not
        exist is reported back with a machine reason instead of being
        dropped silently. Nothing is written here: the caller validates
        its own domain rules BEFORE opening a transaction.
        """
        ordered: list[uuid.UUID] = []
        seen: set[uuid.UUID] = set()
        for product_id in product_ids:
            if product_id in seen:
                continue
            seen.add(product_id)
            ordered.append(product_id)
        if not ordered:
            raise ValidationError(
                message="Select at least one product",
                details={"field": "product_ids"},
            )

        found = {p.id: p for p in self.repo.list_by_ids(ordered)}
        products = [found[pid] for pid in ordered if pid in found]
        rejected = [
            {
                "product_id": pid,
                "reason": "not_found",
                "message": "Product not found",
            }
            for pid in ordered
            if pid not in found
        ]
        return products, rejected

    def assign_category(
        self,
        product_ids: Sequence[uuid.UUID],
        category_id: uuid.UUID | None,
    ) -> tuple[list[Product], list[dict[str, Any]]]:
        """Move every selected product to ONE category, atomically.

        Only ``category_id`` is written — prices, cost, stock, barcodes,
        names and every child collection are untouched, and no product row
        is ever created (so the operation cannot duplicate the catalog).

        The destination is validated with the SAME rule the create/update
        paths use (``_ensure_category_usable``: must exist, must not be
        archived). Validation runs before the transaction, so an invalid
        destination leaves the catalog exactly as it was.
        """
        products, rejected = self._bulk_targets(product_ids)
        self._ensure_category_usable(category_id)
        if not products:
            return [], rejected
        with self.atomic():
            for product in products:
                if product.category_id != category_id:
                    product.category_id = category_id
            self.db.flush()
        logger.info(
            "products_category_assigned",
            count=len(products),
            category_id=str(category_id) if category_id else None,
            rejected=len(rejected),
        )
        return products, rejected

    def archive_many(
        self, product_ids: Sequence[uuid.UUID]
    ) -> tuple[list[Product], list[dict[str, Any]]]:
        """Archive every selected product in ONE transaction.

        Uses the application's existing deletion policy (soft delete) through
        ``_archive_row``: historical sales, purchases, returns, invoices and
        stock movements are never cascaded, and barcodes are released for
        reuse exactly as the single-product delete does.
        """
        products, rejected = self._bulk_targets(product_ids)
        if not products:
            return [], rejected
        released = 0
        with self.atomic():
            for product in products:
                released += self._archive_row(product)
            self.db.flush()
        logger.info(
            "products_archived_bulk",
            count=len(products),
            released_barcodes=released,
            rejected=len(rejected),
        )
        return products, rejected


class ProductVariantService(BaseService):
    """Application service for product variants (Phase 6)."""

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = ProductVariantRepository(db)
        self.products = ProductRepository(db)

    def _get_product(self, product_id: uuid.UUID) -> Product:
        product = self.products.get_by_id(product_id)
        if product is None:
            raise NotFoundError(
                message="Product not found",
                details={"product_id": str(product_id)},
            )
        return product

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[ProductVariant]:
        self._get_product(product_id)
        return self.repo.list_for_product(
            product_id, include_archived=include_archived
        )

    def get(self, variant_id: uuid.UUID) -> ProductVariant:
        return self.repo.get_by_id_or_none(variant_id)

    def _ensure_barcode_available(
        self, barcode: str | None, exclude_id: uuid.UUID | None = None
    ) -> None:
        if not barcode:
            return
        if self.repo.barcode_exists(barcode, exclude_id=exclude_id):
            raise ConflictError(
                message="A variant with this barcode already exists",
                details={"barcode": barcode},
            )

    def create(
        self, product_id: uuid.UUID, request: ProductVariantCreateRequest
    ) -> ProductVariant:
        self._get_product(product_id)
        if self.repo.name_exists_for_product(product_id, request.name):
            raise ConflictError(
                message="A variant with this name already exists for the product",
                details={"name": request.name},
            )
        self._ensure_barcode_available(request.barcode)

        with self.transaction():
            # TASK 5 XOR — lock the product row so a concurrent selling-
            # unit create cannot slip past this validation, then reject
            # when the product already has active selling units.
            _lock_product_row(self.db, product_id)
            active_units = _active_selling_unit_count(self.db, product_id)
            if active_units > 0:
                raise BusinessRuleError(
                    message=(
                        "A product cannot have both variants and selling "
                        "units. Archive the product's active selling units "
                        "before adding a variant."
                    ),
                    details={
                        "product_id": str(product_id),
                        "active_selling_units": active_units,
                    },
                    code=VARIANTS_EXCLUSIVE_CODE,
                    message_key=VARIANTS_EXCLUSIVE_MESSAGE_KEY,
                )
            variant = ProductVariant(
                product_id=product_id,
                name=request.name,
                barcode=request.barcode,
                sku=request.sku,
                price=request.price,
                cost=request.cost,
                quantity=request.quantity,
            )
            self.repo.create(variant)
        logger.info(
            "variant_created",
            product_id=str(product_id),
            variant_id=str(variant.id),
            name=variant.name,
        )
        return variant

    def update(
        self, variant_id: uuid.UUID, request: ProductVariantUpdateRequest
    ) -> ProductVariant:
        variant = self.get(variant_id)
        updates: dict[str, Any] = request.model_dump(exclude_unset=True)

        if "name" in updates and updates["name"] != variant.name:
            if self.repo.name_exists_for_product(
                variant.product_id, updates["name"], exclude_id=variant_id
            ):
                raise ConflictError(
                    message="A variant with this name already exists for the product",
                    details={"name": updates["name"]},
                )
        if "barcode" in updates and updates["barcode"] != variant.barcode:
            self._ensure_barcode_available(
                updates["barcode"], exclude_id=variant_id
            )

        with self.transaction():
            for key, value in updates.items():
                setattr(variant, key, value)
        logger.info("variant_updated", variant_id=str(variant.id))
        return variant

    def archive(self, variant_id: uuid.UUID) -> ProductVariant:
        variant = self.get(variant_id)
        if variant.archived_at is None:
            with self.transaction():
                variant.archived_at = datetime.now(timezone.utc)
            logger.info("variant_archived", variant_id=str(variant.id))
        return variant

    def _blocking_references(self, variant_id: uuid.UUID) -> dict[str, int]:
        """Every table whose FK targets ``product_variants.id``.

        Six foreign keys exist (verified against models + migrations):
        - sale_lines.variant_id, purchase_lines.variant_id,
          return_lines.variant_id, inventory_movements.variant_id,
          pack_items.variant_id → ON DELETE RESTRICT (the database
          itself rejects a physical delete once history exists),
        - invoice_document_lines.variant_id → ON DELETE SET NULL (would
          silently detach a historical invoice line — application-level
          check REQUIRED so deletion is refused instead).
        """
        refs: dict[str, int] = {}
        for label, model, column in (
            ("sale_lines", SaleLine, SaleLine.variant_id),
            ("purchase_lines", PurchaseLine, PurchaseLine.variant_id),
            ("return_lines", ReturnLine, ReturnLine.variant_id),
            ("inventory_movements", InventoryMovement, InventoryMovement.variant_id),
            ("pack_items", PackItem, PackItem.variant_id),
            ("invoice_document_lines", InvoiceDocumentLine, InvoiceDocumentLine.variant_id),
        ):
            count = _reference_count(self.db, model, column, variant_id)
            if count:
                refs[label] = count
        return refs

    def delete_permanently(self, variant_id: uuid.UUID) -> None:
        """Physically delete a variant that no record references (HTTP 204).

        Refused with 409 when any sale, purchase, return, inventory
        movement, pack item, or invoice line references the variant —
        historical data is never touched to make a delete succeed.

        Concurrency: the row is loaded FOR UPDATE inside the transaction,
        so a concurrent insert referencing it blocks on the FK parent-row
        lock and fails its own FK validation once this delete commits.
        The RESTRICT foreign keys are a second line of defense: a race
        that still slips through surfaces as a translated 409, never as
        damaged history.
        """
        variant = self.get(variant_id)
        with self.transaction():
            locked = (
                self.db.execute(
                    select(ProductVariant)
                    .where(ProductVariant.id == variant_id)
                    .with_for_update()
                )
                .scalar_one_or_none()
            )
            if locked is None:
                raise NotFoundError(
                    message="ProductVariant not found",
                    details={"id": str(variant_id)},
                )
            references = self._blocking_references(variant_id)
            if references:
                raise ConflictError(
                    message=(
                        "Cannot permanently delete this variant: it is used "
                        "by existing business records (sales, purchases, "
                        "returns, inventory, packs, or invoices). Archive "
                        "it instead."
                    ),
                    details={
                        "variant_id": str(variant_id),
                        "references": references,
                        "archive_recommended": True,
                    },
                )
            self.db.delete(locked)
            self.db.flush()
        logger.info(
            "variant_deleted_permanently",
            variant_id=str(variant_id),
            product_id=str(variant.product_id),
        )


class SellingUnitService(BaseService):
    """Application service for commercial selling units (Phase 6).

    Business rules:
    - Exactly one active base unit per product (multiplier must be 1).
    - Base unit cannot be archived while it is the only active unit.
    - selling_price is independent — never computed from multiplier.
    - Stock availability uses base product.quantity via domain calcs.
    """

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = SellingUnitRepository(db)
        self.products = ProductRepository(db)

    def _get_product(self, product_id: uuid.UUID) -> Product:
        product = self.products.get_by_id(product_id)
        if product is None:
            raise NotFoundError(
                message="Product not found",
                details={"product_id": str(product_id)},
            )
        return product

    def _to_response(
        self,
        unit: ProductSellingUnit,
        product: Product,
    ) -> SellingUnitResponse:
        """Map model → response with derived availability (from base stock)."""
        response = SellingUnitResponse.model_validate(unit)
        response.available_base_qty = product.quantity
        response.available_selling_qty = base_to_selling_available(
            product.quantity, unit.multiplier
        )
        response.effective_price = effective_unit_price(
            unit.selling_price, product.price
        )
        return response

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[SellingUnitResponse]:
        product = self._get_product(product_id)
        units = self.repo.list_for_product(
            product_id, include_archived=include_archived
        )
        return [self._to_response(u, product) for u in units]

    def get(self, unit_id: uuid.UUID) -> ProductSellingUnit:
        return self.repo.get_by_id_or_none(unit_id)

    def get_with_availability(
        self, unit_id: uuid.UUID
    ) -> SellingUnitResponse:
        unit = self.get(unit_id)
        product = self._get_product(unit.product_id)
        return self._to_response(unit, product)

    def _ensure_barcode_available(
        self, barcode: str | None, exclude_id: uuid.UUID | None = None
    ) -> None:
        if not barcode:
            return
        # Unique across selling units AND products (global scan namespace).
        product_bar = self.products.barcode_exists(barcode)
        if product_bar or self.repo.barcode_exists(
            barcode, exclude_id=exclude_id
        ):
            raise ConflictError(
                message="A barcode is already used by a product or selling unit",
                details={"barcode": barcode},
            )

    def create(
        self, product_id: uuid.UUID, request: SellingUnitCreateRequest
    ) -> SellingUnitResponse:
        product = self._get_product(product_id)
        if self.repo.name_exists_for_product(product_id, request.name):
            raise ConflictError(
                message="A selling unit with this name already exists for the product",
                details={"name": request.name},
            )
        self._ensure_barcode_available(request.barcode)

        if request.is_base_unit and request.multiplier != 1:
            raise ValidationError(
                message="Base unit multiplier must be 1",
                details={"multiplier": str(request.multiplier)},
            )

        with self.transaction():
            # TASK 5 XOR — lock the product row so a concurrent variant
            # create cannot slip past this validation, then reject when
            # the product already has active variants.
            _lock_product_row(self.db, product_id)
            active_variants = _active_variant_count(self.db, product_id)
            if active_variants > 0:
                raise BusinessRuleError(
                    message=(
                        "A product cannot have both variants and selling "
                        "units. Archive the product's active variants "
                        "before adding a selling unit."
                    ),
                    details={
                        "product_id": str(product_id),
                        "active_variants": active_variants,
                    },
                    code=VARIANTS_EXCLUSIVE_CODE,
                    message_key=VARIANTS_EXCLUSIVE_MESSAGE_KEY,
                )
            # ONE selling unit per product — the count happens AFTER the
            # product row lock, inside the transaction, so two concurrent
            # creates are serialized: the loser re-counts the winner's
            # committed unit and is rejected. Archived units are history
            # and never block a replacement.
            active_units = self.repo.list_for_product(product_id)
            if active_units:
                raise ConflictError(
                    message=(
                        "A product can have only one selling unit. "
                        "Delete the existing selling unit before adding "
                        "a new one."
                    ),
                    details={
                        "product_id": str(product_id),
                        "selling_unit_id": str(active_units[0].id),
                        "active_selling_units": len(active_units),
                    },
                    code=SELLING_UNIT_LIMIT_CODE,
                    message_key=SELLING_UNIT_LIMIT_MESSAGE_KEY,
                )
            is_base_unit = request.is_base_unit
            if not is_base_unit and request.multiplier == 1:
                # The single unit with multiplier 1 is the base unit.
                is_base_unit = True
            unit = ProductSellingUnit(
                product_id=product_id,
                name=request.name,
                unit_type=request.unit_type,
                multiplier=request.multiplier,
                barcode=request.barcode,
                selling_price=request.selling_price,
                is_base_unit=is_base_unit,
            )
            self.repo.create(unit)
        logger.info(
            "selling_unit_created",
            product_id=str(product_id),
            unit_id=str(unit.id),
            name=unit.name,
            multiplier=str(unit.multiplier),
        )
        return self._to_response(unit, product)

    def update(
        self, unit_id: uuid.UUID, request: SellingUnitUpdateRequest
    ) -> SellingUnitResponse:
        unit = self.get(unit_id)
        product = self._get_product(unit.product_id)
        updates: dict[str, Any] = request.model_dump(exclude_unset=True)

        if "name" in updates and updates["name"] != unit.name:
            if self.repo.name_exists_for_product(
                unit.product_id, updates["name"], exclude_id=unit_id
            ):
                raise ConflictError(
                    message="A selling unit with this name already exists for the product",
                    details={"name": updates["name"]},
                )
        if "barcode" in updates and updates["barcode"] != unit.barcode:
            self._ensure_barcode_available(
                updates["barcode"], exclude_id=unit_id
            )
        if "multiplier" in updates:
            new_mult = updates["multiplier"]
            if unit.is_base_unit and new_mult != 1:
                raise ValidationError(
                    message="Base unit multiplier must stay 1",
                    details={"multiplier": str(new_mult)},
                )

        with self.transaction():
            for key, value in updates.items():
                setattr(unit, key, value)
        logger.info("selling_unit_updated", unit_id=str(unit.id))
        return self._to_response(unit, product)

    def archive(self, unit_id: uuid.UUID) -> SellingUnitResponse:
        unit = self.get(unit_id)
        product = self._get_product(unit.product_id)

        if unit.is_base_unit:
            # Cannot archive the only active base unit — product would have none.
            others = [
                u
                for u in self.repo.list_for_product(unit.product_id)
                if u.id != unit_id
            ]
            if not others:
                raise BusinessRuleError(
                    message="Cannot archive the only selling unit (base unit)",
                    details={"unit_id": str(unit_id)},
                )

        if unit.archived_at is None:
            with self.transaction():
                unit.archived_at = datetime.now(timezone.utc)
            logger.info("selling_unit_archived", unit_id=str(unit.id))
        return self._to_response(unit, product)

    def _blocking_references(self, unit_id: uuid.UUID) -> dict[str, int]:
        """Every table whose FK targets ``product_selling_units.id``.

        Two foreign keys exist (verified against models + migrations),
        both ON DELETE SET NULL — the database would silently detach the
        referencing rows instead of refusing the delete, so the
        application MUST check them explicitly:
        - pack_items.selling_unit_id (snapshot columns keep the pack
          readable, but the operational link would be lost),
        - invoice_document_lines.selling_unit_id (historical invoice
          traceability).
        Sale/return history never FK-links selling units — it stores
        name/multiplier snapshots only — so it cannot block deletion.
        """
        refs: dict[str, int] = {}
        for label, model, column in (
            ("pack_items", PackItem, PackItem.selling_unit_id),
            ("invoice_document_lines", InvoiceDocumentLine, InvoiceDocumentLine.selling_unit_id),
        ):
            count = _reference_count(self.db, model, column, unit_id)
            if count:
                refs[label] = count
        return refs

    def delete_permanently(self, unit_id: uuid.UUID) -> None:
        """Physically delete a selling unit that no record references (204).

        Refused with 409 when any pack item or invoice document line
        references the unit. Unlike archive, an unreferenced base unit
        (even the product's only selling unit) may be deleted — the
        product itself stays fully saleable in base pieces, and the
        action is explicit and confirmed by the operator.
        """
        unit = self.get(unit_id)
        with self.transaction():
            locked = (
                self.db.execute(
                    select(ProductSellingUnit)
                    .where(ProductSellingUnit.id == unit_id)
                    .with_for_update()
                )
                .scalar_one_or_none()
            )
            if locked is None:
                raise NotFoundError(
                    message="ProductSellingUnit not found",
                    details={"id": str(unit_id)},
                )
            references = self._blocking_references(unit_id)
            if references:
                raise ConflictError(
                    message=(
                        "Cannot permanently delete this selling unit: it is "
                        "used by existing business records (packs or "
                        "invoices). Archive it instead."
                    ),
                    details={
                        "unit_id": str(unit_id),
                        "references": references,
                        "archive_recommended": True,
                    },
                )
            self.db.delete(locked)
            self.db.flush()
        logger.info(
            "selling_unit_deleted_permanently",
            unit_id=str(unit_id),
            product_id=str(unit.product_id),
        )


def upc_a_ean13_alias(code: str) -> str | None:
    """The GS1-equivalent form of [code] for UPC-A / EAN-13, or ``None``.

    A UPC-A (12 digits) and its EAN-13 form are the SAME article: EAN-13
    simply carries a leading zero. A scanner emits whichever the printed
    symbol encodes, while the product may have been registered with the
    other form, so a lookup that compares bytes only reports an existing
    product as missing.

    Deliberately narrow — it never strips a MEANINGFUL leading zero, never
    converts a code to an integer and never touches anything else:
      * 12 digits        -> the 13-digit form with one leading zero;
      * 13 digits, "0.." -> the 12-digit form.
    EAN-8, EAN-13 (non-zero prefix), GTIN-14 and alphanumeric internal
    codes return ``None`` and stay byte-exact.
    """
    if not code.isdigit():
        return None
    if len(code) == 12:
        return "0" + code
    if len(code) == 13 and code[0] == "0":
        return code[1:]
    return None


class BarcodeLookupService(BaseService):
    """Unified barcode resolution for POS scan / Phase 8 checkout.

    Lookup order: selling unit → variant → product. Exact match only,
    then — if that misses — the same three steps for the UPC-A/EAN-13
    equivalent form (see :func:`upc_a_ean13_alias`). Any other code is
    compared byte-for-byte, leading zeros included.
    """

    def __init__(self, db: Session):
        super().__init__(db)
        self.products = ProductRepository(db)
        self.barcodes = ProductBarcodeRepository(db)
        self.variants = ProductVariantRepository(db)
        self.selling_units = SellingUnitRepository(db)

    def lookup(
        self, barcode: str, *, include_archived: bool = False
    ) -> BarcodeLookupResponse:
        code = (barcode or "").strip()
        if not code:
            return BarcodeLookupResponse(found=False)

        resolved = self._resolve_exact(code, include_archived=include_archived)
        if resolved is not None:
            return resolved

        alias = upc_a_ean13_alias(code)
        if alias is not None:
            resolved = self._resolve_exact(
                alias, include_archived=include_archived
            )
            if resolved is not None:
                return resolved
        return BarcodeLookupResponse(found=False)

    def _resolve_exact(
        self, code: str, *, include_archived: bool
    ) -> BarcodeLookupResponse | None:
        """selling unit → variant → product for exactly [code].

        ``None`` means "no record carries this exact string"; the caller
        may then try the equivalent UPC-A/EAN-13 form. A child whose
        parent product has disappeared is a definitive miss instead.
        """
        unit = self.selling_units.find_by_barcode(
            code, include_archived=include_archived
        )
        if unit is not None:
            product = self.products.get_by_id(unit.product_id)
            if product is None:
                return BarcodeLookupResponse(found=False)
            return BarcodeLookupResponse(
                found=True,
                kind="selling_unit",
                product_id=product.id,
                product_name=product.name,
                product_price=product.price,
                product_quantity=product.quantity,
                product_unit=product.unit,
                selling_unit_id=unit.id,
                selling_unit_name=unit.name,
                selling_unit_multiplier=unit.multiplier,
                selling_unit_price=effective_unit_price(
                    unit.selling_price, product.price
                ),
                is_archived=unit.archived_at is not None,
            )

        variant = self.variants.find_by_barcode(
            code, include_archived=include_archived
        )
        if variant is not None:
            product = self.products.get_by_id(variant.product_id)
            if product is None:
                return BarcodeLookupResponse(found=False)
            price = (
                variant.price if variant.price is not None else product.price
            )
            return BarcodeLookupResponse(
                found=True,
                kind="variant",
                product_id=product.id,
                product_name=product.name,
                product_price=product.price,
                product_quantity=product.quantity,
                product_unit=product.unit,
                variant_id=variant.id,
                variant_name=variant.name,
                variant_price=price,
                is_archived=variant.archived_at is not None,
            )

        products, _ = self.products.search(
            barcode=code, include_archived=include_archived, limit=1
        )
        product = products[0] if products else None
        if product is None:
            # Additional barcode: a unique, indexed equality lookup. It is
            # consulted only after the main barcode missed, and the archived
            # filter matches the main-barcode rule above.
            row = self.barcodes.get_by_barcode(code)
            if row is not None:
                product = self.products.get_by_id(row.product_id)
                if product is not None and (
                    include_archived or product.archived_at is None
                ):
                    return BarcodeLookupResponse(
                        found=True,
                        kind="product",
                        product_id=product.id,
                        product_name=product.name,
                        product_price=product.price,
                        product_quantity=product.quantity,
                        product_unit=product.unit,
                        is_archived=product.archived_at is not None,
                    )
                product = None
        if product is not None:
            return BarcodeLookupResponse(
                found=True,
                kind="product",
                product_id=product.id,
                product_name=product.name,
                product_price=product.price,
                product_quantity=product.quantity,
                product_unit=product.unit,
                is_archived=product.archived_at is not None,
            )
        return None


class ProductBarcodeService(BaseService):
    """Additional (secondary) product barcodes — the one-to-many side.

    The MAIN barcode stays a product field (``products.barcode``) and is
    not managed here: promoting/demoting a code between main and secondary
    is a product update, which validates both namespaces together.
    """

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = ProductBarcodeRepository(db)
        self.products = ProductRepository(db)
        self._products_service = ProductService(db)

    def _get_product(self, product_id: uuid.UUID) -> Product:
        product = self.products.get_by_id(product_id)
        if product is None:
            raise NotFoundError(
                message="Product not found",
                details={"product_id": str(product_id)},
            )
        return product

    def list_for_product(self, product_id: uuid.UUID) -> list[ProductBarcode]:
        self._get_product(product_id)
        return list(self.repo.list_for_product(product_id))

    def replace(
        self, product_id: uuid.UUID, request: ProductBarcodesReplaceRequest
    ) -> list[ProductBarcode]:
        """Make the request's list the product's exact secondary set.

        One transaction: validation happens before any write, and a
        rejected code leaves the existing set untouched.
        """
        product = self._get_product(product_id)
        codes = list(request.barcodes or [])
        self._products_service._ensure_additional_barcodes_available(
            codes, primary=product.barcode, product_id=product_id
        )
        with self.transaction():
            self.repo.replace_for_product(product_id, codes)
        logger.info(
            "product_barcodes_updated",
            product_id=str(product_id),
            count=len(codes),
        )
        return list(self.repo.list_for_product(product_id))


class PurchaseUnitService(BaseService):
    """Purchase packaging units + packaging state (Phase 6 correction).

    Purchase units are separate from selling units. Stock packages store
    sealed full-package counts; loose base is derived and never negative.
    """

    def __init__(self, db: Session) -> None:
        super().__init__(db)
        self.units = PurchaseUnitRepository(db)
        self.packages = StockPackageRepository(db)
        self.products = ProductRepository(db)
        self._log = structlog.get_logger("purchase_unit_service")

    # -- helpers ------------------------------------------------------------

    def _get_product(self, product_id: uuid.UUID, *, include_archived: bool = False) -> Product:
        product = self.products.get_by_id(product_id)
        if product is None:
            raise NotFoundError(
                message="Product not found",
                details={"product_id": str(product_id)},
            )
        return product

    def _get_unit(
        self, unit_id: uuid.UUID, *, include_archived: bool = False
    ) -> ProductPurchaseUnit | None:
        unit = self.units.get_by_id(unit_id)
        if unit is None:
            return None
        if not include_archived and unit.archived_at is not None:
            return None
        return unit

    def _unit_to_response(self, unit: ProductPurchaseUnit) -> PurchaseUnitResponse:
        row = self.packages.get_for_unit(unit.product_id, unit.id)
        full = to_decimal(row.full_packages) if row else Decimal("0")
        return PurchaseUnitResponse(
            id=unit.id,
            product_id=unit.product_id,
            name=unit.name,
            unit_type=unit.unit_type,
            multiplier=unit.multiplier,
            barcode=unit.barcode,
            is_default=unit.is_default,
            is_archived=unit.archived_at is not None,
            archived_at=unit.archived_at,
            created_at=unit.created_at,
            updated_at=unit.updated_at,
            full_packages=full,
            base_equivalent_available=full * unit.multiplier,
        )

    def _unit_defs(self, product_id: uuid.UUID) -> dict[str, PurchaseUnitDef]:
        defs: dict[str, PurchaseUnitDef] = {}
        for u in self.units.list_for_product(product_id):
            defs[str(u.id)] = PurchaseUnitDef(
                id=str(u.id),
                name=u.name,
                multiplier=u.multiplier,
            )
        return defs

    def _get_unit_def(self, unit: ProductPurchaseUnit) -> PurchaseUnitDef:
        return PurchaseUnitDef(
            id=str(unit.id),
            name=unit.name,
            multiplier=unit.multiplier,
        )

    def _load_state(self, product: Product) -> PackagingState:
        full: dict[str, Decimal] = {}
        for row in self.packages.list_for_product(product.id):
            if row.full_packages != 0:
                full[str(row.purchase_unit_id)] = to_decimal(row.full_packages)
        state = PackagingState(
            full_packages=full,
            total_base=to_decimal(product.quantity),
            units=self._unit_defs(product.id),
        )
        state.sync_loose()
        return state

    def _save_state(
        self,
        product: Product,
        state: PackagingState,
        *,
        total_base: Decimal | None = None,
    ) -> None:
        if total_base is not None:
            product.quantity = float(total_base)
        seen: set[uuid.UUID] = set()
        for unit_id_str, full in state.full_packages.items():
            unit_id = uuid.UUID(unit_id_str)
            seen.add(unit_id)
            row = self.packages.get_for_unit(product.id, unit_id)
            if row is None:
                if full != 0:
                    self.db.add(
                        ProductStockPackage(
                            product_id=product.id,
                            purchase_unit_id=unit_id,
                            full_packages=full,
                        )
                    )
            else:
                row.full_packages = full
        for row in self.packages.list_for_product(product.id):
            if row.purchase_unit_id not in seen and row.full_packages != 0:
                row.full_packages = Decimal("0")

    def _record_movement(
        self,
        product: Product,
        *,
        movement_type: StockMovementType,
        quantity_change: Decimal,
        quantity_before: Decimal,
        quantity_after: Decimal,
        document_quantity: Decimal | None = None,
        document_unit: str | None = None,
        purchase_unit_id: uuid.UUID | None = None,
        packages_change: Decimal | None = None,
        unit_cost: Decimal | None = None,
        avg_cost_after: Decimal | None = None,
        reason: str | None = None,
    ) -> None:
        self.db.add(
            InventoryMovement(
                product_id=product.id,
                movement_type=movement_type.value,
                quantity_change=float(quantity_change),
                quantity_before=float(quantity_before),
                quantity_after=float(quantity_after),
                document_quantity=(
                    float(document_quantity) if document_quantity is not None else None
                ),
                document_unit=document_unit,
                purchase_unit_id=purchase_unit_id,
                packages_change=(
                    float(packages_change) if packages_change is not None else None
                ),
                unit_cost=float(unit_cost) if unit_cost is not None else None,
                avg_cost_after=(
                    float(avg_cost_after) if avg_cost_after is not None else None
                ),
                reason=reason,
            )
        )

    # -- packaging state ----------------------------------------------------

    def packaging_state(self, product_id: uuid.UUID) -> PackagingStateResponse:
        product = self._get_product(product_id)
        state = self._load_state(product)
        defs = self._unit_defs(product_id)
        full_rows = []
        for uid_str, full in sorted(state.full_packages.items()):
            if full == 0:
                continue
            uid = uuid.UUID(uid_str)
            d = defs.get(uid_str)
            full_rows.append(
                {
                    "purchase_unit_id": uid,
                    "name": d.name if d else "",
                    "multiplier": d.multiplier if d else Decimal("1"),
                    "full_packages": full,
                }
            )
        return PackagingStateResponse(
            product_id=product.id,
            total_base_qty=state.total_base,
            loose_base_qty=state.loose_base,
            full_packages=full_rows,
        )

    # -- purchase unit CRUD -------------------------------------------------

    def list_units(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[PurchaseUnitResponse]:
        self._get_product(product_id)
        return [
            self._unit_to_response(u)
            for u in self.units.list_for_product(
                product_id, include_archived=include_archived
            )
        ]

    def create_unit(
        self, product_id: uuid.UUID, data: PurchaseUnitCreateRequest
    ) -> PurchaseUnitResponse:
        product = self._get_product(product_id)
        if self.units.name_exists_for_product(product_id, data.name):
            raise ConflictError(f"Purchase unit name already exists: {data.name}")
        if data.barcode and self.units.barcode_exists(data.barcode):
            raise ConflictError(f"Barcode already registered: {data.barcode}")
        if data.is_default:
            existing_default = self.units.get_default(product_id)
            if existing_default is not None:
                existing_default.is_default = False
        unit = ProductPurchaseUnit(
            product_id=product_id,
            name=data.name,
            unit_type=data.unit_type,
            multiplier=data.multiplier,
            barcode=data.barcode,
            is_default=data.is_default,
        )
        with self.transaction():
            self.db.add(unit)
            self.db.flush()
        self._log.info(
            "purchase_unit_created",
            product_id=str(product_id),
            unit_id=str(unit.id),
            name=unit.name,
            multiplier=str(unit.multiplier),
        )
        return self._unit_to_response(unit)

    def update_unit(
        self, product_id: uuid.UUID, unit_id: uuid.UUID, data: PurchaseUnitUpdateRequest
    ) -> PurchaseUnitResponse:
        unit = self._get_unit(unit_id, include_archived=False)
        if unit is None or unit.product_id != product_id:
            raise NotFoundError(
                message="Purchase unit not found",
                details={"unit_id": str(unit_id)},
            )
        payload = data.model_dump(exclude_unset=True)
        with self.transaction():
            if "name" in payload and payload["name"] is not None:
                if self.units.name_exists_for_product(
                    product_id, payload["name"], exclude_id=unit_id
                ):
                    raise ConflictError(
                        f"Purchase unit name already exists: {payload['name']}"
                    )
                unit.name = payload["name"]
            if "barcode" in payload:
                barcode = payload["barcode"]
                if barcode and self.units.barcode_exists(barcode, exclude_id=unit_id):
                    raise ConflictError(f"Barcode already registered: {barcode}")
                unit.barcode = barcode
            if "unit_type" in payload and payload["unit_type"] is not None:
                unit.unit_type = payload["unit_type"]
            if "multiplier" in payload and payload["multiplier"] is not None:
                unit.multiplier = payload["multiplier"]
            if payload.get("is_default") is True:
                existing_default = self.units.get_default(product_id)
                if existing_default is not None and existing_default.id != unit_id:
                    existing_default.is_default = False
                unit.is_default = True
            elif payload.get("is_default") is False:
                unit.is_default = False
            self.db.flush()
        self._log.info(
            "purchase_unit_updated",
            product_id=str(product_id),
            unit_id=str(unit_id),
        )
        return self._unit_to_response(unit)

    def archive_unit(self, product_id: uuid.UUID, unit_id: uuid.UUID) -> None:
        unit = self._get_unit(unit_id, include_archived=False)
        if unit is None or unit.product_id != product_id:
            raise NotFoundError(
                message="Purchase unit not found",
                details={"unit_id": str(unit_id)},
            )
        state = self._load_state(self._get_product(product_id))
        if state.full_packages.get(str(unit_id), Decimal("0")) != 0:
            raise BusinessRuleError(
                "Cannot archive a purchase unit that still has full packages in stock"
            )
        with self.transaction():
            unit.archived_at = datetime.now(timezone.utc)
            unit.is_default = False
            self.db.flush()
        self._log.info(
            "purchase_unit_archived",
            product_id=str(product_id),
            unit_id=str(unit_id),
        )

    def _blocking_references(self, unit_id: uuid.UUID) -> dict[str, int]:
        """Every operational/historical reference to a purchase unit.

        Three foreign keys target ``product_purchase_units.id``
        (verified against models + migrations):
        - purchase_lines.purchase_unit_id → ON DELETE RESTRICT,
        - inventory_movements.purchase_unit_id → ON DELETE RESTRICT,
        - product_stock_packages.purchase_unit_id → ON DELETE CASCADE.
          A CASCADE would silently destroy stock state, so sealed stock
          (full_packages != 0) blocks deletion in application code. An
          inert bookkeeping row (full_packages = 0) is not business
          data: it disappears with the unit without losing anything.
        """
        refs: dict[str, int] = {}
        packages_in_use = (
            self.db.scalar(
                select(func.count())
                .select_from(ProductStockPackage)
                .where(
                    ProductStockPackage.purchase_unit_id == unit_id,
                    ProductStockPackage.full_packages != 0,
                )
            )
            or 0
        )
        if packages_in_use:
            refs["product_stock_packages"] = packages_in_use
        for label, model, column in (
            ("purchase_lines", PurchaseLine, PurchaseLine.purchase_unit_id),
            ("inventory_movements", InventoryMovement, InventoryMovement.purchase_unit_id),
        ):
            count = _reference_count(self.db, model, column, unit_id)
            if count:
                refs[label] = count
        return refs

    def delete_unit_permanently(
        self, product_id: uuid.UUID, unit_id: uuid.UUID
    ) -> None:
        """Physically delete a purchase unit that nothing references (204).

        Refused with 409 when purchase lines, inventory movements, or
        sealed stock packages reference the unit. Works on archived
        units too (purge workflow). Concurrency safety mirrors
        ProductVariantService.delete_permanently: FOR UPDATE row lock +
        RESTRICT foreign keys as a database-level backstop.
        """
        unit = self.units.get_by_id(unit_id)
        if unit is None or unit.product_id != product_id:
            raise NotFoundError(
                message="Purchase unit not found",
                details={"unit_id": str(unit_id)},
            )
        with self.transaction():
            locked = (
                self.db.execute(
                    select(ProductPurchaseUnit)
                    .where(ProductPurchaseUnit.id == unit_id)
                    .with_for_update()
                )
                .scalar_one_or_none()
            )
            if locked is None or locked.product_id != product_id:
                raise NotFoundError(
                    message="Purchase unit not found",
                    details={"unit_id": str(unit_id)},
                )
            references = self._blocking_references(unit_id)
            if references:
                raise ConflictError(
                    message=(
                        "Cannot permanently delete this purchase unit: it is "
                        "used by existing business records (purchases, "
                        "inventory, or sealed stock). Archive it instead."
                    ),
                    details={
                        "unit_id": str(unit_id),
                        "references": references,
                        "archive_recommended": True,
                    },
                )
            # Inert zero-count stock package rows (if any) go away via
            # ON DELETE CASCADE — no sealed stock is ever destroyed here.
            self.db.delete(locked)
            self.db.flush()
        self._log.info(
            "purchase_unit_deleted_permanently",
            product_id=str(product_id),
            unit_id=str(unit_id),
        )

    # -- packaging operations ------------------------------------------------

    def receive(
        self,
        product_id: uuid.UUID,
        purchase_unit_id: uuid.UUID,
        quantity: Decimal,
        *,
        reason: str | None = None,
        unit_cost: Decimal | None = None,
    ) -> PackagingStateResponse:
        """Receive sealed packages (purchase receipt in package units).

        Phase 7: optional `unit_cost` is the cost PER PACKAGE on the document.
        When provided, product.avg_cost (PMP) is updated via the weighted
        average using the BASE unit cost (unit_cost / multiplier).
        """
        product = self._get_product(product_id)
        unit = self._get_unit(purchase_unit_id, include_archived=False)
        if unit is None or unit.product_id != product_id:
            raise NotFoundError(
                message="Purchase unit not found",
                details={"unit_id": str(purchase_unit_id)},
            )
        state = self._load_state(product)
        before_total = state.total_base
        before_avg = to_decimal(product.avg_cost)
        try:
            new_state = receive_packages(state, self._get_unit_def(unit), quantity)
            added_base = new_state.total_base - before_total
        except PackagingError as exc:
            raise ValidationError(str(exc)) from exc

        new_avg = before_avg
        base_unit_cost: Decimal | None = None
        if unit_cost is not None:
            from app.domain.valuation import (
                base_unit_cost_from_package,
                quantize_money,
                weighted_average_cost,
            )

            if unit_cost < 0:
                raise ValidationError("unit_cost cannot be negative")
            base_unit_cost = base_unit_cost_from_package(
                unit_cost, unit.multiplier
            )
            try:
                new_avg = weighted_average_cost(
                    before_total, before_avg, added_base, base_unit_cost
                )
            except ValueError as exc:
                raise ValidationError(str(exc)) from exc
            new_avg = quantize_money(new_avg)

        with self.transaction():
            self._save_state(product, new_state, total_base=new_state.total_base)
            if unit_cost is not None:
                product.avg_cost = float(new_avg)
            self._record_movement(
                product,
                movement_type=StockMovementType.PACKAGE_RECEIVE,
                quantity_change=added_base,
                quantity_before=before_total,
                quantity_after=new_state.total_base,
                document_quantity=quantity,
                document_unit=unit.name,
                purchase_unit_id=unit.id,
                packages_change=quantity,
                unit_cost=unit_cost,
                avg_cost_after=float(new_avg) if unit_cost is not None else None,
                reason=reason or f"Received {quantity} {unit.name}",
            )
            self.db.flush()
        return self.packaging_state(product_id)

    def sell(
        self,
        product_id: uuid.UUID,
        base_qty: Decimal,
        *,
        reason: str | None = None,
    ) -> PackagingStateResponse:
        """Sell/consume base quantity; may break sealed packages explicitly."""
        product = self._get_product(product_id)
        state = self._load_state(product)
        before_total = state.total_base
        before_full = dict(state.full_packages)
        try:
            new_state = sell_base_units(state, base_qty)
        except PackagingError as exc:
            raise ValidationError(str(exc)) from exc
        with self.transaction():
            self._save_state(product, new_state, total_base=new_state.total_base)
            for uid_str, after in new_state.full_packages.items():
                broken = before_full.get(uid_str, Decimal("0")) - after
                if broken == 0:
                    continue
                unit_id = uuid.UUID(uid_str)
                unit = self._get_unit(unit_id, include_archived=True)
                name = unit.name if unit else uid_str
                self._record_movement(
                    product,
                    movement_type=StockMovementType.PACKAGE_BREAK,
                    quantity_change=Decimal("0"),
                    quantity_before=before_total,
                    quantity_after=new_state.total_base,
                    document_quantity=broken,
                    document_unit=name,
                    purchase_unit_id=unit_id,
                    packages_change=-broken,
                    reason=reason or f"Broke {broken} {name} to fulfill base sale",
                )
            for uid_str, before_qty in before_full.items():
                if before_qty > 0 and uid_str not in new_state.full_packages:
                    unit_id = uuid.UUID(uid_str)
                    unit = self._get_unit(unit_id, include_archived=True)
                    name = unit.name if unit else uid_str
                    self._record_movement(
                        product,
                        movement_type=StockMovementType.PACKAGE_BREAK,
                        quantity_change=Decimal("0"),
                        quantity_before=before_total,
                        quantity_after=new_state.total_base,
                        document_quantity=before_qty,
                        document_unit=name,
                        purchase_unit_id=unit_id,
                        packages_change=-before_qty,
                        reason=reason or f"Broke {before_qty} {name} to fulfill base sale",
                    )
            self.db.flush()
        return self.packaging_state(product_id)

    def sell_packages(
        self,
        product_id: uuid.UUID,
        purchase_unit_id: uuid.UUID,
        quantity: Decimal,
        *,
        reason: str | None = None,
    ) -> PackagingStateResponse:
        """Sell sealed packages without breaking them."""
        product = self._get_product(product_id)
        unit = self._get_unit(purchase_unit_id, include_archived=False)
        if unit is None or unit.product_id != product_id:
            raise NotFoundError(
                message="Purchase unit not found",
                details={"unit_id": str(purchase_unit_id)},
            )
        state = self._load_state(product)
        before_total = state.total_base
        try:
            new_state = sell_pkg(state, self._get_unit_def(unit), quantity)
            removed_base = before_total - new_state.total_base
        except PackagingError as exc:
            raise ValidationError(str(exc)) from exc
        with self.transaction():
            self._save_state(product, new_state, total_base=new_state.total_base)
            self._record_movement(
                product,
                movement_type=StockMovementType.SALE,
                quantity_change=-removed_base,
                quantity_before=before_total,
                quantity_after=new_state.total_base,
                document_quantity=quantity,
                document_unit=unit.name,
                purchase_unit_id=unit.id,
                packages_change=-quantity,
                reason=reason or f"Sold {quantity} {unit.name}",
            )
            self.db.flush()
        return self.packaging_state(product_id)
