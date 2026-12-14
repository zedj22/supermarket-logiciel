"""Shared 80mm purchase product rows (original invoice + adjusted statement).

Both 80mm PURCHASE documents print a product the same way:

    1. **Bold product name**                    72mm, spans every column
    qty × unit   |   unit price   |   line total   34% / 33% / 33%
    <optional extra rows>                       spans every column
    -----------------------------------------  subtle hairline

Four facts, nothing else: no SKU row, no barcode row, no ``أساسي`` base-unit
row, and no ``بدون تأثير على المخزون`` marker — a supplier document does not
print the catalogue data behind a line, and the same row shape for every
line is what keeps the money columns aligned.

``purchase_items_table`` is the single renderer; the adjusted purchase
statement adds its per-line return facts through ``extra_rows`` instead of
re-implementing the row.  Geometry uses the real printable width (72mm minus
reportlab's 6pt frame padding per side): a wider table is centred into a
negative offset and bleeds into the 4mm paper margin, which a thermal
printer cannot print.

``measured_height`` builds the page height from the actual flowables with NO
maximum: an 80mm receipt is one continuous roll segment, so a 100-product
receipt must stay on ONE page instead of restarting its header mid-document.
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from decimal import Decimal, InvalidOperation

from reportlab.lib.units import mm
from reportlab.pdfbase.pdfmetrics import stringWidth
from reportlab.platypus import Paragraph, Table, TableStyle

from app.printing.document_data import DocumentData, LineItem
from app.printing.fonts import FONT_BOLD, FONT_REGULAR
from app.printing.styles import paragraph_style
from app.printing.text import format_qty, shape_text

#: 80mm page − 4mm margins − reportlab's 6pt frame padding per side.
CONTENT_WIDTH = 72 * mm - 12.0
#: Value-row ratios: ``qty × unit`` | ``unit price`` | ``line total``.
#: The quantity cell is the widest of the three: `171 × piece` must never
#: wrap the unit onto its own line.  Measured at 8.5pt, the money columns
#: get 59.4pt usable, so `153 900.00 DA` (58.28pt) and `999 999.99 DA`
#: print at full size; only a 9-digit amount shrinks a step.
COL_WIDTHS = [0.34 * CONTENT_WIDTH, 0.33 * CONTENT_WIDTH, 0.33 * CONTENT_WIDTH]
#: The name stays the loudest line of the row, but one step lighter than
#: before: 9.0pt bold instead of 9.5pt bold.  The bundled IBM Plex Sans
#: Arabic family ships only Regular and Bold (checksum-verified, see
#: ``fonts.py``), so there is no Medium face to switch to; the smaller size
#: is what removes the heavy look while keeping it readable on thermal
#: paper.  Money stays one step below at 8.5pt.
NAME_SIZE = 9.0
VALUE_SIZE = 8.5
#: Shrink floor for a value cell: a wrapped amount is unreadable on 80mm
#: paper, so it steps down instead (the meta size of this receipt is 7.5pt).
VALUE_SIZE_MIN = 7.0
#: Extra per-line facts (adjusted statement): small, still readable.
META_SIZE = 7.5
META_SIZE_MIN = 7.0

#: Cell padding / row spacing (points).
PAD = 2.0
ITEM_GAP = 3.4
#: Sequential line-number column.  `9999.` still fits at the bold name
#: size, and the number has its OWN cell, so a wrapped name starts beside
#: it instead of running under it.
NUM_WIDTH = 24.0
#: The name row is a nested table inside a spanned cell of the item table,
#: so it gets the cell's inner width (the outer cell pads both sides).
NAME_WIDTH = CONTENT_WIDTH - NUM_WIDTH - 2 * PAD
#: Product separator weight and colour, chosen for a 203 dpi thermal head
#: (Xprinter XP-365B class).  The old 0.4pt 50%-grey hairline is 1.1 dots
#: at that resolution AND needs dithering to grey: the preview showed it,
#: the driver's raster step dropped it, so the paper had no line at all.
#: 1.0pt solid black is 2.8 dots wide and prints as a continuous rule.
SEPARATOR = 1.0
SEPARATOR_COLOR = "black"
#: A short receipt still fills a normal roll segment.
MIN_HEIGHT_MM = 140.0
#: `Flowable.wrap` needs a height bound; this one never limits a receipt
#: (the PDF page limit is 14400pt = 5080mm, and a 100-line receipt is far
#: below that).
_UNBOUNDED = 20000 * mm

#: `extra_rows(line)` → additional rows under the value row.  A row with a
#: single cell spans the full width.
ExtraRows = Callable[[LineItem], Sequence[Sequence[Paragraph]]]


def paragraph(text: str, size: float, rtl: bool, *, bold: bool = False,
              align: str | None = None) -> Paragraph:
    """One shaped Paragraph; `align=None` follows the script."""
    style = paragraph_style(
        f"pr-{size}-{bold}-{align}-{rtl}",
        size=size,
        leading=size * 1.2,
        rtl=rtl,
        bold=bold,
        align=align,
    )
    return Paragraph(shape_text(text), style)


def fit(
    text: str,
    usable: float,
    size: float,
    rtl: bool,
    *,
    bold: bool = False,
    align: str,
    floor: float = VALUE_SIZE_MIN,
) -> Paragraph:
    """A cell that shrinks instead of wrapping.

    Steps down by 0.5pt (never below ``floor``) until the shaped text fits
    ``usable`` on one line, which is what keeps the money columns aligned.
    """
    shaped = shape_text(text)
    font = FONT_BOLD if bold else FONT_REGULAR
    while size > floor and stringWidth(shaped, font, size) > usable:
        size -= 0.5
    return paragraph(text, size, rtl, bold=bold, align=align)


def _name_row(index: int, name: str, rtl: bool) -> Table:
    """`1. Name` — number in its own cell, name wraps beside it.

    The number is the line position in the document (1-based), never a
    barcode or a product id: the same product bought twice gets 2 and 3.
    """
    number = paragraph(f"{index}.", NAME_SIZE, rtl, bold=True, align="right")
    text = paragraph(name, NAME_SIZE, rtl, bold=True,
                     align="right" if rtl else "left")
    gap = 3.0
    if rtl:
        cells = [text, number]
        widths = [NAME_WIDTH, NUM_WIDTH]
        pads = [("RIGHTPADDING", (0, 0), (0, 0), gap)]
    else:
        cells = [number, text]
        widths = [NUM_WIDTH, NAME_WIDTH]
        pads = [("LEFTPADDING", (1, 0), (1, 0), gap)]
    row = Table([cells], colWidths=widths)
    row.setStyle(
        TableStyle(
            [
                ("VALIGN", (0, 0), (-1, -1), "TOP"),
                ("LEFTPADDING", (0, 0), (-1, -1), 0),
                ("RIGHTPADDING", (0, 0), (-1, -1), 0),
                ("TOPPADDING", (0, 0), (-1, -1), 0),
                ("BOTTOMPADDING", (0, 0), (-1, -1), 0),
                *pads,
            ]
        )
    )
    return row


def purchase_items_table(
    data: DocumentData,
    *,
    extra_rows: ExtraRows | None = None,
) -> Table | None:
    """The 80mm purchase item block, identical for every purchase document."""
    if not data.lines:
        return None
    rtl = data.rtl
    text_align = "right" if rtl else "left"
    #: Column order is mirrored for Arabic: name / qty×unit / price / total
    #: read from the right edge, exactly like the A4 and return tables.
    widths = list(COL_WIDTHS)
    if rtl:
        widths.reverse()
    qty_usable = COL_WIDTHS[0] - 2 * PAD
    money_usable = COL_WIDTHS[1] - 2 * PAD

    body: list[list[Paragraph]] = []
    span_rows: list[int] = []
    name_rows: list[int] = []
    separator_rows: list[int] = []
    for index, line in enumerate(data.lines, start=1):
        name = line.name
        if line.kind == "pack_component":
            # ASCII marker: the bundled IBM Plex Arabic font has no `└`.
            name = f"- {name}"
        body.append([_name_row(index, name, rtl)])
        span_rows.append(len(body) - 1)
        name_rows.append(len(body) - 1)

        value_row = [
            fit(
                f"{line.qty} × {line.unit_label}",
                qty_usable,
                VALUE_SIZE,
                rtl,
                align="center",
            ),
            fit(
                line.unit_price if line.show_money else "",
                money_usable,
                VALUE_SIZE,
                rtl,
                align="left",
            ),
            fit(
                line.line_total if line.show_money else "",
                money_usable,
                VALUE_SIZE,
                rtl,
                align="left",
            ),
        ]
        body.append(value_row if not rtl else list(reversed(value_row)))
        last_row = len(body) - 1

        for extra in (extra_rows(line) if extra_rows is not None else ()):
            cells = list(extra)
            body.append(cells if not rtl else list(reversed(cells)))
            if len(cells) == 1:
                span_rows.append(len(body) - 1)
            last_row = len(body) - 1

        separator_rows.append(last_row)

    table = Table(body, colWidths=widths)
    style: list[tuple] = [
        ("VALIGN", (0, 0), (-1, -1), "TOP"),
        ("TOPPADDING", (0, 0), (-1, -1), 1.0),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 2.6),
        ("LEFTPADDING", (0, 0), (-1, -1), PAD),
        ("RIGHTPADDING", (0, 0), (-1, -1), PAD),
    ]
    style += [("SPAN", (0, idx), (-1, idx)) for idx in span_rows]
    #: A little air above each product; the first one already has the
    #: spacer above the table.
    style += [
        ("TOPPADDING", (0, idx), (-1, idx), ITEM_GAP) for idx in name_rows[1:]
    ]
    #: One solid rule after each product's last row.  It is drawn as table
    #: content (a real stroke in the PDF), never as a preview decoration,
    #: and the row padding above it keeps it clear of the text.
    style += [
        ("LINEBELOW", (0, idx), (-1, idx), SEPARATOR, SEPARATOR_COLOR)
        for idx in separator_rows
    ]
    table.setStyle(TableStyle(style))
    return table


def line_stats(data: DocumentData) -> tuple[int, str | None]:
    """(number of product lines, total quantity with its unit).

    The quantity total is returned only when EVERY line shares one unit: a
    carton plus a kilogram is not a quantity, so a mixed purchase prints the
    line count alone instead of a misleading total.  The sum is taken from
    the already-formatted line quantities — presentation only, nothing is
    recalculated from the purchase records.
    """
    count = len(data.lines)
    units = {line.unit_label for line in data.lines}
    if len(units) != 1:
        return count, None
    total = Decimal("0")
    for line in data.lines:
        try:
            total += Decimal(line.qty.replace(" ", ""))
        except (InvalidOperation, AttributeError):
            return count, None
    return count, f"{format_qty(total)} {next(iter(units))}"


def measured_height(
    flowables: Sequence[object],
    *,
    width: float = CONTENT_WIDTH,
    floor_mm: float = MIN_HEIGHT_MM,
) -> float:
    """One continuous roll segment tall enough for every flowable.

    The height is MEASURED from the real story — header, wrapped product
    names, value rows, return rows, totals, footer — and deliberately has no
    upper bound: a fixed maximum is what used to push the products of a long
    receipt onto a second page with a repeated header.  Wrapping each
    flowable at the printable width is the same pass `SimpleDocTemplate`
    will run, so the frame is always tall enough.
    """
    total = 10 * mm  # top + bottom margin
    for flowable in flowables:
        _width, height = flowable.wrap(width, _UNBOUNDED)
        total += height
    # `SimpleDocTemplate` pads its frame by 6pt on both edges (4.23mm) plus
    # ~1.8mm of slack: with only a fraction of a point spare, one wrapped
    # name is enough to push the last totals row onto a second page.
    total += 6 * mm
    return max(floor_mm * mm, total)
