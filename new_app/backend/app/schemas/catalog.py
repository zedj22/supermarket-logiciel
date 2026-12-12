"""Pydantic schemas for products and categories (Phase 5).

Request/response schemas for the catalog module. Money and quantity
fields use Decimal to match the NUMERIC(18,3) columns — never binary
float for persisted business values.
"""

from __future__ import annotations

import os
from datetime import date, datetime
from decimal import Decimal
from typing import Literal
from uuid import UUID

from pydantic import Field, field_validator, model_validator

from app.models.enums import ProductUnit
from app.schemas.common import StrictBaseModel
from app.schemas.promotion import ProductPromotionInfo

# Supported image file extensions (legacy-compatible, local paths only).
ALLOWED_IMAGE_EXTENSIONS: frozenset[str] = frozenset(
    {".png", ".jpg", ".jpeg", ".webp", ".bmp"}
)

# Barcode column length (products.barcode is VARCHAR(50)).
BARCODE_MAX_LENGTH = 50

# Upper bound on the additional barcode list a product may carry. One
# generous cap keeps a malformed import from turning one product into
# thousands of rows; a real product never needs more.
PRODUCT_BARCODE_MAX_COUNT = 50

# Phase 17 TVA: the ONLY rates the API accepts. Anything else (7, 19.5, a
# free-typed percentage) is rejected with 422 — the UI offers 0/9/19 and the
# column is an enum-like SmallInteger, never an arbitrary percentage.
VatRate = Literal[0, 9, 19]
VAT_RATES: tuple[int, ...] = (0, 9, 19)


def _non_blank(value: str, field_name: str) -> str:
    """Strip whitespace and reject blank strings."""
    stripped = value.strip()
    if not stripped:
        raise ValueError(f"{field_name} must not be blank")
    return stripped


def _normalize_barcode_list(values: list[str]) -> list[str]:
    """Strip, validate and de-duplicate an additional-barcode list.

    Duplicates are rejected rather than silently collapsed: a client that
    sends the same code twice is a bug, and quietly accepting it would hide
    which code the user actually intended. Blank entries are refused for
    the same reason (never persist an empty barcode).
    """
    normalized: list[str] = []
    seen: set[str] = set()
    for raw in values:
        code = (raw or "").strip()
        if not code:
            raise ValueError("barcodes must not contain blank values")
        if len(code) > BARCODE_MAX_LENGTH:
            raise ValueError(
                f"barcodes must be at most {BARCODE_MAX_LENGTH} characters"
            )
        if code in seen:
            raise ValueError(f"duplicate barcode in barcodes: {code}")
        seen.add(code)
        normalized.append(code)
    return normalized


def _validate_image_path(value: str | None) -> str | None:
    """Validate a local product image path (type + length only)."""
    if value is None:
        return None
    stripped = value.strip()
    if not stripped:
        return None
    if len(stripped) > 500:
        raise ValueError("image_path must be at most 500 characters")
    ext = os.path.splitext(stripped)[1].lower()
    if ext not in ALLOWED_IMAGE_EXTENSIONS:
        raise ValueError(
            "image_path must be a png, jpg, jpeg, webp, or bmp file"
        )
    return stripped


# ---------------------------------------------------------------------------
# Categories
# ---------------------------------------------------------------------------


class CategoryResponse(StrictBaseModel):
    """Category response with active product count."""

    id: UUID
    name: str
    parent_id: UUID | None = None
    sort_order: int = 0
    product_count: int = 0
    is_archived: bool = False
    archived_at: datetime | None = None
    created_at: datetime
    updated_at: datetime


class CategoryCreateRequest(StrictBaseModel):
    """Create a product category."""

    name: str = Field(..., min_length=1, max_length=100)
    parent_id: UUID | None = None
    sort_order: int = Field(default=0, ge=-10_000, le=10_000)

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str) -> str:
        return _non_blank(value, "name")


class CategoryUpdateRequest(StrictBaseModel):
    """Partial update of a product category. Unset fields are preserved."""

    name: str | None = Field(None, min_length=1, max_length=100)
    parent_id: UUID | None = None
    sort_order: int | None = Field(None, ge=-10_000, le=10_000)

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _non_blank(value, "name")


class CategoryListResponse(StrictBaseModel):
    """Paginated category list."""

    items: list[CategoryResponse]
    total: int
    page: int
    page_size: int
    pages: int


# ---------------------------------------------------------------------------
# Products
# ---------------------------------------------------------------------------


class ProductResponse(StrictBaseModel):
    """Product response (no variant details — Phase 6)."""

    id: UUID
    name: str
    barcode: str | None = None
    sku: str | None = None
    description: str | None = None
    unit: str = ProductUnit.PIECE.value
    price: Decimal
    cost: Decimal
    avg_cost: Decimal = Decimal("0")
    quantity: Decimal
    low_stock_threshold: Decimal = Decimal("5")
    allow_negative_stock: bool = False
    # Phase 17 pricing. NULL wholesale = "not configured" (existing rows
    # keep their behaviour with no data rewrite); vat_rate is the strict
    # {0, 9, 19} product metadata — never used by sale totals today.
    wholesale_price: Decimal | None = None
    wholesale_min_qty: Decimal | None = None
    vat_rate: VatRate = 0
    # Phase 18 promotions — the ACTIVE promotion covering this product,
    # attached at response time (read-only: never accepted on create /
    # update, and products.price is never rewritten by a promotion).
    # `price` inside is the server-computed effective promo unit price.
    promotion: ProductPromotionInfo | None = None
    expiry_date: date | None = None
    image_path: str | None = None
    category_id: UUID | None = None
    category_name: str | None = None
    is_archived: bool = False
    archived_at: datetime | None = None
    created_at: datetime
    updated_at: datetime


class ProductCreateRequest(StrictBaseModel):
    """Create a product. Name and price are required; others optional.

    Optional child lists are created atomically with the product (Phase 6
    create-with-children). All children commit in one transaction — a
    child failure rolls back the product too (no half-created products).
    """

    name: str = Field(..., min_length=1, max_length=200)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    sku: str | None = Field(None, max_length=50)
    description: str | None = Field(None, max_length=5_000)
    unit: str = Field(
        default=ProductUnit.PIECE.value,
        max_length=20,
    )
    # ``price`` is REQUIRED in the normal catalog flow and OPTIONAL only in
    # the purchase quick-create mode (see ``create_mode``): a product being
    # created from inside a purchase invoice has its selling price decided
    # by the invoice, so demanding one there would force an invented number.
    price: Decimal | None = Field(
        default=None, ge=0, max_digits=18, decimal_places=3
    )
    cost: Decimal = Field(default=Decimal("0"), ge=0, max_digits=18, decimal_places=3)
    quantity: Decimal = Field(
        default=Decimal("0"), ge=0, max_digits=18, decimal_places=3
    )
    low_stock_threshold: Decimal = Field(
        default=Decimal("5"), ge=0, max_digits=18, decimal_places=3
    )
    allow_negative_stock: bool = False
    # Phase 17 pricing. Both wholesale fields are optional and NULL by
    # default: omitted/NULL wholesale = feature disabled for this product.
    # Validation mirrors the spec — price >= 0, minimum quantity > 0.
    wholesale_price: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )
    wholesale_min_qty: Decimal | None = Field(
        None, gt=0, max_digits=18, decimal_places=3
    )
    # Strict rate set {0, 9, 19} — see VatRate. Never free-typed.
    vat_rate: VatRate = 0
    expiry_date: date | None = None
    image_path: str | None = None
    category_id: UUID | None = None
    # Staged children from the create form (resolved after child schemas).
    variants: list["ProductVariantCreateRequest"] = Field(default_factory=list)
    selling_units: list["SellingUnitCreateRequest"] = Field(default_factory=list)
    purchase_units: list["PurchaseUnitCreateRequest"] = Field(default_factory=list)
    # Additional (secondary) barcodes. Created in the SAME transaction as
    # the product; `barcode` above remains the main one.
    barcodes: list[str] = Field(
        default_factory=list, max_length=PRODUCT_BARCODE_MAX_COUNT
    )
    # SCOPED creation mode. ``catalog`` (default) keeps every existing rule
    # — price required, quantity normalised. ``purchase`` is only used by
    # the purchase workflow, where cost/selling price/quantity are entered
    # on the invoice line instead: those fields may then be omitted. The
    # stored values are the explicit "not configured" zeros; nothing is
    # guessed, and all non-price validation still applies.
    create_mode: Literal["catalog", "purchase"] = "catalog"

    @model_validator(mode="after")
    def price_required_outside_purchase(self) -> "ProductCreateRequest":
        if self.price is None and self.create_mode != "purchase":
            raise ValueError("price is required")
        return self

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str) -> str:
        return _non_blank(value, "name")

    @field_validator("barcode", "sku")
    @classmethod
    def optional_string_not_blank(
        cls, value: str | None
    ) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("barcodes")
    @classmethod
    def barcodes_valid(cls, value: list[str]) -> list[str]:
        return _normalize_barcode_list(value)

    @field_validator("unit")
    @classmethod
    def unit_must_be_known(cls, value: str) -> str:
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("image_path")
    @classmethod
    def image_path_valid(cls, value: str | None) -> str | None:
        return _validate_image_path(value)


class ProductUpdateRequest(StrictBaseModel):
    """Partial update of a product. Unset fields are preserved.

    Phase 7: `quantity` is intentionally NOT updatable here — stock changes
    must go through the inventory service (movement-audited, PMP-aware).
    """

    name: str | None = Field(None, min_length=1, max_length=200)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    sku: str | None = Field(None, max_length=50)
    description: str | None = Field(None, max_length=5_000)
    unit: str | None = Field(None, max_length=20)
    price: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)
    cost: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )
    low_stock_threshold: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )
    allow_negative_stock: bool | None = None
    # Phase 17 pricing. Unset = preserved (partial update); explicitly
    # sending null CLEARS the field (wholesale off / back to default TVA).
    wholesale_price: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )
    wholesale_min_qty: Decimal | None = Field(
        None, gt=0, max_digits=18, decimal_places=3
    )
    vat_rate: VatRate | None = None
    expiry_date: date | None = None
    image_path: str | None = None
    category_id: UUID | None = None
    # Additional barcodes. Omitted (or null) = preserved; an explicit list
    # REPLACES the product's secondary set ([] removes them all). The main
    # `barcode` above is a separate field and is never touched by this.
    barcodes: list[str] | None = Field(
        None, max_length=PRODUCT_BARCODE_MAX_COUNT
    )

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _non_blank(value, "name")

    @field_validator("barcode", "sku")
    @classmethod
    def optional_string_not_blank(
        cls, value: str | None
    ) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("unit")
    @classmethod
    def unit_must_be_known(cls, value: str | None) -> str | None:
        if value is None:
            return None
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("image_path")
    @classmethod
    def image_path_valid(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _validate_image_path(value)

    @field_validator("barcodes")
    @classmethod
    def barcodes_valid(cls, value: list[str] | None) -> list[str] | None:
        if value is None:
            return None
        return _normalize_barcode_list(value)


class ProductListResponse(StrictBaseModel):
    """Paginated product list."""

    items: list[ProductResponse]
    total: int
    page: int
    page_size: int
    pages: int


#: One bulk request may touch at most this many products. The catalog screen
#: selects from a paginated list (max 100 rows per page), so this bound is
#: generous while still refusing an accidental whole-catalog operation.
BULK_PRODUCT_MAX_IDS = 500


class ProductBulkCategoryRequest(StrictBaseModel):
    """Assign ONE category to MANY products atomically.

    ``category_id = null`` clears the category. Unknown / archived
    categories are rejected by the service before anything is written.
    """

    product_ids: list[UUID] = Field(
        ..., min_length=1, max_length=BULK_PRODUCT_MAX_IDS
    )
    category_id: UUID | None = None


class ProductBulkDeleteRequest(StrictBaseModel):
    """Archive (soft-delete) many products atomically.

    This is the catalog's ONLY deletion policy: rows, stock and every
    historical sale/purchase/return/movement line are preserved.
    """

    product_ids: list[UUID] = Field(
        ..., min_length=1, max_length=BULK_PRODUCT_MAX_IDS
    )


class ProductBulkRejection(StrictBaseModel):
    """One requested product that the operation could not touch.

    ``reason`` is a stable machine code (``not_found``) so the client can
    pick its own localized sentence instead of printing server prose.
    """

    product_id: UUID
    reason: str
    message: str


class ProductBulkResult(StrictBaseModel):
    """Accurate per-request outcome of a bulk catalog operation.

    ``requested`` counts DISTINCT ids, ``succeeded`` counts the products
    actually changed. ``rejected`` names every id that was not changed —
    nothing is ever skipped silently.
    """

    requested: int
    succeeded: int
    product_ids: list[UUID]
    rejected: list[ProductBulkRejection]


class ProductSearchResponse(StrictBaseModel):
    """Bounded product search result."""

    items: list[ProductResponse]
    total: int


# ---------------------------------------------------------------------------
# Additional product barcodes (one-to-many)
# ---------------------------------------------------------------------------


class ProductBarcodeResponse(StrictBaseModel):
    """One additional barcode registered for a product (never the main one)."""

    id: UUID
    product_id: UUID
    barcode: str
    created_at: datetime
    updated_at: datetime


class ProductBarcodeListResponse(StrictBaseModel):
    """Additional barcodes for one product (main barcode is on the product)."""

    items: list[ProductBarcodeResponse]
    total: int


class ProductBarcodesReplaceRequest(StrictBaseModel):
    """Replace a product's additional barcode set (idempotent full sync)."""

    barcodes: list[str] = Field(
        default_factory=list, max_length=PRODUCT_BARCODE_MAX_COUNT
    )

    @field_validator("barcodes")
    @classmethod
    def barcodes_valid(cls, value: list[str]) -> list[str]:
        return _normalize_barcode_list(value)


# ---------------------------------------------------------------------------
# Product variants (Phase 6)
# ---------------------------------------------------------------------------


class ProductVariantResponse(StrictBaseModel):
    """Variant response. price/cost NULL means inherit from the product."""

    id: UUID
    product_id: UUID
    name: str
    barcode: str | None = None
    sku: str | None = None
    price: Decimal | None = None
    cost: Decimal | None = None
    quantity: Decimal = Decimal("0")
    is_archived: bool = False
    archived_at: datetime | None = None
    created_at: datetime
    updated_at: datetime


class ProductVariantCreateRequest(StrictBaseModel):
    """Create a variant. price/cost optional — NULL inherits product values."""

    name: str = Field(..., min_length=1, max_length=100)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    sku: str | None = Field(None, max_length=50)
    price: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)
    cost: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)
    quantity: Decimal = Field(default=Decimal("0"), ge=0, max_digits=18, decimal_places=3)

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str) -> str:
        return _non_blank(value, "name")

    @field_validator("barcode", "sku")
    @classmethod
    def optional_string_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None


class ProductVariantUpdateRequest(StrictBaseModel):
    """Partial update of a variant. Unset fields are preserved."""

    name: str | None = Field(None, min_length=1, max_length=100)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    sku: str | None = Field(None, max_length=50)
    price: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)
    cost: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)
    quantity: Decimal | None = Field(None, ge=0, max_digits=18, decimal_places=3)

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _non_blank(value, "name")

    @field_validator("barcode", "sku")
    @classmethod
    def optional_string_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None


class ProductVariantListResponse(StrictBaseModel):
    """Variants for one product (loaded on demand — not with the list)."""

    items: list[ProductVariantResponse]
    total: int


# ---------------------------------------------------------------------------
# Selling units (Phase 6)
# ---------------------------------------------------------------------------


class SellingUnitResponse(StrictBaseModel):
    """Commercial selling unit. selling_price NULL → use product.price as-is."""

    id: UUID
    product_id: UUID
    name: str
    unit_type: str = ProductUnit.PIECE.value
    multiplier: Decimal = Decimal("1")
    barcode: str | None = None
    selling_price: Decimal | None = None
    is_base_unit: bool = False
    is_archived: bool = False
    archived_at: datetime | None = None
    created_at: datetime
    updated_at: datetime
    # Derived display helpers (computed from product base stock — not stored).
    available_base_qty: Decimal | None = None
    available_selling_qty: Decimal | None = None
    effective_price: Decimal | None = None


class SellingUnitCreateRequest(StrictBaseModel):
    """Create a selling unit. Exactly one base unit (multiplier=1) per product."""

    name: str = Field(..., min_length=1, max_length=50)
    unit_type: str = Field(default=ProductUnit.PIECE.value, max_length=20)
    multiplier: Decimal = Field(default=Decimal("1"), gt=0, max_digits=18, decimal_places=3)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    selling_price: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )
    is_base_unit: bool = False

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str) -> str:
        return _non_blank(value, "name")

    @field_validator("unit_type")
    @classmethod
    def unit_type_must_be_known(cls, value: str) -> str:
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit_type must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("barcode")
    @classmethod
    def barcode_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("multiplier")
    @classmethod
    def multiplier_positive(cls, value: Decimal) -> Decimal:
        if value <= 0:
            raise ValueError("multiplier must be > 0")
        return value


class SellingUnitUpdateRequest(StrictBaseModel):
    """Partial update of a selling unit. Base-unit flag cannot be flipped off."""

    name: str | None = Field(None, min_length=1, max_length=50)
    unit_type: str | None = Field(None, max_length=20)
    multiplier: Decimal | None = Field(None, gt=0, max_digits=18, decimal_places=3)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    selling_price: Decimal | None = Field(
        None, ge=0, max_digits=18, decimal_places=3
    )

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _non_blank(value, "name")

    @field_validator("unit_type")
    @classmethod
    def unit_type_must_be_known(cls, value: str | None) -> str | None:
        if value is None:
            return None
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit_type must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("barcode")
    @classmethod
    def barcode_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("multiplier")
    @classmethod
    def multiplier_positive(cls, value: Decimal | None) -> Decimal | None:
        if value is None:
            return None
        if value <= 0:
            raise ValueError("multiplier must be > 0")
        return value


class SellingUnitListResponse(StrictBaseModel):
    """Selling units for one product (on-demand load — no N+1 on list)."""

    items: list[SellingUnitResponse]
    total: int


# ---------------------------------------------------------------------------
# Purchase units + packaging state (Phase 6 architectural correction)
# ---------------------------------------------------------------------------


class PurchaseUnitResponse(StrictBaseModel):
    """Purchase packaging unit. No selling price — cost lives on documents."""

    id: UUID
    product_id: UUID
    name: str
    unit_type: str = ProductUnit.PIECE.value
    multiplier: Decimal = Decimal("1")
    barcode: str | None = None
    is_default: bool = False
    is_archived: bool = False
    archived_at: datetime | None = None
    created_at: datetime
    updated_at: datetime
    # Derived (from product packaging state — not stored on the unit).
    full_packages: Decimal | None = None
    base_equivalent_available: Decimal | None = None


class PurchaseUnitCreateRequest(StrictBaseModel):
    """Create a purchase unit (Box ×24, Carton ×48, …)."""

    name: str = Field(..., min_length=1, max_length=50)
    unit_type: str = Field(default=ProductUnit.PIECE.value, max_length=20)
    multiplier: Decimal = Field(default=Decimal("1"), gt=0, max_digits=18, decimal_places=3)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    is_default: bool = False

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str) -> str:
        return _non_blank(value, "name")

    @field_validator("unit_type")
    @classmethod
    def unit_type_must_be_known(cls, value: str) -> str:
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit_type must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("barcode")
    @classmethod
    def barcode_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("multiplier")
    @classmethod
    def multiplier_positive(cls, value: Decimal) -> Decimal:
        if value <= 0:
            raise ValueError("multiplier must be > 0")
        return value


class PurchaseUnitUpdateRequest(StrictBaseModel):
    """Partial update of a purchase unit."""

    name: str | None = Field(None, min_length=1, max_length=50)
    unit_type: str | None = Field(None, max_length=20)
    multiplier: Decimal | None = Field(None, gt=0, max_digits=18, decimal_places=3)
    barcode: str | None = Field(None, max_length=BARCODE_MAX_LENGTH)
    is_default: bool | None = None

    @field_validator("name")
    @classmethod
    def name_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return _non_blank(value, "name")

    @field_validator("unit_type")
    @classmethod
    def unit_type_must_be_known(cls, value: str | None) -> str | None:
        if value is None:
            return None
        allowed = {u.value for u in ProductUnit}
        if value not in allowed:
            raise ValueError(
                f"unit_type must be one of: {', '.join(sorted(allowed))}"
            )
        return value

    @field_validator("barcode")
    @classmethod
    def barcode_not_blank(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        return stripped or None

    @field_validator("multiplier")
    @classmethod
    def multiplier_positive(cls, value: Decimal | None) -> Decimal | None:
        if value is None:
            return None
        if value <= 0:
            raise ValueError("multiplier must be > 0")
        return value


class PurchaseUnitListResponse(StrictBaseModel):
    """Purchase units for one product (on-demand)."""

    items: list[PurchaseUnitResponse]
    total: int


class PackagingStateResponse(StrictBaseModel):
    """Stock packaging state: full packages + loose base + total base."""

    product_id: UUID
    total_base_qty: Decimal
    loose_base_qty: Decimal
    full_packages: list[dict]  # [{purchase_unit_id, name, multiplier, full_packages}]


# ---------------------------------------------------------------------------
# Barcode lookup (Phase 8 ready)
# ---------------------------------------------------------------------------


class BarcodeLookupResponse(StrictBaseModel):
    """Unified barcode scan result: product, variant, or selling unit."""

    found: bool
    kind: str | None = None  # "product" | "variant" | "selling_unit"
    product_id: UUID | None = None
    product_name: str | None = None
    product_price: Decimal | None = None
    product_quantity: Decimal | None = None
    product_unit: str | None = None
    variant_id: UUID | None = None
    variant_name: str | None = None
    variant_price: Decimal | None = None
    selling_unit_id: UUID | None = None
    selling_unit_name: str | None = None
    selling_unit_multiplier: Decimal | None = None
    selling_unit_price: Decimal | None = None
    is_archived: bool = False


class ProductAvailableRequest(StrictBaseModel):
    """Body of a document picker's eligible-catalogue read.

    Why a body and not a query string: the purchase draft exists only in
    Flutter until the document is saved, so no server-side draft row exists
    to read the already-added products from. The client therefore sends its
    own line ids — but a body has no URL length limit, so a draft with
    thousands of lines still works (the request line of a URL-based list
    does not). The database performs the exclusion, so the page window and
    ``total`` are computed after it.

    ``exclude_ids`` is de-duplicated server-side; the list has no cap.
    """

    search: str | None = Field(default=None, max_length=200)
    category_id: UUID | None = None
    exclude_ids: list[UUID] | None = None
    page: int = Field(default=1, ge=1)
    page_size: int = Field(default=50, ge=1)


# Resolve forward references on ProductCreateRequest (children defined above).
ProductCreateRequest.model_rebuild()
