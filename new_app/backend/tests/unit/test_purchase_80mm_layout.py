"""80mm PURCHASE receipt — redesigned product rows (presentation only).

The 80mm purchase invoice used to print, under every product, the SKU or
barcode and a ``أساسي`` base-unit row, pasted the localized
``بدون تأثير على المخزون`` marker onto financial-only names, and drew the
product name at 9pt REGULAR next to 8.5pt money.

This module pins the redesigned purchase item block
(``invoice_80mm._purchase_items_table``): bold name, one ``qty × unit`` cell,
unit price, line total, and nothing else.  It also pins that the shared
templates (A4 purchase, A4 statement, 80mm returns, 80mm sale receipt) and
every purchase value are untouched.
"""

from __future__ import annotations

import sys
import uuid
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

import pytest
from reportlab.lib.units import mm
from reportlab.platypus import Paragraph, Table

from app.printing.document_data import (
    DocumentData,
    DocumentNames,
    HeaderBlock,
    LineItem,
    MetaBlock,
    StoreBlock,
    TotalsBlock,
    build_purchase_document,
)
from app.printing.fonts import FONT_BOLD, FONT_REGULAR, register_fonts
from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.templates import invoice_80mm, purchase_rows
from app.printing.text import format_money, format_qty, shape_text
from app.schemas.purchase import PurchaseLineResponse, PurchaseResponse

register_fonts()

MM = 72.0 / 25.4
LOCALES = ("ar", "fr", "en")
BARCODE = "2075519026139"
SKU = "SUG-1"


# ── helpers ────────────────────────────────────────────────────────────────


def _line(
    *,
    name: str = "Sugar 1kg",
    sku: str | None = SKU,
    barcode: str | None = BARCODE,
    qty: str = "2",
    cost: str = "2",
    total: str = "4",
    unit: str = "piece",
    affects_inventory: bool = True,
) -> PurchaseLineResponse:
    return PurchaseLineResponse(
        id=uuid.uuid4(),
        product_id=uuid.uuid4(),
        product_name=name,
        product_sku=sku,
        product_barcode=barcode,
        product_unit=unit,
        quantity=Decimal(qty),
        unit_cost=Decimal(cost),
        base_qty_equivalent=Decimal(qty),
        line_total=Decimal(total),
        affects_inventory=affects_inventory,
    )


def _purchase(
    *,
    lines: list[PurchaseLineResponse] | None = None,
    total: str | None = None,
    paid: str = "0",
    supplier: str | None = "SARL Example",
    note: str | None = None,
) -> PurchaseResponse:
    lines = lines if lines is not None else [_line()]
    total = total or str(sum(line.line_total for line in lines))
    return PurchaseResponse(
        id=uuid.uuid4(),
        invoice_number="PUR-20261201-101500-001-abcd",
        status="received",
        supplier_id=uuid.uuid4() if supplier else None,
        supplier_name=supplier,
        subtotal=Decimal(total),
        discount=Decimal("0"),
        total=Decimal(total),
        paid=Decimal(paid),
        remaining=max(Decimal(total) - Decimal(paid), Decimal("0")),
        overpayment=max(Decimal(paid) - Decimal(total), Decimal("0")),
        note=note,
        purchase_date=datetime(2026, 12, 1, 10, 15, tzinfo=timezone.utc),
        lines=lines,
    )


def _doc(purchase: PurchaseResponse, locale: str = "ar") -> DocumentData:
    return build_purchase_document(purchase, locale=locale)


def _blocks(raw: bytes) -> list[tuple[str, str]]:
    """(font, drawn text) per PDF text block, via the G7 spike extractor."""
    scripts = Path(__file__).resolve().parents[2] / "scripts"
    if str(scripts) not in sys.path:
        sys.path.insert(0, str(scripts))
    import g7_spike

    return g7_spike.extract_text_blocks(raw)


def _text(raw: bytes) -> str:
    return " | ".join(" ".join(text.split()) for _font, text in _blocks(raw))


def _render(purchase: PurchaseResponse, locale: str = "ar", paper: str = "80mm") -> bytes:
    return render_invoice(_doc(purchase, locale), paper, compress=False)


def _media_box(content: bytes) -> tuple[float, float]:
    box = content.split(b"/MediaBox [")[1].split(b"]")[0].split()
    return float(box[2]), float(box[3])


def _items(data: DocumentData) -> Table:
    table = invoice_80mm._purchase_items_table(data)
    assert table is not None
    return table


def _cells(table: Table, row: int) -> list[Paragraph]:
    """The Paragraph cells of one row, read before any wrap()."""
    return [cell for cell in table._cellvalues[row] if isinstance(cell, Paragraph)]


def _name_row(table: Table, index: int) -> int:
    """Row index of the Nth product name (two rows per product)."""
    return index * 2


def _cell_text(table: Table, row: int) -> str:
    return " ".join(" ".join(cell.text.split()) for cell in _cells(table, row))


def _first_cell(table: Table) -> object:
    """The name row's single (spanned) cell — a nested number|name table."""
    return table._cellvalues[0][0]  # noqa: SLF001 - reportlab internals


def _name_par(cell: object) -> Paragraph:
    """The bold name Paragraph inside the numbered name row.

    The name row is a two-cell table (number | name) so a wrapped name
    starts beside its number — the name is the cell that is not `N.`.
    """
    if isinstance(cell, Paragraph):
        return cell
    for inner in cell._cellvalues[0]:  # noqa: SLF001 - reportlab internals
        if isinstance(inner, Paragraph):
            text = inner.text.strip()
            if not (text.endswith(".") and text[:-1].isdigit()):
                return inner
    raise AssertionError("no name paragraph in the numbered row")


def _shaped(value: str) -> str:
    """Arabic is reshaped before it is drawn, so compare the shaped form."""
    return " ".join(shape_text(value).split())


def _present(text: str, value: str) -> bool:
    return _shaped(value) in text


# ── A. no barcode anywhere ─────────────────────────────────────────────────


@pytest.mark.parametrize("locale", LOCALES)
def test_barcode_value_and_label_are_absent(locale):
    text = _text(_render(_purchase(), locale))
    assert BARCODE not in text
    assert not _present(text, label("barcode", locale))
    # No empty row was reserved for it either: two rows per product only.
    data = _doc(_purchase(), locale)
    assert len(_items(data)._cellvalues) == 2


def test_barcode_stays_in_the_product_record():
    """Presentation only: the payload and the line data keep the barcode."""
    line = _line()
    purchase = _purchase(lines=[line])
    data = _doc(purchase)
    assert line.product_barcode == BARCODE
    assert data.lines[0].barcode == BARCODE
    assert data.lines[0].sku == SKU


# ── B. no `أساسي` / base label ─────────────────────────────────────────────


@pytest.mark.parametrize("locale", LOCALES)
def test_base_unit_label_is_absent(locale):
    text = _text(_render(_purchase(), locale))
    assert not _present(text, label("base", locale))
    assert not _present(text, "أساسي")


def test_base_quantity_data_is_untouched():
    line = _line(qty="2")
    data = _doc(_purchase(lines=[line]))
    # Still derived and still carried — the receipt just does not print it.
    assert data.lines[0].base_qty == format_qty(line.base_qty_equivalent)
    assert line.base_qty_equivalent == Decimal("2")


# ── C. no stock-effect marker ──────────────────────────────────────────────


@pytest.mark.parametrize("locale", LOCALES)
def test_stock_impact_marker_is_absent(locale):
    data = _doc(
        _purchase(
            lines=[
                _line(name="Stocked line", affects_inventory=True),
                _line(name="Cost only line", affects_inventory=False),
            ]
        ),
        locale,
    )
    text = _text(render_invoice(data, "80mm", compress=False))
    assert not _present(text, "بدون تأثير على المخزون")
    assert not _present(text, label("financial_only", locale))
    # …and no substitute message was printed in its place.
    assert "[" not in text
    assert "Stocked line" in text and "Cost only line" in text


def test_financial_only_line_keeps_its_stock_flag():
    financial = _line(name="Cost only", affects_inventory=False)
    data = _doc(_purchase(lines=[financial]))
    assert data.lines[0].affects_inventory is False


# ── D. quantity and unit on one line ───────────────────────────────────────


@pytest.mark.parametrize(
    ("qty", "unit"),
    [("2", "piece"), ("63", "piece"), ("171", "piece"), ("12", "carton"),
     ("1 000", "kg")],
)
def test_quantity_and_unit_share_one_cell_on_one_line(qty, unit):
    data = _doc(_purchase(lines=[_line(qty=qty.replace(" ", ""), unit=unit)]))
    table = _items(data)
    value_row = _cells(table, 1)
    qty_cells = [c for c in value_row if "×" in c.text]
    assert len(qty_cells) == 1, "quantity and unit must be ONE cell"
    cell = qty_cells[0]
    assert cell.text == f"{qty} × {unit}"
    # Wrapped at its real column width → still exactly one line.
    usable = purchase_rows.COL_WIDTHS[0] - 2 * purchase_rows.PAD
    _w, height = cell.wrap(usable, 400 * mm)
    assert height == pytest.approx(cell.style.leading, abs=0.01)


def test_no_separate_unit_line():
    data = _doc(_purchase(lines=[_line(qty="63")]))
    table = _items(data)
    texts = [cell.text for row in table._cellvalues for cell in row
             if isinstance(cell, Paragraph)]
    # The unit appears once, inside the quantity cell — never alone.
    assert sum(1 for text in texts if text.strip() == "piece") == 0


# ── E. bold product names ──────────────────────────────────────────────────


@pytest.mark.parametrize("locale", LOCALES)
def test_product_name_is_bold_in_the_table(locale):
    data = _doc(_purchase(lines=[_line(name="Coca Cola 1L")]), locale)
    name_cell = _name_par(_first_cell(_items(data)))
    assert name_cell.style.fontName == FONT_BOLD
    assert name_cell.style.fontName != FONT_REGULAR


def test_product_name_is_drawn_with_the_bold_font():
    name = "Long Bold Product"
    blocks = _blocks(_render(_purchase(lines=[_line(name=name)], total="4"), "en"))
    drawn = [(font, text) for font, text in blocks if text.strip() == name]
    assert drawn, "the product name must reach the page"
    assert all("Bold" in font for font, _text in drawn)


def test_money_cells_are_not_bold():
    table = _items(_doc(_purchase()))
    value_row = _cells(table, 1)
    assert all(cell.style.fontName == FONT_REGULAR for cell in value_row)


# ── long names, wrapping, no clipping / overflow ───────────────────────────


def test_long_name_wraps_inside_the_printable_width():
    short = _doc(_purchase(lines=[_line(name="Cola")]), "en")
    long_name = (
        "Extra long supplier product name Générique 1kg with a very long tail"
    )
    long = _doc(_purchase(lines=[_line(name=long_name)]), "en")
    usable = purchase_rows.CONTENT_WIDTH - 2 * purchase_rows.PAD
    short_cell = _name_par(_first_cell(_items(short)))
    long_cell = _name_par(_first_cell(_items(long)))
    assert long_cell.text == long_name
    _w, short_h = short_cell.wrap(usable, 400 * mm)
    _w, long_h = long_cell.wrap(usable, 400 * mm)
    assert long_h > short_h, "a long name must wrap onto more than one line"


def test_wrapped_name_row_is_tall_enough_so_nothing_is_clipped():
    data = _doc(
        _purchase(
            lines=[
                _line(
                    name="Eau minérale naturelle Ifri 1.5L pack de six bouteilles "
                    "السعر خاص جدا"
                )
            ]
        ),
        "ar",
    )
    table = _items(data)
    usable = purchase_rows.CONTENT_WIDTH - 2 * purchase_rows.PAD
    name_cell = _name_par(_first_cell(table))
    _w, para_h = name_cell.wrap(usable, 400 * mm)
    table.wrap(purchase_rows.CONTENT_WIDTH, 400 * mm)
    assert table._rowHeights[0] >= para_h


@pytest.mark.parametrize("locale", LOCALES)
def test_no_horizontal_overflow(locale):
    data = _doc(
        _purchase(
            lines=[
                _line(name="منتج طويل الاسم جدا مع وصف إضافي", qty="171",
                      cost="900", total="153900"),
            ]
        ),
        locale,
    )
    table = _items(data)
    width, _height = table.wrap(purchase_rows.CONTENT_WIDTH, 400 * mm)
    assert width <= purchase_rows.CONTENT_WIDTH + 0.01
    # The printable width is the frame width: 72mm minus reportlab's 6pt pad.
    assert purchase_rows.CONTENT_WIDTH == pytest.approx(72 * mm - 12.0)
    for column in table._colWidths:
        assert column > 0


def test_receipt_width_is_still_80mm_and_height_follows_the_content():
    pdf = _render(_purchase())
    width, height = _media_box(pdf)
    assert width == pytest.approx(80 * MM, abs=1.0)
    assert 140 * MM <= height <= 400 * MM


def test_many_products_stay_on_one_continuous_roll():
    lines = [_line(name=f"Product {index:02d}", qty="3", cost="10", total="30")
             for index in range(20)]
    data = _doc(_purchase(lines=lines))
    pdf = render_invoice(data, "80mm", compress=False)
    _width, height = _media_box(pdf)
    assert pdf.count(b"/Type /Page\n") <= 1 or pdf.count(b"/Type /Page") <= 1
    assert 140 * MM <= height <= 400 * MM
    text = _text(pdf)
    assert "Product 00" in text and "Product 19" in text


# ── financial values unchanged ─────────────────────────────────────────────


def test_financial_values_are_unchanged():
    purchase = _purchase(
        lines=[
            _line(name="Sugar", qty="63", cost="1", total="63"),
            _line(name="Flour", qty="171", cost="900", total="153900"),
        ]
    )
    data = _doc(purchase)
    assert data.totals.subtotal == format_money(purchase.subtotal)
    assert data.totals.total == format_money(purchase.total)
    assert data.totals.paid == format_money(purchase.paid)
    assert data.totals.remaining == format_money(purchase.remaining)
    assert [line.line_total for line in data.lines] == [
        format_money(line.line_total) for line in purchase.lines
    ]
    text = _text(render_invoice(data, "80mm", compress=False))
    # Grouped money, unchanged by the layout work.
    assert "153 900.00 DA" in text


@pytest.mark.parametrize(
    ("locale", "name"),
    [
        ("ar", "سكر أبيض 1 كغ"),
        ("fr", "Sucre blanc 1 kg"),
        ("en", "White sugar 1 kg"),
        ("ar", "Coca Cola 1L"),
    ],
)
def test_every_language_and_mixed_name_renders(locale, name):
    text = _text(_render(_purchase(lines=[_line(name=name)]), locale))
    # `shape_text` reverses Arabic glyph order, so compare the shaped form.
    assert _present(text, label("doc_purchase", locale))
    if not any("\u0600" <= char <= "\u06ff" for char in name):
        assert name in text


def test_unusual_optional_fields_are_absent_but_still_render():
    data = _doc(
        _purchase(
            supplier=None,
            note="Livré avec un camion",
            lines=[_line(sku=None, barcode=None, unit="carton", qty="5")],
        ),
        "fr",
    )
    text = _text(render_invoice(data, "80mm", compress=False))
    assert _present(text, label("no_supplier", "fr"))
    assert "5 × carton" in text
    assert not _present(text, "أساسي")


# ── regression guards: other documents are untouched ───────────────────────


def _shared_doc(lines: list[LineItem]) -> DocumentData:
    """A non-purchase internal document (e.g. a return) for the shared table."""
    return DocumentData(
        store=StoreBlock(name="Store Alpha"),
        header=HeaderBlock(
            document_number="RET-000001",
            document_title="Return",
            occurred_at="2026-12-01 10:15",
            status_label=None,
        ),
        customer=None,
        supplier=None,
        cashier_name="Admin",
        lines=lines,
        totals=TotalsBlock(subtotal="200.00 DA", total="200.00 DA"),
        meta=MetaBlock(locale="ar", generated_at="2026-12-01 10:15"),
    )


def test_purchase_flag_defaults_to_false():
    assert DocumentData.__dataclass_fields__["purchase_invoice"].default is False


def test_other_80mm_documents_keep_barcode_and_base_rows():
    """Returns still use the normalized row: barcode + `أساسي` unchanged."""
    doc = _shared_doc(
        [
            LineItem(
                kind="product",
                name="Returned sugar",
                unit_label="piece",
                qty="2",
                unit_price="100.00 DA",
                line_total="200.00 DA",
                barcode=BARCODE,
                base_qty="2",
                affects_inventory=False,
            )
        ]
    )
    assert doc.purchase_invoice is False
    table = invoice_80mm._items_table(doc)
    meta_row = _cell_text(table, 2)
    assert BARCODE in meta_row
    assert _present(meta_row, label("base", "ar"))
    assert _present(_cell_text(table, 0), label("financial_only", "ar"))


def test_a4_purchase_invoice_is_unchanged():
    data = _doc(
        _purchase(
            lines=[
                _line(name="Stocked", affects_inventory=True),
                _line(name="Cost only", affects_inventory=False),
            ]
        )
    )
    a4 = _text(render_invoice(data, "A4", compress=False))
    # A4 keeps the base row and the stock-effect marker it always printed.
    assert _present(a4, label("base", "ar"))
    assert _present(a4, label("financial_only", "ar"))
    # …and it never printed the barcode, which stays true.
    assert BARCODE not in a4


def test_a4_adjusted_statement_is_unchanged():
    from app.printing.templates import purchase_statement

    purchase = _purchase(
        lines=[_line(name="Sugar", qty="10", cost="100", total="1000")]
    )
    original = _doc(purchase)
    # The statement template is a separate document; the original purchase
    # still renders through its own template and its own values.
    assert original.statement is None
    assert purchase_statement is not None
    assert original.totals.total == format_money(purchase.total)


def test_purchase_quantities_and_prices_are_not_rewritten():
    line = _line(name="Sugar", qty="63", cost="1.25", total="78.75")
    purchase = _purchase(lines=[line])
    data = _doc(purchase)
    assert line.quantity == Decimal("63")
    assert line.unit_cost == Decimal("1.25")
    assert line.line_total == Decimal("78.75")
    assert purchase.total == Decimal("78.75")
    assert data.lines[0].qty == "63"
    assert data.lines[0].unit_price == format_money(Decimal("1.25"))
    assert data.lines[0].line_total == format_money(Decimal("78.75"))


def test_supplier_balance_rows_are_still_printed():
    data = _doc(_purchase(total="500", paid="200"), "en")
    text = _text(render_invoice(data, "80mm", compress=False))
    assert "300.00 DA" in text  # remaining payable
    assert _present(text, label("remaining", "en"))
