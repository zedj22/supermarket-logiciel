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
- paid            = amount settled at receipt (cash/credit/partial/overpaid)
- remaining       = max(total − paid, 0)     (never negative)
- overpayment     = max(paid − total, 0)     (informational only — never
                                              posted to the supplier ledger)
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

    ``affects_inventory`` is the authoritative per-line stock switch.
    TRUE (default, and the behaviour of every line created before the
    column existed) makes receipt add the line's base quantity to stock
    with its movement and PMP update. FALSE keeps the line in the invoice
    — quantity, unit cost and line total still count in the totals, the
    history and the payable — but receipt writes no stock movement and
    changes no quantity, PMP, valuation or nominal cost.
    """

    product_id: uuid.UUID
    variant_id: uuid.UUID | None = None
    purchase_unit_id: uuid.UUID | None = None
    quantity: Decimal = Field(..., gt=0, le=QTY_MAX)
    unit_cost: Decimal = Field(..., ge=0, le=MONEY_MAX)
    selling_price: Decimal | None = Field(default=None, ge=0, le=MONEY_MAX)
    affects_inventory: bool = True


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

    ``paid`` may EXCEED ``total``. The invoice is settled with
    ``min(paid, total)`` only: receipt books ``max(total - paid, 0)`` as
    the payable (when enabled), and the excess is kept on the document for
    display/audit WITHOUT posting any supplier advance, credit, payment or
    other supplier ledger movement. ``remaining`` and ``overpayment`` are
    derived, never stored.

    ``registers_payable`` (default TRUE) is the explicit accounting choice
    for the unpaid remainder: TRUE books it as a supplier payable at
    receipt (the historical behaviour), FALSE registers no payable at all
    while keeping the document's total/paid/remaining unchanged.
    """

    supplier_id: uuid.UUID | None = None
    lines: list[PurchaseLineRequest] = Field(..., min_length=1)
    discount: Decimal = Field(default=Decimal("0"), ge=0, le=MONEY_MAX)
    paid: Decimal = Field(default=Decimal("0"), ge=0, le=MONEY_MAX)
    registers_payable: bool = True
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
    # Absent = leave the accounting choice untouched; TRUE/FALSE replaces it.
    # A draft may carry either value (nothing is posted before receipt).
    registers_payable: bool | None = None
    note: str | None = Field(default=None, max_length=2000)
    device_id: str | None = Field(default=None, max_length=100)
    # Optional optimistic concurrency guard (the purchase row carries the
    # DocumentModel `version` column). When supplied and it no longer
    # matches the stored draft version, the update is rejected with 409
    # PURCHASE_VERSION_CONFLICT instead of silently overwriting a newer
    # edit from another window/user.
    expected_version: int | None = Field(default=None, ge=1)


class PurchaseReturnLineRequest(StrictBaseModel):
    """One line of a partial purchase return.

    ``quantity`` is in the ORIGINAL purchase line's document unit (packages
    for a package line), never in base units chosen by the client.
    """

    purchase_line_id: uuid.UUID
    quantity: Decimal = Field(..., gt=0, le=QTY_MAX)


class PurchaseReturnCreateRequest(StrictBaseModel):
    """POST /api/v1/purchases/{id}/returns."""

    client_request_id: str = Field(..., min_length=1, max_length=100)
    lines: list[PurchaseReturnLineRequest] = Field(..., min_length=1)
    reason: str | None = Field(default=None, max_length=50)
    note: str | None = Field(default=None, max_length=2000)
    device_id: str | None = Field(default=None, max_length=100)


class PurchaseReturnLineResponse(StrictBaseModel):
    id: uuid.UUID
    purchase_line_id: uuid.UUID
    product_id: uuid.UUID
    variant_id: uuid.UUID | None = None
    product_name: str
    product_sku: str | None = None
    product_barcode: str | None = None
    product_unit: str
    purchase_unit_name: str | None = None
    unit_multiplier: Decimal | None = None
    quantity: Decimal
    quantity_base: Decimal
    unit_cost: Decimal
    line_total: Decimal
    affects_inventory: bool = True


class PurchaseReturnResponse(StrictBaseModel):
    id: uuid.UUID
    return_number: str
    purchase_id: uuid.UUID
    invoice_number: str
    supplier_id: uuid.UUID | None = None
    supplier_name: str | None = None
    user_id: uuid.UUID | None = None
    reason: str | None = None
    subtotal: Decimal
    total: Decimal
    #: Return value applied to the supplier payable.
    payable_reduction: Decimal = Decimal("0")
    #: Return value not applied because no payable remained. The current
    #: model has no supplier credit/refund account, so this stays explicit.
    unapplied_amount: Decimal = Decimal("0")
    note: str | None = None
    device_id: str | None = None
    client_request_id: str | None = None
    return_date: datetime
    lines: list[PurchaseReturnLineResponse] = Field(default_factory=list)
    idempotent_replay: bool = False


class PurchaseReturnListResponse(StrictBaseModel):
    items: list[PurchaseReturnResponse]
    total: int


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
    # FALSE = financial-only line (recorded on the invoice, never stocked).
    affects_inventory: bool = True
    # Partial-return tracking (detail endpoint; 0 on list payloads).
    #: Sum of CONFIRMED return-document quantities for this line.
    returned_quantity: Decimal = Decimal("0")
    #: ``quantity - returned_quantity`` — the remaining quantity.
    remaining_returnable_quantity: Decimal = Decimal("0")
    #: ``returned_quantity × unit_cost`` — the value deducted by returns.
    returned_line_amount: Decimal = Decimal("0")
    #: ``line_total - returned_line_amount`` — never negative.
    net_line_total: Decimal = Decimal("0")
    #: Derived purchase subtotal for this line (stored line_total).
    original_line_total: Decimal = Decimal("0")
    # ── Expected resale benefit (canonical domain calculation) ──────────
    #: Base-unit selling price used for the line (snapshot or catalog).
    expected_selling_price: Decimal | None = None
    #: Expected benefit for the ORIGINAL purchased quantity (after the
    #: proportional share of the document discount). None = ineligible
    #: line (no usable selling price).
    expected_benefit: Decimal | None = None
    #: Expected benefit for the REMAINING quantity after confirmed returns.
    remaining_expected_benefit: Decimal | None = None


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
    # Derived (never stored): the unpaid balance and the excess paid over
    # the total. Exactly one of them is non-zero at a time.
    remaining: Decimal = Decimal("0")
    overpayment: Decimal = Decimal("0")
    # TRUE = the unpaid remainder was (or will be) booked as a supplier
    # payable; FALSE = explicitly no payable for this document.
    registers_payable: bool = True
    note: str | None = None
    device_id: str | None = None
    client_request_id: str | None = None
    purchase_date: datetime
    received_at: datetime | None = None
    cancelled_at: datetime | None = None
    created_at: datetime | None = None
    updated_at: datetime | None = None
    lines: list[PurchaseLineResponse] = Field(default_factory=list)
    # Partial returns: totals and the return history (detail endpoint).
    #: Sum of all CONFIRMED return documents (never just the latest one).
    returned_total: Decimal = Decimal("0")
    #: ``total - returned_total`` — the net purchase value after returns.
    net_total: Decimal = Decimal("0")
    #: Quantity totals in DOCUMENT units (what the lines store).
    original_quantity_total: Decimal = Decimal("0")
    returned_quantity_total: Decimal = Decimal("0")
    remaining_quantity_total: Decimal = Decimal("0")
    #: Sum of the returns' ``payable_reduction`` — money taken off the
    #: supplier payable by the confirmed returns.
    applied_payable_reduction: Decimal = Decimal("0")
    #: Sum of the returns' ``unapplied_amount`` — return value with no
    #: payable left to reduce. No supplier credit/refund exists, so this
    #: is listed as its own figure and never treated as paid money.
    unapplied_return_amount: Decimal = Decimal("0")
    #: ``max(total - paid - applied_payable_reduction, 0)`` — what is
    #: still owed to the supplier AFTER the returns were applied. It is
    #: separate from ``remaining`` (the untouched original document).
    net_remaining: Decimal = Decimal("0")
    returns: list[PurchaseReturnResponse] = Field(default_factory=list)
    idempotent_replay: bool = False
    #: DocumentModel optimistic-concurrency version (incremented on every
    #: draft update / receipt). Clients send it back as `expected_version`.
    version: int = 1
    # ── Expected resale benefit (canonical domain calculation) ──────────
    #: Expected benefit on the original purchased quantities. None when no
    #: line is evaluable (missing selling prices) — never 0 as a stand-in.
    expected_benefit_total: Decimal | None = None
    #: Net purchase cost basis of the eligible lines (discount allocated).
    expected_benefit_cost: Decimal | None = None
    #: Markup on cost (app-wide convention): total / cost * 100.
    expected_benefit_percent: Decimal | None = None
    #: Gross margin on expected revenue: total / revenue * 100.
    expected_benefit_gross_margin_percent: Decimal | None = None
    expected_benefit_eligible_lines: int = 0
    expected_benefit_excluded_lines: int = 0
    #: Expected benefit on the REMAINING quantity after purchase returns
    #: (adjusted statement). Returned products are never part of it.
    remaining_expected_benefit_total: Decimal | None = None
    remaining_expected_benefit_cost: Decimal | None = None
    remaining_expected_benefit_percent: Decimal | None = None
    remaining_expected_benefit_gross_margin_percent: Decimal | None = None
    remaining_expected_benefit_eligible_lines: int = 0
    remaining_expected_benefit_excluded_lines: int = 0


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
    # FALSE = the line was recorded financially only (no stock movement at
    # receipt). Rows that predate the column report TRUE: that is exactly
    # what they did.
    affects_inventory: bool = True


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
