"""Catalog repositories: products and categories.

Persistence-only. All queries are server-side with pagination, an
ordering allowlist, and bounded search results — no full-table loads.
"""

from __future__ import annotations

import uuid
from collections.abc import Sequence
from decimal import Decimal

from sqlalchemy import asc, delete, desc, exists, func, or_, select

from app.models.catalog import (
    Category,
    Product,
    ProductBarcode,
    ProductPurchaseUnit,
    ProductSellingUnit,
    ProductStockPackage,
    ProductVariant,
)
from app.repositories.base import BaseRepository

# Ordering allowlists (never accept arbitrary column names from clients).
PRODUCT_SORT_FIELDS: frozenset[str] = frozenset(
    {
        "name",
        "barcode",
        "price",
        "cost",
        "quantity",
        "created_at",
        "updated_at",
    }
)

CATEGORY_SORT_FIELDS: frozenset[str] = frozenset(
    {"name", "sort_order", "created_at", "updated_at"}
)

#: Sort fields that are NOT columns on ``products``: they resolve to an
#: explicit SQL expression below (never ``getattr``). ``profit`` is the
#: catalog's business profit — ``price - cost`` in the same thousandths the
#: Products table displays (``productProfitMarkup``) — so ordering and the
#: printed figure can never disagree.
PRODUCT_EXPRESSION_SORT_FIELDS: frozenset[str] = frozenset({"profit"})

def product_exclude_predicates(
    exclude_ids: Sequence[uuid.UUID] | None,
) -> list:
    """SQL predicates that omit the given product ids from a result set.

    Used by the purchase product picker: the products already staged on the
    invoice must disappear from the eligible catalogue BEFORE pagination, so
    page N of the eligible set never contains (and never shifts because of)
    an already-added row. The list is chunked so an arbitrary number of
    staged lines can never exceed a backend's bind-variable ceiling, and a
    repeated id is collapsed so the statement stays small.
    """
    unique = list(dict.fromkeys(exclude_ids or ()))
    return [
        Product.id.notin_(unique[start : start + _ID_CHUNK])
        for start in range(0, len(unique), _ID_CHUNK)
    ]


def product_search_predicate(term: str):
    """SQL predicate: name, main barcode, or ANY secondary barcode.

    The secondary codes are matched with an ``EXISTS`` subquery, not a
    join: a product whose three codes all match the term is still ONE row,
    so pagination and counts can never duplicate an article. The subquery
    also tries the code verbatim (indexed unique equality) before the
    substring form, so a scanned code resolves without a table scan.

    Archive status is the caller's filter — this predicate never decides
    which products are visible.
    """
    value = term.strip()
    pattern = f"%{value}%"
    secondary_matches = exists(
        select(1).where(
            ProductBarcode.product_id == Product.id,
            or_(
                ProductBarcode.barcode == value,
                ProductBarcode.barcode.ilike(pattern),
            ),
        )
    )
    return or_(
        Product.name.ilike(pattern),
        Product.barcode.ilike(pattern),
        secondary_matches,
    )


DEFAULT_SEARCH_LIMIT = 20
MAX_SEARCH_LIMIT = 50

# Phase 17 §17.8 - the match count is a second pass over the same predicate,
# and an unbounded pass (empty query, or a term that matches every row) was
# the reason POS lookup missed the Phase 0 "p95 < 100 ms" target at
# 100 000 products: 46 ms of COUNT on top of an indexed item query.
# The count therefore stops at this bound.  Nothing consumes a total above
# it - the Flutter POS / pack / purchase / return pickers read only `items`.
SEARCH_TOTAL_CAP = 10_000

# Batch-key chunk size for get_many(): keeps every IN() list comfortably
# inside SQLite's (999) and PostgreSQL's (65535) bind-variable ceilings.
_ID_CHUNK = 500


class ProductBarcodeRepository(BaseRepository[ProductBarcode]):
    """Persistence for ADDITIONAL (secondary) product barcodes.

    `products.barcode` is the main barcode and is never written here. All
    reads are exact, indexed equality — the same shape the POS scan path
    uses — so a lazy-loaded collection can never turn a scan into a table
    scan.
    """

    model = ProductBarcode

    def list_for_product(self, product_id: uuid.UUID) -> Sequence[ProductBarcode]:
        stmt = (
            select(ProductBarcode)
            .where(ProductBarcode.product_id == product_id)
            .order_by(ProductBarcode.created_at.asc(), ProductBarcode.id.asc())
        )
        return self.db.scalars(stmt).all()

    def codes_for_product(self, product_id: uuid.UUID) -> list[str]:
        stmt = (
            select(ProductBarcode.barcode)
            .where(ProductBarcode.product_id == product_id)
            .order_by(ProductBarcode.created_at.asc(), ProductBarcode.id.asc())
        )
        return list(self.db.scalars(stmt).all())

    def exists(
        self, barcode: str, *, exclude_product_id: uuid.UUID | None = None
    ) -> bool:
        """True when another product already registered this secondary code."""
        stmt = select(ProductBarcode.id).where(ProductBarcode.barcode == barcode)
        if exclude_product_id is not None:
            stmt = stmt.where(ProductBarcode.product_id != exclude_product_id)
        return self.db.scalar(stmt) is not None

    def get_by_barcode(self, barcode: str) -> ProductBarcode | None:
        return self.db.scalar(
            select(ProductBarcode).where(ProductBarcode.barcode == barcode)
        )

    def delete_for_product(self, product_id: uuid.UUID) -> int:
        """Remove EVERY secondary code of one product.

        Used by product archive (the app's DELETE semantics): the codes must
        be released so they can identify a future article, since the barcode
        column is globally unique. Scoped by ``product_id`` so no other
        product's codes can ever be touched. The caller owns the
        transaction.
        """
        result = self.db.execute(
            delete(ProductBarcode).where(
                ProductBarcode.product_id == product_id
            )
        )
        return int(result.rowcount or 0)

    def replace_for_product(
        self, product_id: uuid.UUID, barcodes: Sequence[str]
    ) -> None:
        """Make ``barcodes`` the exact secondary set of ``product_id``.

        Rows whose code survives are LEFT IN PLACE (stable ids, stable
        order); only removed codes are deleted and only new ones inserted.
        The delete is flushed before the insert so the UNIQUE constraint
        can never collide with a row this same call is replacing. The
        caller owns the transaction.
        """
        wanted = list(dict.fromkeys(barcodes))
        existing = list(self.list_for_product(product_id))
        keep = set(wanted)
        # Captured before the delete: a flushed DELETE expires the removed
        # instances, and reading an attribute afterwards would re-query a
        # row that no longer exists.
        present = {row.barcode for row in existing if row.barcode in keep}
        for row in existing:
            if row.barcode not in keep:
                self.db.delete(row)
        self.db.flush()
        for code in wanted:
            if code not in present:
                self.db.add(ProductBarcode(product_id=product_id, barcode=code))
        self.db.flush()


class ProductRepository(BaseRepository[Product]):
    """Persistence for products."""

    model = Product

    def get_for_update(self, product_id: uuid.UUID) -> Product | None:
        """Fetch a product with a row-level lock.

        Used when a purchase receipt rewrites the base catalog selling
        price, so two concurrent receipts serialize instead of losing one
        write.
        """
        stmt = (
            select(Product)
            .where(Product.id == product_id)
            .with_for_update()
        )
        return self.db.execute(stmt).scalar_one_or_none()

    def list_products(
        self,
        *,
        page: int,
        page_size: int,
        search: str | None = None,
        category_id: uuid.UUID | None = None,
        status: str = "active",
        sort_by: str = "name",
        sort_order: str = "asc",
        exclude_ids: Sequence[uuid.UUID] | None = None,
    ) -> tuple[Sequence[Product], int]:
        """Paginated product list with search/category/archive filters.

        Returns (items, total). Category loads via Product.category
        selectin only. Product.variants / Product.selling_units are
        noload on the model — never fetched on this path.

        ``exclude_ids`` omits products that are already on the caller's
        document (the purchase picker's staged lines). It joins the SAME
        predicate list as every other filter, so both the ``total`` and the
        page window are computed on the eligible set — pagination therefore
        never skips or repeats a row because excluded products sat between
        two pages.
        """
        filters: list = list(product_exclude_predicates(exclude_ids))

        if status == "active":
            filters.append(Product.archived_at.is_(None))
        elif status == "archived":
            filters.append(Product.archived_at.is_not(None))
        # status == "all" → no archive filter

        if category_id is not None:
            filters.append(Product.category_id == category_id)

        if search and search.strip():
            filters.append(product_search_predicate(search))

        count_stmt = select(func.count()).select_from(Product)
        for f in filters:
            count_stmt = count_stmt.where(f)
        total = self.db.scalar(count_stmt) or 0

        stmt = select(Product)
        for f in filters:
            stmt = stmt.where(f)

        if sort_by in PRODUCT_EXPRESSION_SORT_FIELDS:
            # Computed ordering. COALESCE keeps a row with a missing figure
            # sortable instead of dropping it out of the ordering entirely.
            order_expr = func.coalesce(Product.price, 0) - func.coalesce(
                Product.cost, 0
            )
        else:
            order_col = (
                sort_by if sort_by in PRODUCT_SORT_FIELDS else "name"
            )
            order_expr = getattr(Product, order_col)
        direction = desc if sort_order.lower() == "desc" else asc
        stmt = stmt.order_by(direction(order_expr), Product.id)

        offset = (page - 1) * page_size
        stmt = stmt.offset(offset).limit(page_size)

        items = self.db.scalars(stmt).all()
        return items, total

    def list_by_ids(self, product_ids: Sequence[uuid.UUID]) -> list[Product]:
        """Load every product whose id is in [product_ids] (one query).

        Used by the bulk catalog operations, which must validate the whole
        selection BEFORE mutating anything. Bounded by the caller — the
        bulk endpoints cap the id list, so this never becomes a full scan.
        """
        ids = list(product_ids)
        if not ids:
            return []
        stmt = select(Product).where(Product.id.in_(ids))
        return list(self.db.scalars(stmt).all())

    def search(
        self,
        *,
        text: str | None = None,
        barcode: str | None = None,
        include_archived: bool = False,
        limit: int = DEFAULT_SEARCH_LIMIT,
        exclude_ids: Sequence[uuid.UUID] | None = None,
    ) -> tuple[Sequence[Product], int]:
        """Bounded catalog search: exact barcode and/or name/barcode LIKE.

        Exact barcode (POS scan path) takes precedence over text matching.
        ``total`` is capped at :data:`SEARCH_TOTAL_CAP` (see above).

        ``exclude_ids`` behaves exactly as in :meth:`list_products`: the
        exclusion is part of the shared predicate list, so the bounded page
        and the count describe the same eligible rows (the purchase picker
        uses this endpoint for its first page and keeps the same ordering -
        name, then id - as the paginated catalog list).
        """
        bounded_limit = max(1, min(limit, MAX_SEARCH_LIMIT))

        predicates = list(product_exclude_predicates(exclude_ids))
        if barcode and barcode.strip():
            predicates.append(Product.barcode == barcode.strip())
        elif text and text.strip():
            predicates.append(product_search_predicate(text))
        if not include_archived:
            predicates.append(Product.archived_at.is_(None))

        count_stmt = select(func.count()).select_from(
            select(Product.id).where(*predicates).limit(SEARCH_TOTAL_CAP).subquery()
        )
        stmt = select(Product).where(*predicates)

        total = self.db.scalar(count_stmt) or 0
        stmt = stmt.order_by(Product.name, Product.id).limit(bounded_limit)
        items = self.db.scalars(stmt).all()
        return items, total

    def list_low_stock(
        self,
        *,
        page: int,
        page_size: int,
        threshold: Decimal | None = None,
    ) -> tuple[Sequence[Product], int]:
        """Active products at or below their low-stock threshold.

        If `threshold` is provided, it overrides each product's own
        low_stock_threshold for this query only.
        """
        if threshold is not None:
            low = Product.quantity <= threshold
        else:
            low = Product.quantity <= Product.low_stock_threshold

        base = select(Product).where(Product.archived_at.is_(None), low)
        count_stmt = (
            select(func.count())
            .select_from(Product)
            .where(Product.archived_at.is_(None), low)
        )
        total = self.db.scalar(count_stmt) or 0
        stmt = base.order_by(Product.quantity.asc(), Product.name.asc())
        stmt = stmt.offset((page - 1) * page_size).limit(page_size)
        items = self.db.scalars(stmt).all()
        return items, total

    def barcode_exists(
        self, barcode: str, exclude_id: uuid.UUID | None = None
    ) -> bool:
        """True when another product already uses this barcode."""
        stmt = select(Product.id).where(Product.barcode == barcode)
        if exclude_id is not None:
            stmt = stmt.where(Product.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def get_many(self, ids: Sequence[uuid.UUID]) -> Sequence[Product]:
        """Batch lookup by primary key (chunked IN — no full-table load).

        Duplicates in ``ids`` are collapsed. Missing ids are simply absent
        from the result; the caller decides how to report them. Order is
        unspecified (import path matches by id map, never by position).
        """
        unique = list(dict.fromkeys(ids))
        if not unique:
            return []
        found: list[Product] = []
        for start in range(0, len(unique), _ID_CHUNK):
            chunk = unique[start : start + _ID_CHUNK]
            stmt = select(Product).where(Product.id.in_(chunk))
            found.extend(self.db.scalars(stmt).all())
        return found


class CategoryRepository(BaseRepository[Category]):
    """Persistence for categories."""

    model = Category

    def list_with_counts(
        self,
        *,
        page: int,
        page_size: int,
        search: str | None = None,
        status: str = "all",
        sort_by: str = "sort_order",
        sort_order: str = "asc",
    ) -> tuple[list[tuple[Category, int]], int]:
        """List categories with active-product counts in ONE query.

        Uses a grouped subquery + LEFT JOIN — no per-category count
        queries (avoids N+1).
        """
        count_subq = (
            select(
                Product.category_id.label("category_id"),
                func.count().label("active_products"),
            )
            .where(Product.archived_at.is_(None))
            .group_by(Product.category_id)
            .subquery()
        )

        filters: list = []
        if status == "active":
            filters.append(Category.archived_at.is_(None))
        elif status == "archived":
            filters.append(Category.archived_at.is_not(None))

        if search and search.strip():
            filters.append(Category.name.ilike(f"%{search.strip()}%"))

        count_stmt = select(func.count()).select_from(Category)
        for f in filters:
            count_stmt = count_stmt.where(f)
        total = self.db.scalar(count_stmt) or 0

        stmt = (
            select(Category, func.coalesce(count_subq.c.active_products, 0))
            .outerjoin(
                count_subq, count_subq.c.category_id == Category.id
            )
        )
        for f in filters:
            stmt = stmt.where(f)

        order_field = sort_by if sort_by in CATEGORY_SORT_FIELDS else "sort_order"
        direction = desc if sort_order.lower() == "desc" else asc
        stmt = stmt.order_by(
            direction(getattr(Category, order_field)), Category.name
        )
        stmt = stmt.offset((page - 1) * page_size).limit(page_size)

        rows = self.db.execute(stmt).all()
        return [(row[0], int(row[1])) for row in rows], total

    def name_exists(
        self, name: str, exclude_id: uuid.UUID | None = None
    ) -> bool:
        """True when another category already uses this name."""
        stmt = select(Category.id).where(Category.name == name)
        if exclude_id is not None:
            stmt = stmt.where(Category.id != exclude_id)
        return self.db.scalar(stmt) is not None


class ProductVariantRepository(BaseRepository[ProductVariant]):
    """Persistence for product variants (loaded on demand — no N+1)."""

    model = ProductVariant

    def get_for_update(self, variant_id: uuid.UUID) -> ProductVariant | None:
        """Fetch a variant with a row-level lock.

        Used when a purchase receipt rewrites a variant's selling price, so
        concurrent receipts and catalog edits serialize instead of losing
        one write.
        """
        stmt = (
            select(ProductVariant)
            .where(ProductVariant.id == variant_id)
            .with_for_update()
        )
        return self.db.execute(stmt).scalar_one_or_none()

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[ProductVariant]:
        """All variants for one product, active first then by name."""
        stmt = select(ProductVariant).where(
            ProductVariant.product_id == product_id
        )
        if not include_archived:
            stmt = stmt.where(ProductVariant.archived_at.is_(None))
        stmt = stmt.order_by(
            ProductVariant.archived_at.is_not(None),
            ProductVariant.name.asc(),
            ProductVariant.id,
        )
        return list(self.db.scalars(stmt).all())

    def name_exists_for_product(
        self,
        product_id: uuid.UUID,
        name: str,
        exclude_id: uuid.UUID | None = None,
    ) -> bool:
        stmt = select(ProductVariant.id).where(
            ProductVariant.product_id == product_id,
            ProductVariant.name == name,
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductVariant.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def barcode_exists(
        self, barcode: str, exclude_id: uuid.UUID | None = None
    ) -> bool:
        stmt = select(ProductVariant.id).where(
            ProductVariant.barcode == barcode
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductVariant.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def find_by_barcode(
        self, barcode: str, *, include_archived: bool = False
    ) -> ProductVariant | None:
        stmt = select(ProductVariant).where(
            ProductVariant.barcode == barcode
        )
        if not include_archived:
            stmt = stmt.where(ProductVariant.archived_at.is_(None))
        return self.db.scalar(stmt)


class SellingUnitRepository(BaseRepository[ProductSellingUnit]):
    """Persistence for commercial selling units."""

    model = ProductSellingUnit

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[ProductSellingUnit]:
        stmt = select(ProductSellingUnit).where(
            ProductSellingUnit.product_id == product_id
        )
        if not include_archived:
            stmt = stmt.where(ProductSellingUnit.archived_at.is_(None))
        stmt = stmt.order_by(
            ProductSellingUnit.is_base_unit.desc(),
            ProductSellingUnit.multiplier.asc(),
            ProductSellingUnit.name.asc(),
        )
        return list(self.db.scalars(stmt).all())

    def get_base_unit(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> ProductSellingUnit | None:
        stmt = select(ProductSellingUnit).where(
            ProductSellingUnit.product_id == product_id,
            ProductSellingUnit.is_base_unit.is_(True),
        )
        if not include_archived:
            stmt = stmt.where(ProductSellingUnit.archived_at.is_(None))
        return self.db.scalar(stmt)

    def name_exists_for_product(
        self,
        product_id: uuid.UUID,
        name: str,
        exclude_id: uuid.UUID | None = None,
    ) -> bool:
        stmt = select(ProductSellingUnit.id).where(
            ProductSellingUnit.product_id == product_id,
            ProductSellingUnit.name == name,
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductSellingUnit.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def barcode_exists(
        self, barcode: str, exclude_id: uuid.UUID | None = None
    ) -> bool:
        """Barcode unique across selling units (and products checked in service)."""
        stmt = select(ProductSellingUnit.id).where(
            ProductSellingUnit.barcode == barcode
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductSellingUnit.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def find_by_barcode(
        self, barcode: str, *, include_archived: bool = False
    ) -> ProductSellingUnit | None:
        stmt = select(ProductSellingUnit).where(
            ProductSellingUnit.barcode == barcode
        )
        if not include_archived:
            stmt = stmt.where(ProductSellingUnit.archived_at.is_(None))
        return self.db.scalar(stmt)


class PurchaseUnitRepository(BaseRepository[ProductPurchaseUnit]):
    """Persistence for purchase packaging units."""

    model = ProductPurchaseUnit

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[ProductPurchaseUnit]:
        stmt = select(ProductPurchaseUnit).where(
            ProductPurchaseUnit.product_id == product_id
        )
        if not include_archived:
            stmt = stmt.where(ProductPurchaseUnit.archived_at.is_(None))
        stmt = stmt.order_by(
            ProductPurchaseUnit.is_default.desc(),
            ProductPurchaseUnit.multiplier.asc(),
            ProductPurchaseUnit.name.asc(),
        )
        return list(self.db.scalars(stmt).all())

    def name_exists_for_product(
        self,
        product_id: uuid.UUID,
        name: str,
        exclude_id: uuid.UUID | None = None,
    ) -> bool:
        stmt = select(ProductPurchaseUnit.id).where(
            ProductPurchaseUnit.product_id == product_id,
            ProductPurchaseUnit.name == name,
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductPurchaseUnit.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def barcode_exists(
        self, barcode: str, exclude_id: uuid.UUID | None = None
    ) -> bool:
        stmt = select(ProductPurchaseUnit.id).where(
            ProductPurchaseUnit.barcode == barcode
        )
        if exclude_id is not None:
            stmt = stmt.where(ProductPurchaseUnit.id != exclude_id)
        return self.db.scalar(stmt) is not None

    def find_by_barcode(
        self, barcode: str, *, include_archived: bool = False
    ) -> ProductPurchaseUnit | None:
        stmt = select(ProductPurchaseUnit).where(
            ProductPurchaseUnit.barcode == barcode
        )
        if not include_archived:
            stmt = stmt.where(ProductPurchaseUnit.archived_at.is_(None))
        return self.db.scalar(stmt)

    def get_default(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> ProductPurchaseUnit | None:
        stmt = select(ProductPurchaseUnit).where(
            ProductPurchaseUnit.product_id == product_id,
            ProductPurchaseUnit.is_default.is_(True),
        )
        if not include_archived:
            stmt = stmt.where(ProductPurchaseUnit.archived_at.is_(None))
        return self.db.scalar(stmt)


class StockPackageRepository(BaseRepository[ProductStockPackage]):
    """Persistence for sealed full-package counts."""

    model = ProductStockPackage

    def list_for_product(
        self, product_id: uuid.UUID, *, include_archived: bool = False
    ) -> list[ProductStockPackage]:
        stmt = select(ProductStockPackage).where(
            ProductStockPackage.product_id == product_id
        )
        if not include_archived:
            stmt = stmt.where(ProductStockPackage.archived_at.is_(None))
        stmt = stmt.order_by(ProductStockPackage.purchase_unit_id)
        return list(self.db.scalars(stmt).all())

    def get_for_unit(
        self, product_id: uuid.UUID, purchase_unit_id: uuid.UUID
    ) -> ProductStockPackage | None:
        stmt = select(ProductStockPackage).where(
            ProductStockPackage.product_id == product_id,
            ProductStockPackage.purchase_unit_id == purchase_unit_id,
        )
        return self.db.scalar(stmt)
