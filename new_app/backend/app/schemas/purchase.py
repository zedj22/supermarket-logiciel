"""Purchase schemas (Phase 11).

Money and quantity fields are Decimal — never float (Phase 0 money rule).
JSON serialization emits decimal strings; Flutter parses money as strings
(moneyToMilli). Document semantics (GATE 4/5):

- line.quantity   = document units (packages when purchase_unit_id set,
                    otherwise base units)
- line.unit_cost  = cost per document unit (per package for package lines)
- line_total      = quantity × unit_cost
- subtotal        = Σ line_total
- total           = subtotal − discount   (document discount only, no tax)
- paid            = amount settled at receipt (cash/credit/partial)
"""

from __future__ import annotations

import uuid
from datetime import datetime
from decimal import Decimal

from pydantic import Field, field_validator

from app.schemas.common import StrictBaseModel

MONEY_MAX = Decimal("999999999999.999")
QTY_MAX = Decimal("999999999999.999")


class PurchaseLineRequest(StrictBaseModel):
    """One purchase line as submitted by clients.

    ``selling_price`` is OPTIONAL and never part of the purchase
    valuation: when present it asks the server to make that value the
    product's BASE catalog selling price once the document is received.
    NULL means "leave the catalog price untouched".
    """

    product_id: uuid.UUID
    variant_id: uuid.UUID | None = None
    purchase_unit_id: uuid.UUID | None = None
    quantity: Decimal = Field(..., gt=0, le=QTY_MAX)
    unit_cost: Decimal = Field(..., ge=0, le=MONEY_MAX)
    selling_price: Decimal | None = Field(default=None, ge=0, le=MONEY_MAX)


class PurchaseCreateRequest(StrictBaseModel):
    """POST /api/v1/purchases.

    ``receive=True`` (default) creates AND receives the document in ONE
    atomic transaction (Phase 0 blueprint parity). ``receive=False``
    saves an editable draft with no stock/PMP/payable effects.

    ``client_request_id`` mirrors the Phase 8/9 idempotency contract:
    a repeat with the same key returns the original purchase instead of
    receiving stock twice.

    ``supplier_id`` is OPTIONAL: omitting it (or sending null) records a
    purchase with no supplier — no placeholder row, no ledger payable.
    A supplied id must still reference an existing supplier.
    """

    supplier_id: uuid.UUID | None = None
    lines: list[PurchaseLineRequest] = Field(..., min_length=1)
    discount: Decimal = Field(default=Decimal("0"), ge=0, le=MONEY_MAX)
    paid: Decimal = Field(default=Decimal("0"), ge=0, le=MONEY_MAX)
    note: str | None = Field(default=None, max_length=2000)
    device_id: str | None = Field(default=None, max_length=100)
    client_request_id: str | None = Field(default=None, max_length=100)
    receive: bool = True

    @field_validator("client_request_id")
    @classmethod
    def _blank_request_id_becomes_none(cls, v: str | None) -> str | None:
        if v is None:
            return None
        stripped = v.strip()
        return stripped or None


class PurchaseUpdateRequest(StrictBaseModel):
    """PUT /api/v1/purchases/{id} — draft-only partial update.

    Only fields present in the body change. ``lines`` (when present)
    replace the whole line set and snapshots are recomputed. Received and
    cancelled documents are immutable (409 INVALID_PURCHASE_STATE).

    ``supplier_id``: omit the field to leave the supplier untouched;
    send a UUID to set it; send ``null`` to CLEAR it (back to "no
    supplier"). This is why the update schema cannot use a plain
    default-only None — ``exclude_unset`` on the service side tells
    "absent" from "explicitly null".
    """

    supplier_id: uuid.UUID | None = None
    lines: list[PurchaseLineRequest] | None = Field(default=None, min_length=1)
    discount: Decimal | None = Field(default=None, ge=0, le=MONEY_MAX)
    paid: Decimal | None = Field(default=None, ge=0, le=MONEY_MAX)
    note: str | None = Field(default=None, max_length=2000)
    device_id: str | None = Field(default=None, max_length=100)


class PurchaseLineResponse(StrictBaseModel):
    """Stored purchase line with historical snapshots (GATE 15)."""

    id: uuid.UUID
    product_id: uuid.UUID
    variant_id: uuid.UUID | None = None
    product_name: str
    product_sku: str | None = None
    product_barcode: str | None = None
    product_unit: str
    purchase_unit_id: uuid.UUID | None = None
    purchase_unit_name: str | None = None
    unit_multiplier: Decimal | None = None
    quantity: Decimal
    unit_cost: Decimal
    base_qty_equivalent: Decimal | None = None
    line_total: Decimal
    # Base catalog selling price requested with this line (NULL = none).
    selling_price: Decimal | None = None


class PurchaseResponse(StrictBaseModel):
    """Purchase header + lines as returned by the API."""

    id: uuid.UUID
    invoice_number: str
    status: str

    # ``None`` when the purchase was recorded without a supplier.
    supplier_id: uuid.UUID | None = None
    supplier_name: str | None = None
    user_id: uuid.UUID | None = None
    subtotal: Decimal
    discount: Decimal
    total: Decimal
    paid: Decimal
    note: str | None = None
    device_id: str | None = None
    client_request_id: str | None = None
    purchase_date: datetime
    received_at: datetime | None = None
    cancelled_at: datetime | None = None
    created_at: datetime | None = None
    updated_at: datetime | None = None
    lines: list[PurchaseLineResponse] = Field(default_factory=list)
    idempotent_replay: bool = False


class PurchaseListResponse(StrictBaseModel):
    items: list[PurchaseResponse]
    total: int
    page: int = 1
    page_size: int = 20
    pages: int = 1


class PurchaseHistoryItem(StrictBaseModel):
    """One RECEIVED purchase line of a product, with historical identity.

    Supplier name / invoice number are the values snapshotted on the
    document, so an archived or renamed supplier still shows what was
    purchased from at the time.
    """

    line_id: uuid.UUID
    purchase_id: uuid.UUID
    invoice_number: str
    status: str
    purchase_date: datetime
    received_at: datetime | None = None
    supplier_id: uuid.UUID | None = None
    supplier_name: str | None = None
    supplier_archived: bool = False
    variant_id: uuid.UUID | None = None
    product_unit: str
    purchase_unit_name: str | None = None
    unit_multiplier: Decimal | None = None
    quantity: Decimal
    unit_cost: Decimal
    line_total: Decimal
    base_qty_equivalent: Decimal | None = None
    # Unit cost expressed in the product's BASE unit (document cost ÷
    # multiplier). It is the only value comparable with a differently
    # packaged purchase — a Box ×24 at 2 400 has a base cost of 100.
    base_unit_cost: Decimal | None = None
    # Base catalog selling price recorded with this line (NULL when the
    # purchase was entered without touching the catalog price, or when the
    # row predates the column — never invented).
    selling_price: Decimal | None = None


class PurchaseHistoryResponse(StrictBaseModel):
    """Product-scoped purchase history + the price decision inputs.

    ``latest`` is the newest RECEIVED purchase line for the product (the
    cost suggestion); ``current_selling_price`` is the product's current
    base catalog price straight from ``products.price``.
    """

    product_id: uuid.UUID
    product_unit: str
    current_selling_price: Decimal | None = None
    latest: PurchaseHistoryItem | None = None
    items: list[PurchaseHistoryItem]
    total: int
    page: int = 1
    page_size: int = 20
    pages: int = 1
