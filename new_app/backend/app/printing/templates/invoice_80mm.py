"""80mm thermal receipt template (Phase 15 §7, Phase 17 item normalization).

Geometry: 80mm page width, margins 4/4/5/5mm, content width 72mm, body 9pt,
meta 7.5pt, title 14pt bold.  Mirrors for `locale=ar` (visual RTL).  Zero
business logic — everything is pre-derived on `DocumentData`.

Normalized receipt item (identical for every sale line, every locale):

    Product name ................................ 72mm, spans all columns
    qty × unit   |   unit price   |   line total   34% / 33% / 33%
    Base: 24 unit  (selling-unit lines only)     spans all columns
    Discount: 5.00 DA                            spans all columns

Only the value row is a real 3-cell row; the name row and the optional
meta/discount rows span it with ``SPAN (0,r)-(-1,r)``.  The item row itself
must never be spanned — reportlab keeps just the top-left cell and drops
the other three, which used to collapse the row to either the product name
(LTR) or the line total (RTL) depending on the locale.

Customer receipts (§15.7) carry NO SKU / barcode / cashier / device row —
`build_sale_document` strips them from `DocumentData` before this template
ever runs, so they cannot leak back in here.

PURCHASE invoices on 80mm paper (``data.purchase_invoice``) get the shared
purchase item block from ``purchase_rows``, because the normalized row above
is wrong for a supplier document printed at the counter: it printed the SKU /
barcode and a "base" row (``أساسي``) under every product, it pasted the
financial-only marker onto the product name, and the name was drawn at
9pt regular next to 8.5pt money.  A purchase line now prints exactly four
facts — BOLD product name, then ``qty × unit`` | unit price | line total on
ONE value row — with a hairline under each product and no label anywhere
else.  The adjusted purchase statement reuses that same renderer, so both
purchase documents look alike.  Every other 80mm document (returns, and the
A4 templates) keeps the normalized row unchanged.

Meta block, in order: invoice number → date → time (when the builder split
the timestamp) → source invoice → supplier → device → cashier → status.
"""

from __future__ import annotations

from reportlab.lib.units import mm
from reportlab.pdfbase.pdfmetrics import stringWidth
from reportlab.platypus import Flowable, Paragraph, Spacer, Table, TableStyle

from app.printing.document_data import DocumentData, TotalsBlock
from app.printing.fonts import FONT_REGULAR
from app.printing.labels import label
from app.printing.styles import paragraph_style
from app.printing.templates.purchase_rows import (
    CONTENT_WIDTH as PURCHASE_CONTENT_WIDTH,
    line_stats,
    measured_height,
    purchase_items_table,
)
from app.printing.text import shape_text

CONTENT_WIDTH = 72 * mm
#: Value-row ratios: ``qty × unit`` | ``unit price`` | ``line total``.
#: Sized so the widest realistic amount (``999999.99 DA``) and the widest
#: realistic quantity (``999.999 × piece``) each stay on one line — the
#: legacy 6pt padding left only 28.8pt usable and split every amount.
COL_WIDTHS = [0.34 * CONTENT_WIDTH, 0.33 * CONTENT_WIDTH, 0.33 * CONTENT_WIDTH]
#: Cell padding.  ReportLab's 6pt default leaves the money column 28.8pt
#: usable, which is narrower than "1600.00 DA" — every amount wrapped.
CELL_PAD = 2.0
HAIRLINE = 0.6
#: Money-cell font steps.  The space-grouped thousands separator widened
#: amounts like ``1 000 000.00 DA`` (65.4pt) past the 33% money column
#: (63.4pt usable) — they fit *ungrouped* (61.4pt), so grouping alone made
#: them wrap.  A wrapped amount is unreadable on 80mm paper, so money cells
#: shrink (never below 7pt, the meta-row size already used on receipts)
#: until they fit; every other cell keeps the fixed 8.5pt body size.
_MONEY_SIZE = 8.5
_MONEY_SIZE_MIN = 7.0
#: The purchase geometry (widths, type scale, spacing) lives in
#: ``purchase_rows`` so the adjusted statement prints the identical row.


def _p(text: str, size: float, rtl: bool, *, bold: bool = False, align: str | None = None) -> Paragraph:
    """One shaped Paragraph.  `align=None` means "let the script decide":
    right for Arabic, left for LTR (§15.7 A8).  Hard-coding ``"left"`` here
    used to leave every un-aligned Arabic block — the meta lines, the
    customer row, the totals labels — flush to the wrong margin."""
    style = paragraph_style(
        f"r80-{size}-{bold}-{align}-{rtl}",
        size=size,
        leading=size * 1.2,
        rtl=rtl,
        bold=bold,
        align=align,
    )
    return Paragraph(shape_text(text), style)


def _money_cell(text: str, rtl: bool, usable: float, *, bold: bool = False) -> Paragraph:
    """A money cell that shrinks instead of wrapping.

    ``usable`` is the column width minus its horizontal padding.  Starting
    from the 8.5pt body size, the font steps down (0.5pt at a time, never
    below 7pt) until the shaped text fits on one line.  Amounts up to
    ``999 999.99 DA`` keep the full body size; grouped seven/eight-digit
    totals (``1 000 000.00 DA``, ``12 345 678.90 DA``) render slightly
    smaller but never split across lines.
    """
    size = _MONEY_SIZE
    shaped = shape_text(text)
    while (
        size > _MONEY_SIZE_MIN
        and stringWidth(shaped, FONT_REGULAR, size) > usable
    ):
        size -= 0.5
    return _p(text, size, rtl, bold=bold, align="left")


def _label_value_rows(data: DocumentData, rows: list[tuple[str, str | None]]) -> list[list[str]]:
    """Filter out None rows; keep (label, value) pairs as drawn."""
    return [(lab, val) for lab, val in rows if val is not None]


def _totals_table(
    data: DocumentData,
    *,
    width: float = CONTENT_WIDTH,
    pad: float = 1.2,
) -> Flowable | None:
    t: TotalsBlock | None = data.totals
    if t is None:
        return None
    rtl = data.rtl
    locale = data.meta.locale  # meta is always set by builders
    pairs = _label_value_rows(
        data,
        [
            (label("subtotal", locale), t.subtotal),
            (label("col_line_discounts", locale), t.line_discounts_sum),
            (label("col_invoice_discount", locale), t.invoice_discount),
            (label("loyalty_redeemed", locale), t.loyalty_redeemed),
            (label("amount_due", locale), t.amount_due),
            (label("total", locale), t.total),
            (label("amount_paid", locale), t.paid),
            (label("remaining", locale), t.remaining),
            (label("overpayment", locale), t.overpayment),
            (label("payment_status", locale), t.payment_status),
            (label("change", locale), t.change),
            (label("debt", locale), t.debt),
            (label("payment_method", locale), t.payment_method),
            (label("loyalty_points_earned", locale), t.loyalty_points_earned),
            (label("loyalty_cashback_earned", locale), t.loyalty_cashback_earned),
        ],
    )
    if data.purchase_invoice:
        #: Goods summary first: how many product lines this receipt carries
        #: and, when every line shares one unit, the total quantity.  The
        #: quantity row is omitted for a mixed-unit purchase rather than
        #: printing a meaningless sum.
        count, qty_text = line_stats(data)
        goods: list[tuple[str, str | None]] = [
            (label("purchase_line_count", locale), str(count)),
        ]
        if qty_text:
            goods.append((label("purchase_total_qty", locale), qty_text))
        pairs = goods + pairs
    # Expected resale benefit rows (purchase invoice / statement only, and
    # only when the print option is enabled). Appended AFTER the total row
    # so the ruled total box stays on the document total.
    benefit = data.benefit
    if benefit is not None and benefit.total is not None:
        if benefit.percent:
            pairs.append((label("expected_benefit_percent", locale), benefit.percent))
        pairs.append((label("expected_benefit_total", locale), benefit.total))
    total_index = next(i for i, (lab, _) in enumerate(pairs) if lab == label("total", locale))

    body: list[list[Paragraph]] = []
    for lab, val in pairs:
        bold = lab == label("total", locale)
        label_cell = _p(lab, 8.5, rtl, bold=bold)
        value_cell = _money_cell(val or "", rtl, width * 0.38 - 12.0, bold=bold)
        body.append([value_cell, label_cell] if rtl else [label_cell, value_cell])

    extra_styles: list[tuple] = []
    if len(data.payments) > 1:
        for payment in data.payments:
            cells = [
                _money_cell(payment.amount, rtl, width * 0.38 - 12.0),
                _p(payment.method_label, 8.5, rtl),
            ]
            body.append(cells if rtl else [cells[1], cells[0]])

    table = Table(body, colWidths=[width * 0.62, width * 0.38])
    style = [
        ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
        ("TOPPADDING", (0, 0), (-1, -1), pad),
        ("BOTTOMPADDING", (0, 0), (-1, -1), pad),
        ("BOX", (0, total_index), (-1, total_index), 1.0, "black"),
    ]
    table.setStyle(TableStyle(style + extra_styles))
    return table


def _items_table(data: DocumentData) -> Flowable | None:
    """One uniform row group per sale line — see the module docstring.

    Layout is fixed: name row (spanned) → value row (3 cells) → optional
    meta row (spanned) → optional discount row (spanned).  A line without a
    base quantity or a discount simply has fewer rows; its value row lands
    in exactly the same columns as every other line.  SKU/barcode are gone
    from customer receipts upstream (§15.7 A1/A2) — only an internal
    document can still put them in the meta row.
    """
    if not data.lines:
        return None
    rtl = data.rtl
    locale = data.meta.locale  # meta is always set by builders
    text_align = "right" if rtl else "left"
    #: Both money columns share the 33% ratio (COL_WIDTHS[1] == COL_WIDTHS[2]),
    #: so one usable width covers unit price and line total in either locale.
    money_usable = COL_WIDTHS[1] - 2 * CELL_PAD

    body: list[list[Paragraph]] = []
    span_rows: list[int] = []
    separator_rows: list[int] = []
    for line in data.lines:
        name = line.name
        if line.kind == "pack_component":
            name = f"└ {name}"
        # Purchase lines only: mark the financial-only ones on the paper too
        # (the name row spans the full 72mm, so the marker never shifts a
        # money column).
        if not line.affects_inventory:
            name = f"{name} [{label('financial_only', locale)}]"
        body.append([_p(name, 9, rtl, align=text_align)])
        span_rows.append(len(body) - 1)

        value_row = [
            _p(f"{line.qty} × {line.unit_label}", 8.5, rtl, align="center"),
            _money_cell(line.unit_price if line.show_money else "", rtl, money_usable),
            _money_cell(line.line_total if line.show_money else "", rtl, money_usable),
        ]
        body.append(value_row if not rtl else list(reversed(value_row)))
        last_row = len(body) - 1

        meta_bits = []
        if line.sku:
            meta_bits.append(f"{label('col_sku', locale)}: {line.sku}")
        elif line.barcode:
            meta_bits.append(f"{label('barcode', locale)}: {line.barcode}")
        if line.base_qty:
            meta_bits.append(
                f"{label('base', locale)}: {line.base_qty} {line.unit_label}"
            )
        if meta_bits:
            body.append([_p("   ".join(meta_bits), 7.5, rtl, align=text_align)])
            span_rows.append(len(body) - 1)
            last_row = len(body) - 1

        if line.line_discount:
            body.append(
                [_p(f"{label('discount', locale)}: {line.line_discount}", 7.5, rtl,
                    align=text_align)]
            )
            span_rows.append(len(body) - 1)
            last_row = len(body) - 1

        separator_rows.append(last_row)

    widths = COL_WIDTHS if not rtl else list(reversed(COL_WIDTHS))
    table = Table(body, colWidths=widths, repeatRows=0)

    style = [
        ("VALIGN", (0, 0), (-1, -1), "TOP"),
        ("TOPPADDING", (0, 0), (-1, -1), 1.5),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 1.5),
        ("LEFTPADDING", (0, 0), (-1, -1), CELL_PAD),
        ("RIGHTPADDING", (0, 0), (-1, -1), CELL_PAD),
    ]
    style += [("SPAN", (0, idx), (-1, idx)) for idx in span_rows]
    style += [
        ("LINEBELOW", (0, idx), (-1, idx), HAIRLINE, "grey") for idx in separator_rows
    ]
    table.setStyle(TableStyle(style))
    return table


def _purchase_items_table(data: DocumentData) -> Flowable | None:
    """Purchase items, printed by the shared ``purchase_rows`` renderer.

    Kept as the module's own entry point: the invoice prints the block on
    its own, the adjusted statement passes ``extra_rows`` for its per-line
    return facts.  Geometry and typography are identical for both.
    """
    return purchase_items_table(data)


def _void_banner(data: DocumentData) -> Flowable | None:
    h = data.header
    if not h.is_void:
        return None
    rtl = data.rtl
    locale = data.meta.locale  # meta is always set by builders
    parts = [label("status_void", locale)]
    if h.void_reason:
        parts.append(f"{label('col_void_reason', locale)}: {h.void_reason}")
    if h.voided_at:
        parts.append(h.voided_at)
    cell = _p(" | ".join(parts), 9, rtl, bold=True, align="center")
    table = Table([[cell]], colWidths=[CONTENT_WIDTH])
    table.setStyle(
        TableStyle(
            [
                ("BOX", (0, 0), (-1, -1), 1.2, "black"),
                ("TOPPADDING", (0, 0), (-1, -1), 3),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 3),
            ]
        )
    )
    return table


def build_flowables(data: DocumentData) -> list[Flowable]:
    """Receipt story: identity → meta → customer → items → totals → footer."""
    rtl = data.rtl
    locale = data.meta.locale  # meta is always set by builders
    story: list[Flowable] = []

    story.append(_p(data.store.name, 14, rtl, bold=True, align="center"))
    if data.store.phone:
        story.append(_p(data.store.phone, 8, rtl, align="center"))
    if data.store.address:
        story.append(_p(data.store.address, 8, rtl, align="center"))
    story.append(_p(data.header.document_title, 10, rtl, align="center"))
    story.append(Spacer(1, 2 * mm))

    meta_lines = [
        f"{label('invoice_number', locale)}: {data.header.document_number}",
        # A6 — Date then Time, both from the single authoritative timestamp.
        f"{label('date', locale)}: {data.header.occurred_date or data.header.occurred_at}",
    ]
    if data.header.occurred_time:
        meta_lines.append(f"{label('time', locale)}: {data.header.occurred_time}")
    if data.header.source_invoice:
        meta_lines.append(
            f"{label('col_invoice', locale)}: {data.header.source_invoice}"
        )
    if data.header.supplier_name:
        meta_lines.append(f"{label('supplier', locale)}: {data.header.supplier_name}")
    if data.header.supplier_phone:
        meta_lines.append(f"{label('phone', locale)}: {data.header.supplier_phone}")
    if data.header.device_id:
        meta_lines.append(f"{label('col_device', locale)}: {data.header.device_id}")
    if data.cashier_name:
        meta_lines.append(f"{label('cashier', locale)}: {data.cashier_name}")
    if data.header.status_label and not data.header.is_void:
        meta_lines.append(f"{label('status', locale)}: {data.header.status_label}")
    for text in meta_lines:
        story.append(_p(text, 7.5, rtl))

    banner = _void_banner(data)
    if banner is not None:
        story.append(Spacer(1, 1.5 * mm))
        story.append(banner)

    if data.customer is not None and data.customer.name:
        story.append(Spacer(1, 1.5 * mm))
        story.append(
            _p(
                f"{label(data.customer.label_key, locale)}: {data.customer.name}",
                7.5,
                rtl,
            )
        )

    story.append(Spacer(1, 2 * mm))
    if data.purchase_invoice:
        items = _purchase_items_table(data)
    else:
        items = _items_table(data)
    if items is not None:
        story.append(items)

    story.append(Spacer(1, 2 * mm))
    if data.purchase_invoice:
        # A little more air around each row: the Arabic subtotal label sits
        # directly above the ruled total, and its descender needs the room.
        totals = _totals_table(data, width=PURCHASE_CONTENT_WIDTH, pad=2.4)
    else:
        totals = _totals_table(data)
    if totals is not None:
        story.append(totals)

    if data.benefit is not None:
        story.append(Spacer(1, 1.0 * mm))
        story.append(_p(data.benefit.title, 7.5, rtl, bold=True))
        story.append(_p(data.benefit.note, 7.0, rtl))

    if data.meta.note:
        story.append(Spacer(1, 1.5 * mm))
        story.append(_p(f"{label('note', locale)}: {data.meta.note}", 7.5, rtl))

    story.append(Spacer(1, 2 * mm))
    story.append(_p(data.store.name, 8, rtl, align="center"))
    if data.store.footer:
        story.append(Spacer(1, 1.5 * mm))
        story.append(_p(data.store.footer, 7.5, rtl, align="center"))
    return story


def _measured_height(data: DocumentData) -> float:
    """One continuous roll segment, measured from the real purchase story.

    The purchase block has a bold, wrapping name per product, so a constant
    per-line budget either clips the last row or leaves a blank tail.  There
    is deliberately NO maximum height: a 50- or 100-product receipt must not
    continue onto a second page with a repeated header.
    """
    return measured_height(build_flowables(data))


def estimate_height(data: DocumentData) -> float:
    """Content-driven page height: min 140mm, max 400mm segment (7.6).

    Purchase documents opt out of the 400mm roll segment: their height is
    measured from the story and can be as tall as the receipt needs.
    """
    if data.purchase_invoice:
        return _measured_height(data)
    # Receipt identity (17.6): the contact lines sit under the store name
    # and the configured footer sits under the totals — ~4mm each, so they
    # are budgeted rather than left to eat the roll segment.
    identity_mm = 4.0 * sum(
        1 for v in (data.store.phone, data.store.address) if v
    )
    footer_text_mm = 4.0 if data.store.footer else 0.0
    header_mm = 45.0 + identity_mm
    footer_mm = 25.0 + footer_text_mm
    rows_mm = 0.0

    for line in data.lines:
        # Normalized item = name row (9pt) + value row (8.5pt) with 1.5pt
        # padding each ≈ 9.5mm; 10.0mm also covers a name that wraps once.
        rows_mm += 10.0
        if line.sku or line.barcode or line.base_qty:
            rows_mm += 4.4
        if line.line_discount:
            rows_mm += 4.4
        if not line.affects_inventory:
            # The financial-only marker can wrap the name onto a second line.
            rows_mm += 4.4
    totals_rows = 4
    if data.totals is not None:
        totals_rows += sum(
            1
            for v in (
                data.totals.line_discounts_sum,
                data.totals.invoice_discount,
                data.totals.paid,
                data.totals.remaining,
                data.totals.overpayment,
                data.totals.payment_status,
                data.totals.change,
                data.totals.debt,
                data.totals.payment_method,
            )
            if v
        )
    totals_mm = 4.0 * totals_rows
    void_mm = 8.0 if data.header.is_void else 0.0
    total = header_mm + rows_mm + totals_mm + footer_mm + void_mm
    return max(140.0, min(400.0, total)) * mm
