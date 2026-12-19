"""Report / dashboard response schemas (Phase 14).

Field names mirror the formula tables of
``docs/PHASE_14_REPORTS_DASHBOARD_ANALYSIS.md`` §5 exactly: every money and
quantity field is a ``Decimal`` (FastAPI serialises ``Decimal`` as a JSON
string, the same convention every other module already relies on) and every
percentage is a 2-decimal value computed server-side.
"""

from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal
from uuid import UUID

from app.schemas.common import StrictBaseModel

# ---------------------------------------------------------------------------
# §5.1–§5.5 + §8 R15
# ---------------------------------------------------------------------------


class DeviceBreakdownRow(StrictBaseModel):
    """§8 R15 — no device → ``device_id`` is null (client localises "unknown")."""

    device_id: str | None = None
    invoice_count: int
    net_sales: Decimal
    share_pct: Decimal


class FinancialReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None

    # §5.1 sales block
    gross_sales: Decimal
    line_discounts: Decimal
    invoice_discounts: Decimal
    discounts_total: Decimal
    sales_after_discounts: Decimal
    #: SALES-PERFORMANCE returns — each refund credited to the period that
    #: owns its sale (a December sale returned in January nets to zero in
    #: December). These are the figures ``net_sales`` subtracts.
    returns_count: int
    returns_total: Decimal
    #: RETURN-PERIOD activity — the same documents counted by their own
    #: ``return_date``. Never added to (or subtracted from) the figures above.
    #: Defaulted so payloads built before this field existed stay valid.
    return_activity_count: int = 0
    return_activity_total: Decimal = Decimal("0.000")
    net_sales: Decimal
    invoice_count: int
    items_sold: Decimal

    # §5.2 cost block
    cogs: Decimal
    returns_cost: Decimal
    cogs_net: Decimal

    # §5.3 profit block
    expenses_total: Decimal
    expenses_drawer: Decimal
    expenses_external: Decimal
    gross_profit: Decimal
    net_profit: Decimal
    profit_margin_pct: Decimal

    # §5.4 payment split
    paid_cash: Decimal
    paid_card: Decimal
    paid_partial: Decimal
    collected_total: Decimal
    debt_created: Decimal
    change_total: Decimal

    # §5.5 debt block
    outstanding_debt: Decimal
    debt_collected: Decimal
    ar_outstanding: Decimal
    customers_with_debt: int

    # §8 R15 device breakdown (aggregated server-side)
    device_breakdown: list[DeviceBreakdownRow]


# ---------------------------------------------------------------------------
# §5.8 — product / category rows and their totals row
# ---------------------------------------------------------------------------


class ReportTotals(StrictBaseModel):
    """Totals row of §5.8 reports — computed from the same §5.1/§5.2 query."""

    gross_sales: Decimal
    discounts_total: Decimal
    sales_after_discounts: Decimal
    returns_count: int
    returns_total: Decimal
    return_activity_count: int = 0
    return_activity_total: Decimal = Decimal("0.000")
    net_sales: Decimal
    cogs: Decimal
    returns_cost: Decimal
    cogs_net: Decimal
    gross_profit: Decimal
    expenses_total: Decimal
    net_profit: Decimal
    invoice_count: int
    items_sold: Decimal


class ProductReportRow(StrictBaseModel):
    """§5.8 columns. ``kind`` is ``product`` | ``pack`` | ``component`` |
    ``custom`` (a price-only sale line: no catalog row exists, so
    ``item_id`` is derived from its name snapshot)."""

    item_id: UUID
    kind: str
    name: str
    sku: str | None = None
    category_id: UUID | None = None
    category: str | None = None
    qty_sold: Decimal
    gross: Decimal
    line_discounts: Decimal
    invoice_discount_share: Decimal
    net_revenue: Decimal
    return_qty: Decimal
    return_amount: Decimal
    cogs: Decimal
    return_cost: Decimal
    gross_profit: Decimal
    margin_pct: Decimal | None = None
    """Markup ON COST — ``gross_profit / (cogs - return_cost) * 100``,
    truncated to 2 decimals so it matches the Flutter table and the client
    CSV digit for digit. ``None`` when net COGS is not positive (free /
    missing cost): nothing to divide by, so no percentage is reported."""


class ProductReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None
    sort: str = "net_revenue"
    items: list[ProductReportRow]
    total: int
    page: int
    page_size: int
    pages: int
    totals: ReportTotals


class CategoryReportRow(StrictBaseModel):
    """§5.8 aggregated by category; ``category`` null → "uncategorized"."""

    category_id: UUID | None = None
    category: str | None = None
    qty_sold: Decimal
    gross: Decimal
    line_discounts: Decimal
    invoice_discount_share: Decimal
    net_revenue: Decimal
    return_qty: Decimal
    return_amount: Decimal
    cogs: Decimal
    return_cost: Decimal
    gross_profit: Decimal
    margin_pct: Decimal | None = None
    """Markup ON COST — see ``ProductReportRow.margin_pct`` (same formula,
    same truncation, ``None`` when net COGS is not positive)."""


class CategoryReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None
    items: list[CategoryReportRow]
    totals: ReportTotals


# ---------------------------------------------------------------------------
# §8 R4/R5/R6 — time buckets
# ---------------------------------------------------------------------------


class DailyReportRow(StrictBaseModel):
    date: date
    #: Sales of THIS day before any return (the exported ``Sales after
    #: discounts`` column). ``net_sales`` is this figure minus
    #: ``attributed_returns_total``, so the three columns always close.
    sales_after_discounts: Decimal = Decimal("0.000")
    #: Sales performance of THIS day: its sales minus the returns that
    #: belong to those sales, whenever the refund was actually paid.
    net_sales: Decimal
    cogs_net: Decimal
    gross_profit: Decimal
    expenses: Decimal
    net_profit: Decimal
    invoice_count: int
    items_sold: Decimal
    #: Refunds PAID on this day (return-period activity), not the amount
    #: ``net_sales`` subtracts.
    returns_total: Decimal
    #: Refunds attributed to this day's sales (``net_sales`` input).
    attributed_returns_total: Decimal = Decimal("0.000")


class DailyReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None
    items: list[DailyReportRow]
    totals: ReportTotals


class HourlyReportRow(StrictBaseModel):
    hour: datetime
    net_sales: Decimal
    sales_total: Decimal
    #: Return activity of the hour (by return date).
    returns_total: Decimal
    #: Refunds attributed to the hour's sales (``net_sales`` input).
    attributed_returns_total: Decimal = Decimal("0.000")
    invoice_count: int


class HourlyReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None
    items: list[HourlyReportRow]
    totals: ReportTotals


class PeakHourRow(StrictBaseModel):
    hour: int
    net_sales: Decimal
    invoice_count: int
    items_sold: Decimal


class PeakHoursReportResponse(StrictBaseModel):
    lookback_days: int
    date_from: date
    date_to: date
    items: list[PeakHourRow]
    totals: ReportTotals


# ---------------------------------------------------------------------------
# §8 R7 — slow-moving stock
# ---------------------------------------------------------------------------


class SlowMovingRow(StrictBaseModel):
    product_id: UUID
    name: str
    sku: str | None = None
    category: str | None = None
    quantity: Decimal
    low_stock_threshold: Decimal
    stock_value: Decimal
    last_sale_date: datetime | None = None


class SlowMovingResponse(StrictBaseModel):
    days: int
    threshold: Decimal
    items: list[SlowMovingRow]
    total: int
    page: int
    page_size: int
    pages: int


# ---------------------------------------------------------------------------
# §8 R8 / R9 — voided invoices and sales detail
# ---------------------------------------------------------------------------


class VoidedSaleRow(StrictBaseModel):
    sale_id: UUID
    invoice_number: str
    sale_date: datetime
    voided_at: datetime | None = None
    total: Decimal
    payment_method: str
    void_reason: str | None = None
    voided_by: UUID | None = None
    voided_by_name: str | None = None
    device_id: str | None = None
    line_count: int


class VoidedReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    device_id: str | None = None
    items: list[VoidedSaleRow]
    total: int
    page: int
    page_size: int
    pages: int


class SalesDetailRow(StrictBaseModel):
    sale_id: UUID
    invoice_number: str
    sale_date: datetime
    status: str
    customer_id: UUID | None = None
    customer_name: str | None = None
    user_name: str | None = None
    payment_method: str
    subtotal: Decimal
    discounts: Decimal
    total: Decimal
    paid: Decimal
    change: Decimal
    device_id: str | None = None


class SalesDetailTotals(StrictBaseModel):
    count: int
    subtotal: Decimal
    discounts: Decimal
    total: Decimal
    paid: Decimal
    change: Decimal


class SalesDetailResponse(StrictBaseModel):
    date_from: date
    date_to: date
    status: str
    items: list[SalesDetailRow]
    total: int
    page: int
    page_size: int
    pages: int
    totals: SalesDetailTotals


# ---------------------------------------------------------------------------
# §5.6 — supplier block
# ---------------------------------------------------------------------------


class SupplierReportResponse(StrictBaseModel):
    date_from: date
    date_to: date
    supplier_payable: Decimal
    purchases_total: Decimal
    supplier_paid: Decimal
    suppliers_with_balance: int


# ---------------------------------------------------------------------------
# Loyalty report (Loyalty Phase F)
# ---------------------------------------------------------------------------


class LoyaltyEventTotals(StrictBaseModel):
    """One row per ledger event type in the window (signed net deltas)."""

    event_type: str
    entries: int
    points_delta: Decimal
    cashback_delta: Decimal


class LoyaltyLedgerRow(StrictBaseModel):
    """One ledger entry with its transaction reference (invoice)."""

    entry_id: UUID
    created_at: datetime
    customer_id: UUID
    customer_name: str | None = None
    event_type: str
    points_delta: Decimal
    cashback_delta: Decimal
    balance_after_points: Decimal
    balance_after_cashback: Decimal
    invoice_number: str | None = None
    sale_id: UUID | None = None
    return_id: UUID | None = None
    note: str | None = None


class LoyaltyReportResponse(StrictBaseModel):
    """Loyalty activity for a window plus the current balance snapshot.

    Sales figures keep their financial-report semantics (gross sales are
    never reduced by rewards); redemption value, restored value and
    cashback are reported as separate, clearly-labelled figures so no
    reward is counted twice.
    """

    date_from: date
    date_to: date
    device_id: str | None = None

    # Sales context (same formulas as §5.1 — unchanged semantics).
    sales_gross: Decimal
    sales_after_discounts: Decimal
    invoice_count: int

    # Period activity (ledger, window-bounded).
    points_earned: Decimal
    cashback_earned: Decimal
    earn_entries: int
    settlement_points: Decimal
    points_redeemed: Decimal
    redemption_value: Decimal
    redeem_entries: int
    points_reversed: Decimal
    cashback_reversed: Decimal
    reversal_entries: int
    points_restored: Decimal
    restored_value: Decimal
    restore_entries: int
    shortfall_points: Decimal
    shortfall_cashback: Decimal
    adjustment_points: Decimal
    adjustment_cashback: Decimal

    # Current balances (snapshot, not a window total).
    outstanding_points: Decimal
    outstanding_cashback: Decimal
    accounts_with_balance: int

    # Breakdown + ledger history.
    events: list[LoyaltyEventTotals]
    items: list[LoyaltyLedgerRow]
    total: int
    page: int
    page_size: int
    pages: int


# ---------------------------------------------------------------------------
# §7 — dashboard
# ---------------------------------------------------------------------------


class DashboardRecentSale(StrictBaseModel):
    sale_id: UUID
    invoice_number: str
    sale_date: datetime
    total: Decimal
    payment_method: str
    customer_name: str | None = None


class DashboardTopProduct(StrictBaseModel):
    item_id: UUID
    kind: str
    name: str
    net_revenue: Decimal
    qty_sold: Decimal
    gross_profit: Decimal


class DashboardResponse(StrictBaseModel):
    """§7 snapshot.

    ``today_sales`` is NET sales (§5.1 ``net_sales`` = gross after discounts
    minus confirmed returns) because it is the card an operator reads as
    "what did we sell today". The two inputs stay visible beside it
    (``today_gross_sales`` / ``today_returns_total``) so the card can never
    look inconsistent with the profit card, and so nobody has to guess
    whether a return was already taken off.
    """

    date_from: date
    date_to: date
    today_sales: Decimal
    today_gross_sales: Decimal
    today_returns_total: Decimal
    today_returns_count: int
    today_return_activity_total: Decimal = Decimal("0.000")
    today_invoices: int
    today_net_profit: Decimal
    today_expenses: Decimal
    total_products: int
    total_customers: int
    stock_value: Decimal
    low_stock_count: int
    customers_with_debt: int
    total_debt: Decimal
    recent_sales: list[DashboardRecentSale]
    top_products: list[DashboardTopProduct]


# ---------------------------------------------------------------------------
# Sales receipts history (Reports → Sales Receipts)
# ---------------------------------------------------------------------------


class ReceiptRow(StrictBaseModel):
    """One sales receipt row for the Reports → Sales Receipts list.

    Profit fields are internal and only served behind ``report_financial``
    (the same scope that guards every report surface). They are ``None``
    for a voided receipt, because a voided sale contributes nothing to the
    financial report's revenue or COGS.

    ``margin_pct`` follows the existing report-row convention
    (``ProductReportRow.margin_pct``): it is the markup ON COST,
    ``gross_profit / (cogs - returns_cost) * 100``, truncated toward zero
    to 2 decimals (``None`` when net cost is not positive). It is NOT the
    accounting net margin on revenue (``profit_margin_pct`` on the
    financial report = profit / net sales). The UI labels it with
    ``col_margin`` ("Markup on cost").
    """

    sale_id: UUID
    invoice_number: str
    sale_date: datetime
    status: str
    customer_id: UUID | None = None
    customer_name: str | None = None
    customer_phone: str | None = None
    user_name: str | None = None
    payment_method: str
    payment_status: str
    device_id: str | None = None
    product_count: int = 0
    total_quantity: Decimal = Decimal("0.000")
    subtotal: Decimal
    discounts: Decimal
    total: Decimal
    paid: Decimal
    change: Decimal
    debt: Decimal
    has_returns: bool = False
    returns_count: int = 0
    returns_total: Decimal = Decimal("0.000")
    voided_at: datetime | None = None
    void_reason: str | None = None
    unit_summary: str | None = None
    # Internal profit / cost (admin-only, report_financial).
    cogs: Decimal | None = None
    returns_cost: Decimal | None = None
    net_revenue: Decimal | None = None
    gross_profit: Decimal | None = None
    margin_pct: Decimal | None = None
    profit_available: bool = True
    profit_partial: bool = False


class ReceiptListResponse(StrictBaseModel):
    date_from: date
    date_to: date
    query: str | None = None
    status: str = "all"
    items: list[ReceiptRow]
    total: int
    page: int
    page_size: int
    pages: int


class ReceiptLineResponse(StrictBaseModel):
    """Historical sale line plus internal cost/profit and return impact.

    ``line_margin_pct`` is markup on net line cost (same helper and meaning
    as ``ReceiptRow.margin_pct``), never profit / revenue.
    """

    id: UUID
    product_id: UUID | None = None
    pack_id: UUID | None = None
    variant_id: UUID | None = None
    kind: str
    product_name: str
    product_sku: str | None = None
    product_barcode: str | None = None
    product_unit: str
    variant_name: str | None = None
    selling_unit_name: str | None = None
    selling_unit_multiplier: Decimal | None = None
    quantity: Decimal
    base_quantity: Decimal
    unit_price: Decimal
    unit_cost: Decimal
    line_discount: Decimal
    line_total: Decimal
    invoice_discount_share: Decimal = Decimal("0.000")
    returned_quantity: Decimal = Decimal("0.000")
    returned_amount: Decimal = Decimal("0.000")
    returned_cost: Decimal = Decimal("0.000")
    net_line_total: Decimal = Decimal("0.000")
    line_cost: Decimal = Decimal("0.000")
    line_gross_profit: Decimal | None = None
    line_margin_pct: Decimal | None = None


class ReceiptReturnResponse(StrictBaseModel):
    return_id: UUID
    return_number: str
    return_date: datetime
    total: Decimal
    discount: Decimal = Decimal("0.000")
    reason: str | None = None


class ReceiptTotalsResponse(StrictBaseModel):
    """Receipt money totals and internal profit.

    ``margin_pct`` is markup on net cost (``gross_profit / cogs_net``),
    matching the existing report-row convention, not gross margin on
    revenue. Voided receipts set the profit fields to ``None``.
    """

    subtotal: Decimal
    discount: Decimal
    discounts_total: Decimal
    total: Decimal
    paid: Decimal
    change: Decimal
    debt: Decimal
    amount_due: Decimal | None = None
    payment_status: str
    returns_count: int = 0
    returns_total: Decimal = Decimal("0.000")
    returns_cost: Decimal | None = None
    cogs: Decimal | None = None
    cogs_net: Decimal | None = None
    net_revenue: Decimal | None = None
    gross_profit: Decimal | None = None
    margin_pct: Decimal | None = None
    profit_available: bool = True
    profit_partial: bool = False


class ReceiptPaymentResponse(StrictBaseModel):
    id: UUID
    method: str
    amount: Decimal


class ReceiptDetailResponse(StrictBaseModel):
    sale_id: UUID
    invoice_number: str
    sale_date: datetime
    status: str
    payment_method: str
    payment_status: str
    note: str | None = None
    customer_id: UUID | None = None
    customer_name: str | None = None
    customer_phone: str | None = None
    cashier_name: str | None = None
    device_id: str | None = None
    voided_at: datetime | None = None
    voided_by_name: str | None = None
    void_reason: str | None = None
    lines: list[ReceiptLineResponse]
    payments: list[ReceiptPaymentResponse]
    returns: list[ReceiptReturnResponse]
    totals: ReceiptTotalsResponse
