"""Canonical expected resale benefit calculation for purchase documents.

This module is the ONE place where the expected benefit of a purchase is
computed for the API, the purchase detail screen, the A4 invoice and the
80mm receipt.  Nothing else duplicates these formulas.

Financial semantics (documented contract)
-----------------------------------------
* **Purchase cost representation**: ``PurchaseLine.unit_cost`` is the cost
  per DOCUMENT unit (per package when ``purchase_unit_id`` is set, per base
  unit otherwise).  ``unit_multiplier`` converts document units to the
  product's BASE units (``None`` means 1).  The effective base-unit cost is
  ``unit_cost / unit_multiplier``; the base quantity is
  ``quantity * unit_multiplier``.
* **Selling price representation**: the price of a product is always its
  BASE catalog selling price (``products.price``; for a variant the
  variant's own ``price`` when set, otherwise the product price).  The line
  snapshot ``selling_price`` is that base price as requested when the
  purchase was entered.  It is used when present; otherwise the current
  effective catalog price is used.  A missing (or zero catalog) price is
  NEVER invented or treated as zero: the line is **not evaluable** and is
  excluded from the aggregate (and counted in ``excluded_lines``).  An
  explicitly recorded zero ``selling_price`` snapshot IS a real zero price:
  it yields a negative benefit equal to minus the net cost.
* **Discounts**: the document has ONE discount field (``discount``).  It is
  allocated proportionally to the line values: a line's effective net cost
  is ``line_gross_cost * (subtotal - discount) / subtotal`` (net factor
  capped at 0 if legacy data carries discount > subtotal).  The discount is
  therefore counted exactly once and never double-counted.
* **Taxes / VAT**: purchase documents carry no tax or VAT amount/rate
  columns and no tax is added to the purchase total, so no tax adjustment
  is applied to the expected benefit.  (Product ``vat_rate`` is catalog
  metadata only; it never affects a purchase or sale total.)
* **Expected benefit per line**:
  ``(selling_base_price * base_qty) - net_line_cost`` using the original
  purchased quantity, or the remaining quantity for the return-adjusted
  statement.  The result can be zero or negative; it is never clamped.
* **Aggregate percentage**: the document percentage is computed from the
  aggregate amounts, never by averaging line percentages.
  The application's established user-facing profitability percentage is
  **markup on cost** (``profit / cost * 100`` — see
  ``new_app/lib/core/markup_percent.dart`` and the report service), so
  ``percent`` is:
      ``total_benefit / total_net_purchase_cost * 100``
  and ``gross_margin_percent`` (exposed separately, never relabelled as the
  primary figure) is:
      ``total_benefit / total_expected_revenue * 100``
  Either is ``None`` when its denominator is not strictly positive.
* **Returns (adjusted statement)**: the remaining expected benefit uses the
  remaining (not returned) quantity of every line and the same discount
  factor.  Returned quantities are never part of the remaining expected
  benefit.  A fully returned line (0 remaining) is excluded from the
  remaining aggregate and counted in its excluded count.
* **Ineligible lines**: excluded from BOTH the benefit total and the cost /
  revenue denominators, so a missing selling price cannot distort the
  percentage.  Counts are returned so callers can state how many lines were
  excluded.  When no line is evaluable, total/percent are ``None`` (never 0).
"""

from __future__ import annotations

import uuid
from dataclasses import dataclass, field
from decimal import Decimal, ROUND_HALF_UP

from app.domain.unit_conversions import QTY_QUANTUM, to_decimal

#: Percentage precision exposed to clients (hundredths of a percent).
PERCENT_QUANTUM = Decimal("0.01")


@dataclass(frozen=True)
class BenefitLineInput:
    """One purchase line as seen by the expected-benefit calculation."""

    line_id: uuid.UUID
    quantity: Decimal
    unit_cost: Decimal
    returned_quantity: Decimal = Decimal("0")
    multiplier: Decimal | None = None
    #: Base-unit selling price snapshot recorded with the line (None = unset).
    selling_price: Decimal | None = None
    #: Effective base-unit catalog price (None / <= 0 = not configured).
    catalog_price: Decimal | None = None
    #: False when the line target (product / variant) no longer exists.
    evaluable: bool = True


@dataclass(frozen=True)
class BenefitResult:
    total: Decimal | None = None
    cost_basis: Decimal | None = None
    revenue: Decimal | None = None
    #: Markup on cost: total / cost_basis * 100 (app-wide convention).
    percent: Decimal | None = None
    #: Gross margin on revenue: total / revenue * 100 (separate concept).
    gross_margin_percent: Decimal | None = None
    eligible_lines: int = 0
    excluded_lines: int = 0
    line_benefits: dict[uuid.UUID, Decimal | None] = field(default_factory=dict)


def _quantize_money(value: Decimal) -> Decimal:
    return value.quantize(QTY_QUANTUM)


def _quantize_percent(value: Decimal) -> Decimal:
    return value.quantize(PERCENT_QUANTUM, rounding=ROUND_HALF_UP)


def _selling_price(line: BenefitLineInput) -> Decimal | None:
    """Base-unit selling price for the line, or None when not evaluable.

    The line snapshot wins (including an explicit zero).  Otherwise the
    effective catalog price is used only when strictly positive: a zero /
    missing catalog price means "not configured" in this application and
    is never invented.
    """
    if not line.evaluable:
        return None
    if line.selling_price is not None:
        price = to_decimal(line.selling_price)
        return price if price >= 0 else None
    if line.catalog_price is None:
        return None
    catalog = to_decimal(line.catalog_price)
    if catalog <= 0:
        return None
    return catalog


def compute_expected_benefit(
    lines: list[BenefitLineInput],
    *,
    discount: Decimal | int | float | str = Decimal("0"),
    remaining: bool = False,
) -> BenefitResult:
    """Compute expected resale benefit for a purchase document.

    ``remaining=False`` evaluates the original purchased quantities;
    ``remaining=True`` evaluates only the remaining quantity after returns
    (for the adjusted purchase statement).  See the module docstring for
    the full financial contract.
    """
    discount_amount = to_decimal(discount)
    if discount_amount < 0:
        discount_amount = Decimal("0")

    # The document subtotal is always the ORIGINAL line-value sum: the
    # discount belongs to the document and its factor is the same for the
    # original and the remaining evaluation.
    subtotal = Decimal("0")
    for line in lines:
        subtotal += to_decimal(line.quantity) * to_decimal(line.unit_cost)
    if subtotal > 0:
        net_factor = (subtotal - discount_amount) / subtotal
        if net_factor < 0:
            net_factor = Decimal("0")
    else:
        net_factor = Decimal("1")

    total_benefit = Decimal("0")
    total_cost = Decimal("0")
    total_revenue = Decimal("0")
    eligible = 0
    excluded = 0
    line_benefits: dict[uuid.UUID, Decimal | None] = {}

    for line in lines:
        original_qty = to_decimal(line.quantity)
        if remaining:
            returned = to_decimal(line.returned_quantity)
            if returned < 0:
                returned = Decimal("0")
            qty = original_qty - returned
            if qty < 0:
                qty = Decimal("0")
        else:
            qty = original_qty

        multiplier = (
            to_decimal(line.multiplier)
            if line.multiplier is not None
            else Decimal("1")
        )
        selling = _selling_price(line) if multiplier > 0 else None

        if qty <= 0 or selling is None:
            # Fully returned lines (remaining basis) and lines without a
            # usable selling price are excluded from every aggregate.
            excluded += 1
            line_benefits[line.line_id] = None
            continue

        base_qty = qty * multiplier
        net_cost = qty * to_decimal(line.unit_cost) * net_factor
        revenue = selling * base_qty
        benefit = revenue - net_cost

        eligible += 1
        total_benefit += benefit
        total_cost += net_cost
        total_revenue += revenue
        line_benefits[line.line_id] = _quantize_money(benefit)

    if eligible == 0:
        return BenefitResult(
            total=None,
            cost_basis=None,
            revenue=None,
            percent=None,
            gross_margin_percent=None,
            eligible_lines=0,
            excluded_lines=excluded,
            line_benefits=line_benefits,
        )

    total_benefit = _quantize_money(total_benefit)
    total_cost = _quantize_money(total_cost)
    total_revenue = _quantize_money(total_revenue)
    percent = (
        _quantize_percent(total_benefit / total_cost * Decimal("100"))
        if total_cost > 0
        else None
    )
    gross_margin = (
        _quantize_percent(total_benefit / total_revenue * Decimal("100"))
        if total_revenue > 0
        else None
    )
    return BenefitResult(
        total=total_benefit,
        cost_basis=total_cost,
        revenue=total_revenue,
        percent=percent,
        gross_margin_percent=gross_margin,
        eligible_lines=eligible,
        excluded_lines=excluded,
        line_benefits=line_benefits,
    )
