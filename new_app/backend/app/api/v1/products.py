"""Product, variant, selling unit & barcode API endpoints (Phase 5 + 6).

Endpoints:
- GET    /api/v1/products                      — List products (paginated, search, filter, sort)
- GET    /api/v1/products/search               — Bounded search (text + exact barcode)
- GET    /api/v1/products/low-stock            — Active products at/below low-stock threshold
- GET    /api/v1/products/barcode-lookup       — Unified barcode scan (Phase 8 ready)
- GET    /api/v1/products/{id}                 — Get product by ID
- POST   /api/v1/products                      — Create product
- PUT    /api/v1/products/{id}                 — Update product (partial)
- DELETE /api/v1/products/{id}                 — Archive product (soft-delete)
- GET    /api/v1/products/{id}/variants        — List variants (on demand)
- GET    /api/v1/products/{id}/barcodes        — List additional barcodes
- PUT    /api/v1/products/{id}/barcodes        — Replace additional barcodes
- POST   /api/v1/products/{id}/variants        — Create variant
- PUT    /api/v1/products/{id}/variants/{vid}  — Update variant
- DELETE /api/v1/products/{id}/variants/{vid}  — Archive variant (?permanent=true hard-deletes)
- GET    /api/v1/products/{id}/selling-units   — List selling units (on demand)
- POST   /api/v1/products/{id}/selling-units   — Create selling unit
- PUT    /api/v1/products/{id}/selling-units/{uid}  — Update selling unit
- DELETE /api/v1/products/{id}/selling-units/{uid}  — Archive selling unit (?permanent=true hard-deletes)
- GET    /api/v1/products/{id}/purchase-units  — List purchase units (on demand)
- POST   /api/v1/products/{id}/purchase-units  — Create purchase unit
- PUT    /api/v1/products/{id}/purchase-units/{uid} — Update purchase unit
- DELETE /api/v1/products/{id}/purchase-units/{uid} — Archive purchase unit (?permanent=true hard-deletes)
- GET    /api/v1/products/{id}/packaging-state — Full packages + loose base
- POST   /api/v1/products/{id}/packaging-state/receive — Receive sealed packages
- POST   /api/v1/products/{id}/packaging-state/sell     — Consume base (may break)
- POST   /api/v1/products/{id}/packaging-state/sell-packages — Sell sealed packages

Authorization uses the Phase 4 permission infrastructure
(require_permission + PermissionScope). Variants/selling/purchase units reuse
product_view / product_create / product_update / product_archive.
"""

from __future__ import annotations

import math
import uuid
from decimal import Decimal

from fastapi import APIRouter, Depends, Query, Response
from sqlalchemy.orm import Session

from app.api.dependencies import require_permission
from app.core.constants import DEFAULT_PAGE_SIZE, MAX_PAGE_SIZE
from app.core.exceptions import ValidationError
from app.db.session import get_db
from app.models.catalog import Product
from app.models.enums import PermissionScope
from app.models.user import User
from app.schemas.catalog import (
    BarcodeLookupResponse,
    ProductAvailableRequest,
    PackagingStateResponse,
    ProductBarcodeListResponse,
    ProductBarcodeResponse,
    ProductBarcodesReplaceRequest,
    ProductBulkCategoryRequest,
    ProductBulkDeleteRequest,
    ProductBulkResult,
    ProductCreateRequest,
    ProductListResponse,
    ProductResponse,
    ProductSearchResponse,
    ProductUpdateRequest,
    ProductVariantCreateRequest,
    ProductVariantListResponse,
    ProductVariantResponse,
    ProductVariantUpdateRequest,
    PurchaseUnitCreateRequest,
    PurchaseUnitListResponse,
    PurchaseUnitResponse,
    PurchaseUnitUpdateRequest,
    SellingUnitCreateRequest,
    SellingUnitListResponse,
    SellingUnitResponse,
    SellingUnitUpdateRequest,
)
from app.schemas.common import StrictBaseModel
from app.services.catalog import (
    BarcodeLookupService,
    ProductBarcodeService,
    ProductService,
    ProductVariantService,
    PurchaseUnitService,
    SellingUnitService,
)
from app.services.promotions import PromotionService

router = APIRouter()

#: Hard cap for the explicit "select all matching products" picker action.
#: It is far above a realistic catalogue while still bounding one response.
SELECT_ALL_MAX = 20_000

#: Hard cap for the URL-based ``exclude_ids`` list only. A dashboard or
#: script that passes ids in a query string stays bounded (a URL has a
#: transport limit), but the PICKER never uses that form: its draft is sent
#: in a request body (``POST /products/available``) where the transport has
#: no such limit, so a purchase with thousands of lines works. The list has
#: no logical maximum — :func:`_exclude_ids` only de-duplicates it.
MAX_URL_EXCLUDE_IDS = 1_000


def _exclude_ids(
    raw: list[uuid.UUID] | None, *, url_bound: bool = False
) -> list[uuid.UUID]:
    """De-duplicate an exclusion list (duplicates only widen the statement).

    ``url_bound`` applies the transport bound of a query string; the request
    body path (``POST /products/available``) is unbounded and chunked in SQL,
    so a draft with thousands of staged products is excluded in full.
    """
    unique = list(dict.fromkeys(raw or []))
    if url_bound and len(unique) > MAX_URL_EXCLUDE_IDS:
        raise ValidationError(
            message=(
                "A query-string exclusion is limited to "
                f"{MAX_URL_EXCLUDE_IDS} ids; use POST /products/available "
                "for a larger document"
            ),
            details={"count": len(unique), "max": MAX_URL_EXCLUDE_IDS},
            code="PRODUCT_EXCLUDE_TOO_MANY",
        )
    return unique


def _available_response(
    service: ProductService,
    items,
    total: int,
    page: int,
    page_size: int,
) -> ProductListResponse:
    return ProductListResponse(
        items=attach_promotions(
            service.db, [to_product_response(p) for p in items]
        ),
        total=total,
        page=page,
        page_size=page_size,
        pages=_pages(total, page_size),
    )


def _get_product_service(db: Session = Depends(get_db)) -> ProductService:
    return ProductService(db)


def _get_variant_service(db: Session = Depends(get_db)) -> ProductVariantService:
    return ProductVariantService(db)


def _get_selling_unit_service(db: Session = Depends(get_db)) -> SellingUnitService:
    return SellingUnitService(db)


def _get_purchase_unit_service(db: Session = Depends(get_db)) -> PurchaseUnitService:
    return PurchaseUnitService(db)


def _get_barcode_service(db: Session = Depends(get_db)) -> BarcodeLookupService:
    return BarcodeLookupService(db)


def _get_product_barcode_service(
    db: Session = Depends(get_db),
) -> ProductBarcodeService:
    return ProductBarcodeService(db)


def to_product_response(product: Product) -> ProductResponse:
    """Map a Product model to its API response (includes category name)."""
    response = ProductResponse.model_validate(product)
    response.category_name = product.category.name if product.category else None
    return response


def attach_promotions(db: Session, responses: list[ProductResponse]) -> list[ProductResponse]:
    """Phase 18 — attach each product's ACTIVE promotion (ONE query).

    The effective promotional price comes from the same domain function
    the checkout uses (``promotional_unit_price``), so POS, catalog and
    sale resolution always agree on one number. ``products.price`` stays
    untouched — the retail price remains the original value.
    """
    if not responses:
        return responses
    infos = PromotionService(db).promotion_info_for(
        {r.id: r.price for r in responses}
    )
    for response in responses:
        response.promotion = infos.get(response.id)
    return responses


def _pages(total: int, page_size: int) -> int:
    return math.ceil(total / page_size) if total > 0 and page_size > 0 else 1


# ---------------------------------------------------------------------------
# Barcode lookup (Phase 6 → Phase 8 ready) — MUST precede /{product_id}
# ---------------------------------------------------------------------------


@router.get(
    "/barcode-lookup",
    response_model=BarcodeLookupResponse,
    summary="Barcode lookup",
    tags=["products"],
)
def barcode_lookup(
    barcode: str = Query(
        ..., min_length=1, max_length=50, description="Exact barcode to resolve"
    ),
    include_archived: bool = Query(
        False, description="Include archived records (default: active only)"
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: BarcodeLookupService = Depends(_get_barcode_service),
) -> BarcodeLookupResponse:
    """Resolve a scanned barcode to product, variant, or selling unit.

    Lookup order: selling unit → variant → product (exact match).
    Used by POS scan flows in Phase 8; no sale mutation here.
    """
    return service.lookup(barcode, include_archived=include_archived)


@router.get(
    "",
    response_model=ProductListResponse,
    summary="List products",
    tags=["products"],
)
def list_products(
    page: int = Query(1, ge=1, description="Page number (1-indexed)"),
    page_size: int = Query(
        DEFAULT_PAGE_SIZE, ge=1, le=MAX_PAGE_SIZE, description="Items per page"
    ),
    limit: int | None = Query(
        None,
        ge=1,
        le=MAX_PAGE_SIZE,
        description="Alias for page_size (API blueprint compatibility)",
    ),
    search: str | None = Query(
        None, max_length=200, description="Name or barcode substring"
    ),
    category_id: uuid.UUID | None = Query(None, description="Filter by category"),
    status: str = Query(
        "active",
        pattern="^(active|archived|all)$",
        description="Archive filter: active (default), archived, or all",
    ),
    sort_by: str = Query(
        "name",
        pattern="^(name|barcode|price|cost|profit|quantity|created_at|updated_at)$",
        description="Sort field (allowlisted; `profit` = price - cost)",
    ),
    sort_order: str = Query(
        "asc", pattern="^(asc|desc)$", description="Sort direction"
    ),
    exclude_ids: list[uuid.UUID] | None = Query(
        None,
        description=(
            "Product ids to omit from the result (repeat the parameter). "
            "Used by document pickers to hide already-added products; the "
            "total and the pages describe the eligible set."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductListResponse:
    """List products with pagination, search, category and archive filters."""
    effective_page_size = limit if limit is not None else page_size
    items, total = service.list(
        page=page,
        page_size=effective_page_size,
        search=search,
        category_id=category_id,
        status=status,
        sort_by=sort_by,
        sort_order=sort_order,
        exclude_ids=_exclude_ids(exclude_ids, url_bound=True),
    )
    return _available_response(service, items, total, page, effective_page_size)


@router.get(
    "/select-all",
    response_model=ProductListResponse,
    summary="Select all products matching a picker filter",
    tags=["products"],
)
def select_all_products(
    search: str | None = Query(None, max_length=200),
    category_id: uuid.UUID | None = Query(None),
    exclude_ids: list[uuid.UUID] | None = Query(
        None,
        description=(
            "Product ids to omit (already on the document). Same exclusion "
            "rule as GET /products."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductListResponse:
    """Every ACTIVE product matching the current picker filter.

    The purchase product picker uses this for its explicit "select all
    matching" action instead of walking pages in Flutter. The same search
    and category predicates as ``GET /products`` apply, and the hard cap
    keeps an accidental unbounded response from exhausting memory.
    ``exclude_ids`` uses the identical rule as ``GET /products``, so "select
    all matching" can never re-add a product that is already staged.
    """
    items, total = service.list(
        page=1,
        page_size=SELECT_ALL_MAX,
        search=search,
        category_id=category_id,
        status="active",
        sort_by="name",
        sort_order="asc",
        exclude_ids=_exclude_ids(exclude_ids, url_bound=True),
    )
    return ProductListResponse(
        items=[to_product_response(p) for p in items],
        total=total,
        page=1,
        page_size=SELECT_ALL_MAX,
        pages=1,
    )


@router.post(
    "/available",
    response_model=ProductListResponse,
    summary="Eligible products for a document picker",
    tags=["products"],
)
def available_products(
    request: ProductAvailableRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductListResponse:
    """One page of ACTIVE products that are NOT already on the document.

    The exclusion is a SQL predicate shared by every other filter, so the
    ``total`` and the page window describe the eligible set: paging can
    never skip or repeat a row because excluded products sat between two
    pages. ``exclude_ids`` travels in the body (no URL length limit) and is
    chunked inside the query, so a purchase with thousands of staged lines
    still works.
    """
    page_size = min(request.page_size, MAX_PAGE_SIZE)
    items, total = service.list(
        page=request.page,
        page_size=page_size,
        search=request.search,
        category_id=request.category_id,
        status="active",
        sort_by="name",
        sort_order="asc",
        exclude_ids=_exclude_ids(request.exclude_ids),
    )
    return _available_response(service, items, total, request.page, page_size)


@router.post(
    "/select-all",
    response_model=ProductListResponse,
    summary="Select all products matching a picker filter",
    tags=["products"],
)
def select_all_products_for_picker(
    request: ProductAvailableRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductListResponse:
    """Every ACTIVE product matching the filter and NOT already added.

    The body form of :func:`select_all_products`: same query, same
    restriction, but the exclusion list is not limited by a URL.
    """
    items, total = service.list(
        page=1,
        page_size=SELECT_ALL_MAX,
        search=request.search,
        category_id=request.category_id,
        status="active",
        sort_by="name",
        sort_order="asc",
        exclude_ids=_exclude_ids(request.exclude_ids),
    )
    return ProductListResponse(
        items=[to_product_response(p) for p in items],
        total=total,
        page=1,
        page_size=SELECT_ALL_MAX,
        pages=1,
    )


@router.get(
    "/search",
    response_model=ProductSearchResponse,
    summary="Search products",
    tags=["products"],
)
def search_products(
    q: str | None = Query(
        None, max_length=200, description="Search text (name or barcode)"
    ),
    barcode: str | None = Query(
        None, max_length=50, description="Exact barcode lookup (POS scan)"
    ),
    include_archived: bool = Query(
        False, description="Include archived products (default: active only)"
    ),
    limit: int = Query(20, ge=1, le=50, description="Bounded result size"),
    exclude_ids: list[uuid.UUID] | None = Query(
        None,
        description=(
            "Product ids to omit from the result (repeat the parameter). "
            "Used by document pickers to hide already-added products; the "
            "total describes the eligible set."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductSearchResponse:
    """Efficient bounded catalog search. Exact barcode takes precedence."""
    items, total = service.search(
        text=q,
        barcode=barcode,
        include_archived=include_archived,
        limit=limit,
        exclude_ids=_exclude_ids(exclude_ids, url_bound=True),
    )
    return ProductSearchResponse(
        items=attach_promotions(
            service.db, [to_product_response(p) for p in items]
        ),
        total=total,
    )


@router.get(
    "/low-stock",
    response_model=ProductListResponse,
    summary="List low-stock products",
    tags=["products"],
)
def list_low_stock_products(
    page: int = Query(1, ge=1),
    page_size: int = Query(DEFAULT_PAGE_SIZE, ge=1, le=MAX_PAGE_SIZE),
    threshold: Decimal | None = Query(
        None,
        ge=0,
        description="Optional override threshold (otherwise per-product "
        "low_stock_threshold is used)",
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductListResponse:
    """Active products whose quantity is at or below the low-stock threshold."""
    items, total = service.list_low_stock(
        page=page, page_size=page_size, threshold=threshold
    )
    return ProductListResponse(
        items=attach_promotions(
            service.db, [to_product_response(p) for p in items]
        ),
        total=total,
        page=page,
        page_size=page_size,
        pages=_pages(total, page_size),
    )


@router.get(
    "/{product_id}",
    response_model=ProductResponse,
    summary="Get product",
    tags=["products"],
)
def get_product(
    product_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductService = Depends(_get_product_service),
) -> ProductResponse:
    """Get a single product by ID."""
    product = service.get(product_id)
    return attach_promotions(service.db, [to_product_response(product)])[0]


@router.post(
    "",
    response_model=ProductResponse,
    status_code=201,
    summary="Create product",
    tags=["products"],
)
def create_product(
    request: ProductCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_CREATE)),
    service: ProductService = Depends(_get_product_service),
) -> ProductResponse:
    """Create a new product. Barcode must be unique when provided."""
    product = service.create(request)
    return attach_promotions(service.db, [to_product_response(product)])[0]


@router.put(
    "/{product_id}",
    response_model=ProductResponse,
    summary="Update product",
    tags=["products"],
)
def update_product(
    product_id: uuid.UUID,
    request: ProductUpdateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: ProductService = Depends(_get_product_service),
) -> ProductResponse:
    """Partial update — only fields present in the body are changed."""
    product = service.update(product_id, request)
    return attach_promotions(service.db, [to_product_response(product)])[0]


@router.delete(
    "/{product_id}",
    response_model=ProductResponse,
    summary="Archive product",
    tags=["products"],
)
def archive_product(
    product_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_ARCHIVE)),
    service: ProductService = Depends(_get_product_service),
) -> ProductResponse:
    """Archive (soft-delete) a product. Never destroys historical data."""
    product = service.archive(product_id)
    return attach_promotions(service.db, [to_product_response(product)])[0]


# ---------------------------------------------------------------------------
# Bulk catalog operations (multi-select on the Products screen)
# ---------------------------------------------------------------------------


def _bulk_result(
    products: list[Product],
    rejected: list[dict],
    requested: int,
) -> ProductBulkResult:
    """Build the per-request outcome shared by both bulk endpoints."""
    return ProductBulkResult(
        requested=requested,
        succeeded=len(products),
        product_ids=[p.id for p in products],
        rejected=rejected,
    )


@router.post(
    "/bulk/category",
    response_model=ProductBulkResult,
    summary="Assign one category to many products",
    tags=["products", "bulk"],
)
def bulk_assign_category(
    request: ProductBulkCategoryRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: ProductService = Depends(_get_product_service),
) -> ProductBulkResult:
    """Set the category of every selected product in ONE transaction.

    Only ``category_id`` changes: prices, cost, stock, barcodes and names
    are untouched, and no product is created. The destination category is
    validated with the same rule the create/update paths use, so an
    unknown or archived category rejects the whole request (422) and the
    catalog stays exactly as it was.

    Ids that no longer exist are reported in ``rejected`` — never skipped
    silently.
    """
    products, rejected = service.assign_category(
        request.product_ids, request.category_id
    )
    return _bulk_result(products, rejected, len(set(request.product_ids)))


@router.post(
    "/bulk/archive",
    response_model=ProductBulkResult,
    summary="Archive many products",
    tags=["products", "bulk"],
)
def bulk_archive_products(
    request: ProductBulkDeleteRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_ARCHIVE)),
    service: ProductService = Depends(_get_product_service),
) -> ProductBulkResult:
    """Archive every selected product in ONE transaction.

    This is the catalog's existing deletion policy (soft delete) applied to
    a selection: historical sale, purchase, return, invoice and stock
    movement rows are never cascaded, and the products' barcodes are
    released for reuse exactly as the single-product delete does.

    Ids that no longer exist are reported in ``rejected``.
    """
    products, rejected = service.archive_many(request.product_ids)
    return _bulk_result(products, rejected, len(set(request.product_ids)))


# ---------------------------------------------------------------------------
# Variants (Phase 6)
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Additional barcodes — one product, many codes
# ---------------------------------------------------------------------------


def _barcode_response(row) -> ProductBarcodeResponse:
    return ProductBarcodeResponse.model_validate(row)


@router.get(
    "/{product_id}/barcodes",
    response_model=ProductBarcodeListResponse,
    summary="List additional product barcodes",
    tags=["products", "barcodes"],
)
def list_product_barcodes(
    product_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductBarcodeService = Depends(_get_product_barcode_service),
) -> ProductBarcodeListResponse:
    """Secondary barcodes of one product (the main barcode is on the product)."""
    items = service.list_for_product(product_id)
    return ProductBarcodeListResponse(
        items=[_barcode_response(row) for row in items], total=len(items)
    )


@router.put(
    "/{product_id}/barcodes",
    response_model=ProductBarcodeListResponse,
    summary="Replace additional product barcodes",
    tags=["products", "barcodes"],
)
def replace_product_barcodes(
    product_id: uuid.UUID,
    request: ProductBarcodesReplaceRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: ProductBarcodeService = Depends(_get_product_barcode_service),
) -> ProductBarcodeListResponse:
    """Set the product's exact secondary barcode list ([] clears it).

    The main barcode is untouched. Every code must be unique across all
    products and different from this product's main barcode.
    """
    items = service.replace(product_id, request)
    return ProductBarcodeListResponse(
        items=[_barcode_response(row) for row in items], total=len(items)
    )


def _variant_response(variant) -> ProductVariantResponse:
    return ProductVariantResponse.model_validate(variant)


@router.get(
    "/{product_id}/variants",
    response_model=ProductVariantListResponse,
    summary="List product variants",
    tags=["products", "variants"],
)
def list_variants(
    product_id: uuid.UUID,
    include_archived: bool = Query(False, description="Include archived variants"),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: ProductVariantService = Depends(_get_variant_service),
) -> ProductVariantListResponse:
    """List variants for one product (on demand — not with product list)."""
    items = service.list_for_product(
        product_id, include_archived=include_archived
    )
    return ProductVariantListResponse(
        items=[_variant_response(v) for v in items],
        total=len(items),
    )


@router.post(
    "/{product_id}/variants",
    response_model=ProductVariantResponse,
    status_code=201,
    summary="Create product variant",
    tags=["products", "variants"],
)
def create_variant(
    product_id: uuid.UUID,
    request: ProductVariantCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_CREATE)),
    service: ProductVariantService = Depends(_get_variant_service),
) -> ProductVariantResponse:
    """Create a variant. barcode unique when provided; price NULL = inherit."""
    variant = service.create(product_id, request)
    return _variant_response(variant)


@router.put(
    "/{product_id}/variants/{variant_id}",
    response_model=ProductVariantResponse,
    summary="Update product variant",
    tags=["products", "variants"],
)
def update_variant(
    product_id: uuid.UUID,
    variant_id: uuid.UUID,
    request: ProductVariantUpdateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: ProductVariantService = Depends(_get_variant_service),
) -> ProductVariantResponse:
    """Partial update of a variant."""
    # Ensure variant belongs to the path product.
    variant = service.get(variant_id)
    if str(variant.product_id) != str(product_id):
        from app.core.exceptions import NotFoundError

        raise NotFoundError(
            message="Variant not found for this product",
            details={"variant_id": str(variant_id)},
        )
    variant = service.update(variant_id, request)
    return _variant_response(variant)


@router.delete(
    "/{product_id}/variants/{variant_id}",
    response_model=ProductVariantResponse,
    summary="Archive or permanently delete a product variant",
    tags=["products", "variants"],
)
def archive_variant(
    product_id: uuid.UUID,
    variant_id: uuid.UUID,
    permanent: bool = Query(
        False,
        description=(
            "Physically delete the variant (204 No Content) instead of "
            "archiving. Rejected with 409 when any sale, purchase, "
            "return, inventory, pack, or invoice record references it."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_ARCHIVE)),
    service: ProductVariantService = Depends(_get_variant_service),
) -> ProductVariantResponse:
    """Archive (soft-delete) a variant, or permanently delete it.

    Default (``permanent=false``): archive — 200, history untouched.
    ``permanent=true``: hard delete — 204 when no record references the
    variant; 409 with structured ``details.references`` when blocked.
    """
    variant = service.get(variant_id)
    if str(variant.product_id) != str(product_id):
        from app.core.exceptions import NotFoundError

        raise NotFoundError(
            message="Variant not found for this product",
            details={"variant_id": str(variant_id)},
        )
    if permanent:
        service.delete_permanently(variant_id)
        return Response(status_code=204)
    variant = service.archive(variant_id)
    return _variant_response(variant)


# ---------------------------------------------------------------------------
# Selling units (Phase 6)
# ---------------------------------------------------------------------------


@router.get(
    "/{product_id}/selling-units",
    response_model=SellingUnitListResponse,
    summary="List selling units",
    tags=["products", "selling-units"],
)
def list_selling_units(
    product_id: uuid.UUID,
    include_archived: bool = Query(False, description="Include archived units"),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: SellingUnitService = Depends(_get_selling_unit_service),
) -> SellingUnitListResponse:
    """List selling units for one product with derived availability."""
    items = service.list_for_product(
        product_id, include_archived=include_archived
    )
    return SellingUnitListResponse(items=items, total=len(items))


@router.post(
    "/{product_id}/selling-units",
    response_model=SellingUnitResponse,
    status_code=201,
    summary="Create selling unit",
    tags=["products", "selling-units"],
)
def create_selling_unit(
    product_id: uuid.UUID,
    request: SellingUnitCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_CREATE)),
    service: SellingUnitService = Depends(_get_selling_unit_service),
) -> SellingUnitResponse:
    """Create a selling unit (piece ×1 / box ×24 / …). Exactly one base unit."""
    return service.create(product_id, request)


@router.put(
    "/{product_id}/selling-units/{unit_id}",
    response_model=SellingUnitResponse,
    summary="Update selling unit",
    tags=["products", "selling-units"],
)
def update_selling_unit(
    product_id: uuid.UUID,
    unit_id: uuid.UUID,
    request: SellingUnitUpdateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: SellingUnitService = Depends(_get_selling_unit_service),
) -> SellingUnitResponse:
    """Partial update of a selling unit."""
    unit = service.get(unit_id)
    if str(unit.product_id) != str(product_id):
        from app.core.exceptions import NotFoundError

        raise NotFoundError(
            message="Selling unit not found for this product",
            details={"unit_id": str(unit_id)},
        )
    return service.update(unit_id, request)


@router.delete(
    "/{product_id}/selling-units/{unit_id}",
    response_model=SellingUnitResponse,
    summary="Archive or permanently delete a selling unit",
    tags=["products", "selling-units"],
)
def archive_selling_unit(
    product_id: uuid.UUID,
    unit_id: uuid.UUID,
    permanent: bool = Query(
        False,
        description=(
            "Physically delete the selling unit (204 No Content) instead "
            "of archiving. Rejected with 409 when any pack item or "
            "invoice document line references it."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_ARCHIVE)),
    service: SellingUnitService = Depends(_get_selling_unit_service),
) -> SellingUnitResponse:
    """Archive (soft-delete) a selling unit, or permanently delete it.

    Default (``permanent=false``): archive — 200 (cannot archive the sole
    base unit). ``permanent=true``: hard delete — 204 when unreferenced
    (409 with structured ``details.references`` when blocked).
    """
    unit = service.get(unit_id)
    if str(unit.product_id) != str(product_id):
        from app.core.exceptions import NotFoundError

        raise NotFoundError(
            message="Selling unit not found for this product",
            details={"unit_id": str(unit_id)},
        )
    if permanent:
        service.delete_permanently(unit_id)
        return Response(status_code=204)
    return service.archive(unit_id)


# ---------------------------------------------------------------------------
# Purchase units + packaging state (Phase 6 architectural correction)
# ---------------------------------------------------------------------------


class PackagingReceiveRequest(StrictBaseModel):
    purchase_unit_id: uuid.UUID
    quantity: Decimal
    reason: str | None = None
    unit_cost: Decimal | None = None  # Phase 7: cost per package → PMP


class PackagingSellRequest(StrictBaseModel):
    base_quantity: Decimal
    reason: str | None = None


class PackagingSellPackagesRequest(StrictBaseModel):
    purchase_unit_id: uuid.UUID
    quantity: Decimal
    reason: str | None = None


@router.get(
    "/{product_id}/purchase-units",
    response_model=PurchaseUnitListResponse,
    summary="List purchase units",
    tags=["products", "purchase-units"],
)
def list_purchase_units(
    product_id: uuid.UUID,
    include_archived: bool = Query(False, description="Include archived units"),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PurchaseUnitListResponse:
    """List purchase packaging units for one product with full-package counts."""
    items = service.list_units(product_id, include_archived=include_archived)
    return PurchaseUnitListResponse(items=items, total=len(items))


@router.post(
    "/{product_id}/purchase-units",
    response_model=PurchaseUnitResponse,
    status_code=201,
    summary="Create purchase unit",
    tags=["products", "purchase-units"],
)
def create_purchase_unit(
    product_id: uuid.UUID,
    request: PurchaseUnitCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_CREATE)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PurchaseUnitResponse:
    """Create a purchase packaging unit (Box ×24, Carton ×48, …). No selling price."""
    return service.create_unit(product_id, request)


@router.put(
    "/{product_id}/purchase-units/{unit_id}",
    response_model=PurchaseUnitResponse,
    summary="Update purchase unit",
    tags=["products", "purchase-units"],
)
def update_purchase_unit(
    product_id: uuid.UUID,
    unit_id: uuid.UUID,
    request: PurchaseUnitUpdateRequest,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_UPDATE)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PurchaseUnitResponse:
    """Partial update of a purchase unit."""
    return service.update_unit(product_id, unit_id, request)


@router.delete(
    "/{product_id}/purchase-units/{unit_id}",
    status_code=204,
    response_class=Response,
    summary="Archive or permanently delete a purchase unit",
    tags=["products", "purchase-units"],
)
def archive_purchase_unit(
    product_id: uuid.UUID,
    unit_id: uuid.UUID,
    permanent: bool = Query(
        False,
        description=(
            "Physically delete the purchase unit (204 No Content) instead "
            "of archiving. Rejected with 409 when purchase lines, "
            "inventory movements, or sealed stock packages reference it."
        ),
    ),
    user: User = Depends(require_permission(PermissionScope.PRODUCT_ARCHIVE)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> Response:
    """Archive (soft-delete) a purchase unit, or permanently delete it.

    Default (``permanent=false``): archive — 204 (blocked while full
    packages remain). ``permanent=true``: hard delete — 204 when
    unreferenced (409 with structured ``details.references`` when
    blocked).
    """
    if permanent:
        service.delete_unit_permanently(product_id, unit_id)
    else:
        service.archive_unit(product_id, unit_id)
    return Response(status_code=204)


@router.get(
    "/{product_id}/packaging-state",
    response_model=PackagingStateResponse,
    summary="Get packaging state",
    tags=["products", "packaging"],
)
def get_packaging_state(
    product_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PRODUCT_VIEW)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PackagingStateResponse:
    """Full packages + loose base + total base for one product."""
    return service.packaging_state(product_id)


@router.post(
    "/{product_id}/packaging-state/receive",
    response_model=PackagingStateResponse,
    summary="Receive sealed packages",
    tags=["products", "packaging"],
)
def receive_packages(
    product_id: uuid.UUID,
    request: PackagingReceiveRequest,
    user: User = Depends(require_permission(PermissionScope.INVENTORY_ADJUST)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PackagingStateResponse:
    """Receive N sealed packages in document unit; base qty increases by N×mult.

    Optional `unit_cost` (cost per package) updates product.avg_cost (PMP).
    """
    return service.receive(
        product_id,
        request.purchase_unit_id,
        request.quantity,
        reason=request.reason,
        unit_cost=request.unit_cost,
    )


@router.post(
    "/{product_id}/packaging-state/sell",
    response_model=PackagingStateResponse,
    summary="Consume base quantity (may break packages)",
    tags=["products", "packaging"],
)
def sell_base(
    product_id: uuid.UUID,
    request: PackagingSellRequest,
    user: User = Depends(require_permission(PermissionScope.INVENTORY_ADJUST)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PackagingStateResponse:
    """Consume base units; may open sealed packages (explicit PACKAGE_BREAK events)."""
    return service.sell(
        product_id,
        request.base_quantity,
        reason=request.reason,
    )


@router.post(
    "/{product_id}/packaging-state/sell-packages",
    response_model=PackagingStateResponse,
    summary="Sell sealed packages",
    tags=["products", "packaging"],
)
def sell_sealed_packages(
    product_id: uuid.UUID,
    request: PackagingSellPackagesRequest,
    user: User = Depends(require_permission(PermissionScope.INVENTORY_ADJUST)),
    service: PurchaseUnitService = Depends(_get_purchase_unit_service),
) -> PackagingStateResponse:
    """Sell N sealed packages of a purchase unit without breaking others."""
    return service.sell_packages(
        product_id,
        request.purchase_unit_id,
        request.quantity,
        reason=request.reason,
    )
