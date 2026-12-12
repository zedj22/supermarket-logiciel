"""Return-adjusted purchase statement template (A4 + 80mm).

This template is used ONLY when ``DocumentData.statement`` is set, i.e. for
``document_type="purchase_statement"``. The original purchase invoice
template (``invoice_a4`` / ``invoice_80mm``) is untouched and keeps printing
the original document with its original values, so a historical supplier
invoice is never rewritten.

A4 layout: identity → meta → items (10 columns: #, product, unit, original
qty, returned qty, remaining qty, unit price, original line total, returned
amount, net line total) → money summary (before and after returns) →
quantity summary → return documents → note. Column order mirrors for
``locale=ar`` and every value is a pre-formatted display string from
``build_purchase_statement_document``. Zero business logic here.
"""

from __future__ import annotations

from reportlab.lib.units import mm
from reportlab.pdfbase.pdfmetrics import stringWidth
from reportlab.platypus import Flowable, Paragraph, Spacer, Table, TableStyle

from app.printing.document_data import DocumentData
from app.printing.fonts import FONT_REGULAR
from app.printing.labels import label
from app.printing.styles import paragraph_style
from app.printing.text import shape_text

CONTENT_WIDTH = 180 * mm
#: A4 columns — 10 equal-purpose widths that sum to the 180mm body.
COL_WIDTHS = [
    6 * mm,   # #
    38 * mm,  # product
    12 * mm,  # unit
    13 * mm,  # original qty
    13 * mm,  # returned qty
    14 * mm,  # remaining qty
    19 * mm,  # unit price
    21 * mm,  # original line total
    22 * mm,  # returned amount
    22 * mm,  # net line total
]
HAIRLINE = 0.6

_HEADER_KEYS = (
    "#",
    "col_product",
    "col_unit",
    # Short forms: the full wording wrapped mid-word in the narrow
    # quantity / money columns ("Retur ned", "Total d'origi ne").
    "col_orig_qty_short",
    "col_ret_qty_short",
    "col_rem_qty_short",
    "price",
    "col_orig_total_short",
    "col_ret_amount_short",
    "col_net_line",
)

# ── thermal geometry (80mm) ─────────────────────────────────────────────
THERMAL_WIDTH = 72 * mm
CELL_PAD = 2.0
_MONEY_SIZE = 8.0
_MONEY_SIZE_MIN = 7.0


def _p(
    text: str,
    size: float,
    rtl: bool,
    *,
    bold: bool = False,
    align: str | None = None,
) -> Paragraph:
    style = paragraph_style(
        f"stmt-{size}-{bold}-{align}-{rtl}",
        size=size,
        leading=size * 1.3,
        rtl=rtl,
        bold=bold,
        align=align,
    )
    return Paragraph(shape_text(text), style)


def _fits(text: str, size: float, usable: float) -> bool:
    return stringWidth(shape_text(text), FONT_REGULAR, size) <= usable


def _money_cell(text: str, rtl: bool, usable: float, *, bold: bool = False) -> Paragraph:
    """Shrink (never wrap) an amount so a money column stays one line."""
    size = _MONEY_SIZE
    while size > _MONEY_SIZE_MIN and not _fits(text, size, usable):
        size -= 0.5
    return _p(text, size, rtl, bold=bold, align="left")


def _table(rows: list[list[Paragraph]], widths: list[float], *, rtl: bool) -> Table:
    table = Table(
        rows,
        colWidths=widths if not rtl else list(reversed(widths)),
        repeatRows=1,
    )
    table.setStyle(
        TableStyle(
            [
                ("VALIGN", (0, 0), (-1, -1), "TOP"),
                ("BACKGROUND", (0, 0), (-1, 0), "#eeeeee"),
                ("GRID", (0, 0), (-1, -1), HAIRLINE, "grey"),
                ("BOX", (0, 0), (-1, -1), 0.9, "black"),
                ("TOPPADDING", (0, 0), (-1, -1), 2),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 2),
                ("LEFTPADDING", (0, 0), (-1, -1), 3),
                ("RIGHTPADDING", (0, 0), (-1, -1), 3),
            ]
        )
    )
    return table


def _items_table(data: DocumentData) -> Flowable | None:
    if not data.lines:
        return None
    rtl = data.rtl
    locale = data.meta.locale  # meta is always set by builders
    header = [
        _p(label(key, locale) if key != "#" else "#", 7.5, rtl, bold=True, align="center")
        for key in _HEADER_KEYS
    ]
    rows: list[list[Paragraph]] = [header if not rtl else list(reversed(header))]
    for index, line in enumerate(data.lines, start=1):
        name = line.name
        if not line.affects_inventory:
            name = f"{name} [{label('financial_only', locale)}]"
        cells = [
            _p(str(index), 9, rtl, align="center"),
            _p(name, 9, rtl),
            _p(line.unit_label, 8.5, rtl, align="center"),
            _p(line.qty, 9, rtl, align="center"),
            _p(line.returned_qty or "0", 9, rtl, align="center"),
            _p(line.remaining_qty or line.qty, 9, rtl, align="center"),
            # Amounts shrink to fit instead of wrapping onto two lines.
            _money_cell(line.unit_price, rtl, COL_WIDTHS[6] - 6),
            _money_cell(line.line_total, rtl, COL_WIDTHS[7] - 6),
            _money_cell(line.returned_amount or "", rtl, COL_WIDTHS[8] - 6),
            _money_cell(
                line.net_total or line.line_total, rtl, COL_WIDTHS[9] - 6
            ),
        ]
        rows.append(cells if not rtl else list(reversed(cells)))
    return _table(rows, COL_WIDTHS, rtl=rtl)


def _summary_table(
    data: DocumentData, pairs: list[tuple[str, str | None]], *, bold_keys: set[str]
) -> Flowable | None:
    """Two-column label/value block; empty values remove their own row."""
    rows = [(lab, val) for lab, val in pairs if val]
    if not rows:
        return None
    rtl = data.rtl
    body: list[list[Paragraph]] = []
    for lab, val in rows:
        bold = lab in bold_keys
        left = _p(lab, 9.5, rtl, bold=bold)
        right = _p(val or "", 9.5, rtl, bold=bold, align="right" if not rtl else "left")
        body.append([left, right] if not rtl else [right, left])
    table = Table(body, colWidths=[CONTENT_WIDTH * 0.62, CONTENT_WIDTH * 0.38])
    table.setStyle(
        TableStyle(
            [
                ("VALIGN", (0, 0), (-1, -1), "TOP"),
                ("TOPPADDING", (0, 0), (-1, -1), 2),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 2),
                ("GRID", (0, 0), (-1, -1), HAIRLINE, "grey"),
            ]
        )
    )
    return table


def _money_summary(data: DocumentData) -> Flowable | None:
    st = data.statement
    if st is None:
        return None
    locale = data.meta.locale
    t = data.totals
    pairs = [
        (label("stmt_before_returns", locale), ""),
        (label("subtotal", locale), t.subtotal if t else None),
        (label("col_invoice_discount", locale), t.invoice_discount if t else None),
        (label("total", locale), st.original_total),
        (label("amount_paid", locale), st.paid),
        (label("remaining", locale), t.remaining if t else None),
        (label("stmt_after_returns", locale), ""),
        (label("stmt_returned_value", locale), st.returned_total),
        (label("stmt_net_total", locale), st.net_total),
        (label("stmt_applied", locale), st.applied_reduction),
        (label("stmt_unapplied", locale), st.unapplied_amount),
        (label("stmt_net_remaining", locale), st.net_remaining),
    ]
    return _summary_table(
        data,
        pairs,
        bold_keys={label("total", locale), label("stmt_net_total", locale)},
    )


def _quantity_summary(data: DocumentData) -> Flowable | None:
    st = data.statement
    if st is None:
        return None
    locale = data.meta.locale
    return _summary_table(
        data,
        [
            (label("stmt_original_qty", locale), st.original_qty),
            (label("stmt_returned_qty", locale), st.returned_qty),
            (label("stmt_remaining_qty", locale), st.remaining_qty),
        ],
        bold_keys={label("stmt_remaining_qty", locale)},
    )


def _return_documents(data: DocumentData) -> Flowable | None:
    st = data.statement
    if st is None or not st.returns:
        return None
    rtl = data.rtl
    locale = data.meta.locale
    header = [
        _p("#", 8.5, rtl, bold=True, align="center"),
        _p(label("return_number", locale), 8.5, rtl, bold=True),
        _p(label("date", locale), 8.5, rtl, bold=True),
        _p(label("col_total", locale), 8.5, rtl, bold=True, align="right"),
    ]
    rows: list[list[Paragraph]] = [header if not rtl else list(reversed(header))]
    for index, row in enumerate(st.returns, start=1):
        cells = [
            _p(str(index), 9, rtl, align="center"),
            _p(row.number, 9, rtl),
            _p(row.date, 9, rtl),
            _p(row.total, 9, rtl, align="right" if not rtl else "left"),
        ]
        rows.append(cells if not rtl else list(reversed(cells)))
    # `_table` reverses the widths for Arabic: without that the total column
    # got the 10mm # width and "360.00 DA" printed one digit per line.
    return _table(rows, [10 * mm, 60 * mm, 60 * mm, 50 * mm], rtl=rtl)


def _meta_table(data: DocumentData) -> Flowable:
    rtl = data.rtl
    locale = data.meta.locale
    rows: list[tuple[str, str]] = [
        (label("invoice_number", locale), data.header.document_number),
        (
            label("date", locale),
            data.header.occurred_date or data.header.occurred_at,
        ),
    ]
    if data.header.occurred_time:
        rows.append((label("time", locale), data.header.occurred_time))
    if data.header.supplier_name:
        rows.append((label("supplier", locale), data.header.supplier_name))
    if data.header.supplier_phone:
        rows.append((label("phone", locale), data.header.supplier_phone))
    if data.cashier_name:
        rows.append((label("cashier", locale), data.cashier_name))
    if data.header.status_label:
        rows.append((label("status", locale), data.header.status_label))
    body: list[list[Paragraph]] = []
    for lab, val in rows:
        label_cell = _p(lab, 9.5, rtl, bold=True)
        value_cell = _p(val, 9.5, rtl, align="left")
        body.append([label_cell, value_cell] if not rtl else [value_cell, label_cell])
    # Same reversal rule: the wide column follows the value, not the label.
    widths = (
        [CONTENT_WIDTH * 0.3, CONTENT_WIDTH * 0.7]
        if not rtl
        else [CONTENT_WIDTH * 0.7, CONTENT_WIDTH * 0.3]
    )
    table = Table(body, colWidths=widths)
    table.setStyle(
        TableStyle(
            [
                ("VALIGN", (0, 0), (-1, -1), "TOP"),
                ("GRID", (0, 0), (-1, -1), HAIRLINE, "grey"),
                ("BOX", (0, 0), (-1, -1), 0.9, "black"),
                ("BACKGROUND", (0, 0), (0, -1), "#f7f7f7"),
                ("TOPPADDING", (0, 0), (-1, -1), 2.5),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 2.5),
            ]
        )
    )
    return table


def build_flowables(data: DocumentData) -> list[Flowable]:
    """A4 statement story."""
    rtl = data.rtl
    locale = data.meta.locale
    story: list[Flowable] = []

    story.append(_p(data.store.name, 18, rtl, bold=True, align="center"))
    if data.store.phone:
        story.append(_p(data.store.phone, 10, rtl, align="center"))
    if data.store.address:
        story.append(_p(data.store.address, 10, rtl, align="center"))
    story.append(_p(data.header.document_title, 13, rtl, bold=True, align="center"))
    story.append(_p(label("stmt_note", locale), 9, rtl, align="center"))
    story.append(Spacer(1, 4 * mm))

    story.append(_meta_table(data))
    story.append(Spacer(1, 4 * mm))

    items = _items_table(data)
    if items is not None:
        story.append(items)
        story.append(Spacer(1, 4 * mm))

    money = _money_summary(data)
    if money is not None:
        story.append(money)
        story.append(Spacer(1, 4 * mm))

    quantities = _quantity_summary(data)
    if quantities is not None:
        # The three totals add DOCUMENT units, so a carton + kg + piece
        # purchase is never presented as one physical quantity.
        story.append(_p(label("stmt_qty_units_note", locale), 9, rtl, bold=True))
        story.append(Spacer(1, 1.5 * mm))
        story.append(quantities)
        story.append(Spacer(1, 4 * mm))

    returns = _return_documents(data)
    if returns is not None:
        story.append(_p(label("stmt_return_docs", locale), 10, rtl, bold=True))
        story.append(Spacer(1, 1.5 * mm))
        story.append(returns)

    if data.meta.note:
        story.append(Spacer(1, 3 * mm))
        story.append(_p(f"{label('note', locale)}: {data.meta.note}", 9.5, rtl))

    if data.store.footer:
        story.append(Spacer(1, 4 * mm))
        story.append(_p(data.store.footer, 9.5, rtl, align="center"))

    story.append(Spacer(1, 6 * mm))
    story.append(
        _p(
            f"{label('generated', locale)}: {data.meta.generated_at}",
            8,
            rtl,
            align="center",
        )
    )
    return story


def build_thermal_flowables(data: DocumentData) -> list[Flowable]:
    """80mm statement story — a block per line, never 10 squeezed columns."""
    rtl = data.rtl
    locale = data.meta.locale
    text_align = "right" if rtl else "left"
    money_usable = THERMAL_WIDTH / 2 - 2 * CELL_PAD
    #: Half-width cell usable width for the per-line figures below.
    pair_usable = THERMAL_WIDTH / 2 - 2 * CELL_PAD

    story: list[Flowable] = []
    story.append(_p(data.store.name, 14, rtl, bold=True, align="center"))
    if data.store.phone:
        story.append(_p(data.store.phone, 8, rtl, align="center"))
    if data.store.address:
        story.append(_p(data.store.address, 8, rtl, align="center"))
    story.append(_p(data.header.document_title, 10, rtl, bold=True, align="center"))
    story.append(Spacer(1, 2 * mm))

    meta = [
        f"{label('invoice_number', locale)}: {data.header.document_number}",
        f"{label('date', locale)}: "
        f"{data.header.occurred_date or data.header.occurred_at}",
    ]
    if data.header.occurred_time:
        meta.append(
            f"{label('time', locale)}: {data.header.occurred_time}"
        )
    if data.header.supplier_name:
        meta.append(f"{label('supplier', locale)}: {data.header.supplier_name}")
    if data.header.supplier_phone:
        meta.append(f"{label('phone', locale)}: {data.header.supplier_phone}")
    if data.header.status_label:
        meta.append(f"{label('status', locale)}: {data.header.status_label}")
    for text in meta:
        story.append(_p(text, 7.5, rtl, align=text_align))

    story.append(Spacer(1, 1.5 * mm))
    story.append(_p(label("stmt_note", locale), 7, rtl, align=text_align))
    story.append(Spacer(1, 2 * mm))

    for line in data.lines:
        name = line.name
        if not line.affects_inventory:
            name = f"{name} [{label('financial_only', locale)}]"
        story.append(_p(name, 9, rtl, bold=True, align=text_align))
        story.append(
            _p(
                f"{line.qty} × {line.unit_label} × {line.unit_price}",
                8,
                rtl,
                align=text_align,
            )
        )
        # Short header forms here: the full wording wrapped "DA" onto its
        # own line inside the 36mm half-column (seen in French).
        pair = Table(
            [
                [
                    _p(f"{label('col_ret_qty_short', locale)}: {line.returned_qty or '0'}", 7.5, rtl),
                    _p(f"{label('col_rem_qty_short', locale)}: {line.remaining_qty or line.qty}", 7.5, rtl, align="right" if not rtl else "left"),
                ],
                [
                    _money_cell(
                        f"{label('col_orig_total_short', locale)}: {line.line_total}",
                        rtl,
                        pair_usable,
                    ),
                    _money_cell(
                        f"{label('col_net_line', locale)}: {line.net_total or line.line_total}",
                        rtl,
                        pair_usable,
                    ),
                ],
            ],
            colWidths=[THERMAL_WIDTH / 2, THERMAL_WIDTH / 2],
        )
        pair.setStyle(
            TableStyle(
                [
                    ("VALIGN", (0, 0), (-1, -1), "TOP"),
                    ("TOPPADDING", (0, 0), (-1, -1), 0.5),
                    ("BOTTOMPADDING", (0, 0), (-1, -1), 0.5),
                    ("LEFTPADDING", (0, 0), (-1, -1), CELL_PAD),
                    ("RIGHTPADDING", (0, 0), (-1, -1), CELL_PAD),
                ]
            )
        )
        story.append(pair)
        if (line.returned_amount or "0") not in ("", "0", "0.00 DA"):
            story.append(
                _p(
                    f"{label('col_ret_amount', locale)}: {line.returned_amount}",
                    7.5,
                    rtl,
                    align=text_align,
                )
            )
        story.append(Spacer(1, 1.2 * mm))

    st = data.statement
    if st is not None:
        story.append(Spacer(1, 1.5 * mm))
        rows = [
            (label("total", locale), st.original_total),
            (label("amount_paid", locale), st.paid),
            (label("stmt_returned_value", locale), st.returned_total),
            (label("stmt_net_total", locale), st.net_total),
            (label("stmt_applied", locale), st.applied_reduction),
            (label("stmt_unapplied", locale), st.unapplied_amount),
            (label("stmt_net_remaining", locale), st.net_remaining),
        ]
        story.append(
            _p(label("stmt_qty_units_note", locale), 7.5, rtl, bold=True)
        )
        for lab, val in (
            (label("stmt_original_qty", locale), st.original_qty),
            (label("stmt_returned_qty", locale), st.returned_qty),
            (label("stmt_remaining_qty", locale), st.remaining_qty),
        ):
            story.append(_p(f"{lab}: {val}", 7.5, rtl, align=text_align))
        body: list[list[Paragraph]] = []
        for lab, val in rows:
            bold = lab in (
                label("stmt_net_total", locale),
                label("stmt_net_remaining", locale),
            )
            label_cell = _p(lab, 8, rtl, bold=bold)
            value_cell = _money_cell(val, rtl, money_usable, bold=bold)
            body.append([value_cell, label_cell] if rtl else [label_cell, value_cell])
        table = Table(body, colWidths=[THERMAL_WIDTH * 0.62, THERMAL_WIDTH * 0.38])
        table.setStyle(
            TableStyle(
                [
                    ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
                    ("TOPPADDING", (0, 0), (-1, -1), 1.2),
                    ("BOTTOMPADDING", (0, 0), (-1, -1), 1.2),
                ]
            )
        )
        story.append(table)

        if st.returns:
            story.append(Spacer(1, 2 * mm))
            story.append(_p(label("stmt_return_docs", locale), 8, rtl, bold=True))
            for row in st.returns:
                # Number on its own line keeps the long reference and the
                # timestamp from wrapping into one unreadable block.
                story.append(_p(row.number, 7.5, rtl, align=text_align))
                story.append(
                    _p(f"{row.date} · {row.total}", 7.5, rtl, align=text_align)
                )

    if data.meta.note:
        story.append(Spacer(1, 1.5 * mm))
        story.append(_p(f"{label('note', locale)}: {data.meta.note}", 7.5, rtl))

    story.append(Spacer(1, 2 * mm))
    story.append(_p(data.store.name, 8, rtl, align="center"))
    if data.store.footer:
        story.append(Spacer(1, 1.5 * mm))
        story.append(_p(data.store.footer, 7.5, rtl, align="center"))
    return story


def estimate_height(data: DocumentData) -> float:
    """Content-driven 80mm page height (min 140mm, max 400mm segment)."""
    identity_mm = 4.0 * sum(
        1 for value in (data.store.phone, data.store.address) if value
    )
    header_mm = 52.0 + identity_mm
    footer_mm = 30.0 + (4.0 if data.store.footer else 0.0)
    rows_mm = 0.0
    for line in data.lines:
        # name (may wrap) + quantity row + returned/remaining row +
        # original/net row + spacing. The old 19mm estimate pushed the last
        # footer line onto a nearly empty second page.
        rows_mm += 24.0
        if not line.affects_inventory:
            rows_mm += 4.4
        if (line.returned_amount or "0") not in ("", "0", "0.00 DA"):
            rows_mm += 4.4
    summary_mm = 5.0 * 11
    returns_mm = 0.0
    if data.statement is not None:
        returns_mm = 6.0 + 9.0 * len(data.statement.returns)
    total = header_mm + rows_mm + summary_mm + returns_mm + footer_mm
    return max(140.0, min(400.0, total)) * mm
