"""80mm purchase statements + one continuous roll page (both purchase docs).

Two behaviours are pinned here:

1. The adjusted purchase statement (``document_type="purchase_statement"``
   on 80mm) prints the SAME product block as the redesigned purchase
   receipt — bold name, ``qty × unit`` | unit price | line total — with no
   barcode, no ``أساسي`` base row and no ``بدون تأثير على المخزون`` marker.
   Its per-line return facts and every adjusted total stay on the paper.

2. Both 80mm purchase documents are ONE continuous roll page: 1, 10, 50 and
   100 products all land on a single page whose height is measured from the
   real story, with the totals and footer after the last product.

A4 purchase / A4 statement / 80mm POS receipt / 80mm purchase return keep
their own layouts and their capped roll segment.
"""

from __future__ import annotations

import sys
import unicodedata
import uuid
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

import pymupdf
import pytest
from reportlab.lib.units import mm
from reportlab.platypus import Paragraph

from app.printing.document_data import (
    DocumentData,
    HeaderBlock,
    LineItem,
    MetaBlock,
    ReceiptSummary,
    StoreBlock,
    TotalsBlock,
    build_purchase_document,
    build_purchase_statement_document,
)
from app.printing.fonts import FONT_BOLD, register_fonts
from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.templates import invoice_80mm, purchase_rows, purchase_statement
from app.schemas.purchase import (
    PurchaseLineResponse,
    PurchaseResponse,
    PurchaseReturnResponse,
)

register_fonts()

MM = 72.0 / 25.4
LOCALES = ("ar", "fr", "en")
BARCODE = "2075519026139"
STAMP = datetime(2026, 12, 14, 10, 15, tzinfo=timezone.utc)


# ── payload builders ───────────────────────────────────────────────────────


def _line(
    name: str = "Sugar 1kg",
    *,
    qty: str = "10",
    cost: str = "100",
    returned: str = "0",
    unit: str = "piece",
    affects_inventory: bool = True,
) -> PurchaseLineResponse:
    line_total = Decimal(qty) * Decimal(cost)
    returned_amount = Decimal(returned) * Decimal(cost)
    return PurchaseLineResponse(
        id=uuid.uuid4(),
        product_id=uuid.uuid4(),
        product_name=name,
        product_sku="SUG-1",
        product_barcode=BARCODE,
        product_unit=unit,
        quantity=Decimal(qty),
        unit_cost=Decimal(cost),
        line_total=line_total,
        original_line_total=line_total,
        base_qty_equivalent=Decimal(qty),
        affects_inventory=affects_inventory,
        returned_quantity=Decimal(returned),
        remaining_returnable_quantity=Decimal(qty) - Decimal(returned),
        returned_line_amount=returned_amount,
        net_line_total=line_total - returned_amount,
    )


def _return_doc() -> PurchaseReturnResponse:
    return PurchaseReturnResponse(
        id=uuid.uuid4(),
        return_number="RET-20261214-120000-001-abcd",
        purchase_id=uuid.uuid4(),
        invoice_number="PUR-20261214-101500-001-abcd",
        supplier_name="SARL Alimentation El Baraka",
        subtotal=Decimal("200"),
        total=Decimal("200"),
        payable_reduction=Decimal("200"),
        return_date=datetime(2026, 12, 14, 12, 0, tzinfo=timezone.utc),
    )


def _purchase(
    lines: list[PurchaseLineResponse],
    *,
    paid: str = "0",
    returned: str = "0",
    returns: list[PurchaseReturnResponse] | None = None,
) -> PurchaseResponse:
    total = sum((line.line_total for line in lines), Decimal("0"))
    returned_total = Decimal(returned)
    paid_amount = Decimal(paid)
    net_total = total - returned_total
    applied = min(returned_total, max(total - paid_amount, Decimal("0")))
    return PurchaseResponse(
        id=uuid.uuid4(),
        invoice_number="PUR-20261214-101500-001-abcd",
        status="received",
        supplier_id=uuid.uuid4(),
        supplier_name="SARL Alimentation El Baraka",
        subtotal=total,
        discount=Decimal("0"),
        total=total,
        paid=paid_amount,
        remaining=max(total - paid_amount, Decimal("0")),
        purchase_date=STAMP,
        note="Livraison camion",
        lines=lines,
        returned_total=returned_total,
        net_total=net_total,
        original_quantity_total=sum((ln.quantity for ln in lines), Decimal("0")),
        returned_quantity_total=sum(
            (ln.returned_quantity for ln in lines), Decimal("0")
        ),
        remaining_quantity_total=sum(
            (ln.remaining_returnable_quantity for ln in lines), Decimal("0")
        ),
        applied_payable_reduction=applied,
        unapplied_return_amount=returned_total - applied,
        net_remaining=max(net_total - paid_amount, Decimal("0")),
        returns=returns or [],
    )


def _returned_purchase() -> PurchaseResponse:
    lines = [
        _line("سكر أبيض 1 كغ", qty="10", cost="100", returned="2"),
        _line("Farine extra 5 kg", qty="4", cost="250", unit="bag"),
        _line("Cost only carton", qty="1", cost="600", unit="carton",
              affects_inventory=False),
    ]
    return _purchase(lines, paid="400", returned="200", returns=[_return_doc()])


_NAMES = (
    "سكر أبيض ناعم منقول من مخزن الشركة الرئيسية 1 كغ",
    "Eau minérale naturelle Ifri 1.5L pack de six bouteilles",
    "White sugar سكر أبيض 1 kg",
    "Farine extra fine couscous moyen 2kg",
)


def _many(count: int) -> PurchaseResponse:
    """A long purchase: long Arabic / French / mixed names, big numbers.

    Each name carries a unique ASCII token (``R0007``) so a test can count
    how many times that product reached the page.
    """
    lines = [
        _line(
            f"{_NAMES[index % len(_NAMES)]} R{index + 1:04d}",
            qty=str(1 + index),
            cost=str(100 + index * 37),
            unit="piece" if index % 2 == 0 else "carton",
        )
        for index in range(count)
    ]
    return _purchase(lines, paid="1000")


def _statement_pdf(purchase: PurchaseResponse, locale: str = "ar") -> bytes:
    data = build_purchase_statement_document(purchase, locale=locale,
                                             generated_at=STAMP)
    return render_invoice(data, "80mm", compress=False)


def _invoice_pdf(purchase: PurchaseResponse, locale: str = "ar") -> bytes:
    data = build_purchase_document(purchase, locale=locale, generated_at=STAMP)
    return render_invoice(data, "80mm", compress=False)


# ── PDF readers ────────────────────────────────────────────────────────────


def _document(raw: bytes) -> pymupdf.Document:
    return pymupdf.open(stream=raw, filetype="pdf")


def _pages(raw: bytes) -> int:
    return len(_document(raw))


def _media(raw: bytes) -> list[tuple[float, float]]:
    return [(page.rect.width, page.rect.height) for page in _document(raw)]


def _blocks(raw: bytes) -> list[tuple[str, float]]:
    """(normalized block text, y) in visual order, every page."""
    out: list[tuple[str, float]] = []
    for page in _document(raw):
        for block in page.get_text("blocks"):
            text = " ".join(block[4].split())
            if text:
                out.append((text, float(block[1])))
    return out


def _text(raw: bytes) -> str:
    return " | ".join(text for text, _y in _blocks(raw))


_DIACRITICS = dict.fromkeys(range(0x064B, 0x0653), None)


def _norm(value: str) -> str:
    """Comparison form: base letters, no spaces, no Arabic diacritics.

    Arabic is drawn with presentation forms (U+FE70…), so NFKC maps the
    extracted glyphs back to their letters; the reshaper also drops the
    short vowels, so a label like `تُجمع` comes back as `تجمع`.  A wrapped
    paragraph is split into several PDF blocks, so the block separators are
    dropped too.
    """
    text = unicodedata.normalize("NFKC", value).translate(_DIACRITICS)
    return "".join(text.split()).replace("|", "")


def _flat(raw: bytes) -> str:
    return _norm(_text(raw))


def _absent(flat: str, value: str) -> bool:
    return _norm(value) not in flat


def _glyph_blocks(raw: bytes) -> list[tuple[str, str]]:
    """(font, drawn text) per content-stream block — used for bold checks."""
    scripts = Path(__file__).resolve().parents[2] / "scripts"
    if str(scripts) not in sys.path:
        sys.path.insert(0, str(scripts))
    import g7_spike

    return [(font, " ".join(t.split()))
            for font, t in g7_spike.extract_text_blocks(raw)]


# ── ISSUE 1: the adjusted statement uses the purchase rows ─────────────────


@pytest.mark.parametrize("locale", LOCALES)
def test_statement_prints_the_purchase_rows(locale):
    data = build_purchase_statement_document(
        _returned_purchase(), locale=locale, generated_at=STAMP
    )
    table = purchase_rows.purchase_items_table(
        data,
        extra_rows=lambda line: purchase_statement._return_rows(
            line, rtl=data.rtl, locale=locale
        ),
    )
    assert table is not None
    #: The name row is a nested (number | name) table now.
    row_cells = table._cellvalues[0][0]._cellvalues[0]
    name_cell = row_cells[0] if data.rtl else row_cells[-1]
    assert isinstance(name_cell, Paragraph)
    assert name_cell.style.fontName == FONT_BOLD
    value_row = [cell for cell in table._cellvalues[1]
                 if isinstance(cell, Paragraph)]
    assert len(value_row) == 3
    assert any("×" in cell.text for cell in value_row)
    # Never wider than the printable frame.
    assert table.wrap(purchase_rows.CONTENT_WIDTH, 400 * mm)[0] <= (
        purchase_rows.CONTENT_WIDTH + 0.01
    )


@pytest.mark.parametrize("locale", LOCALES)
def test_statement_has_no_barcode_base_or_stock_marker(locale):
    flat = _flat(_statement_pdf(_returned_purchase(), locale))
    assert BARCODE not in flat
    for gone in (
        label("barcode", locale),
        "أساسي",
        label("base", locale),
        label("financial_only", locale),
        "بدون تأثير على المخزون",
    ):
        assert _absent(flat, gone), gone
    assert "[" not in flat


def test_statement_names_are_bold_on_the_page():
    blocks = _glyph_blocks(_statement_pdf(_returned_purchase(), "en"))
    hits = [font for font, text in blocks if text == "Farine extra 5 kg"]
    assert hits and all("Bold" in font for font in hits)


def test_statement_quantity_and_unit_share_one_line():
    raw = _statement_pdf(_returned_purchase(), "en")
    blocks = [text for text, _y in _blocks(raw)]
    joined = " | ".join(blocks)
    assert "10 × piece" in joined
    assert "4 × bag" in joined
    # The unit is never printed on its own line.
    assert "piece" not in blocks
    assert "bag" not in blocks


def test_statement_keeps_return_and_adjusted_figures():
    purchase = _returned_purchase()
    data = build_purchase_statement_document(purchase, locale="en",
                                             generated_at=STAMP)
    flat = _flat(render_invoice(data, "80mm", compress=False))
    st = data.statement
    assert st is not None
    # Line-level return facts.
    assert data.lines[0].returned_qty == "2"
    assert data.lines[0].remaining_qty == "8"
    for expected in ("Ret.:2", "Rem.:8", "Net:800.00DA", "100.00DA"):
        assert expected.replace(" ", "") in flat, expected
    # Document-level adjusted figures.
    for value in (
        st.original_total,
        st.paid,
        st.returned_total,
        st.net_total,
        st.applied_reduction,
        st.unapplied_amount,
        st.net_remaining,
        st.original_qty,
        st.returned_qty,
        st.remaining_qty,
    ):
        assert value and _norm(value) in flat, value
    # Original purchase reference + the confirmed return document.
    assert "PUR-20261214-101500-001-abcd" in flat
    assert st.returns and _norm(st.returns[0].number) in flat
    assert _norm(st.returns[0].total) in flat


# ── ISSUE 2: one continuous roll page ──────────────────────────────────────


@pytest.mark.parametrize("count", [1, 10, 50, 100])
@pytest.mark.parametrize("document", ["invoice", "statement"])
def test_long_purchase_is_one_continuous_page(document, count):
    purchase = _many(count)
    raw = (_invoice_pdf(purchase) if document == "invoice"
           else _statement_pdf(purchase))
    assert _pages(raw) == 1, f"{document} with {count} products must be 1 page"
    media = _media(raw)
    assert len(media) == 1
    width, height = media[0]
    assert width == pytest.approx(80 * MM, abs=0.5)
    assert height >= 140 * MM - 1
    if count > 1:
        assert height > 140 * MM + 5 * mm


@pytest.mark.parametrize("count", [10, 50, 100])
def test_every_product_is_on_the_page_exactly_once(count):
    purchase = _many(count)
    for document in ("invoice", "statement"):
        raw = (_invoice_pdf(purchase) if document == "invoice"
               else _statement_pdf(purchase))
        text = _text(raw)
        for index in range(count):
            token = f"R{index + 1:04d}"
            assert text.count(token) == 1, f"{document}: {token}"
        # Every name template reached the page.  A long name is split over
        # two visual lines by reportlab, so the check is on each name's
        # opening words (an exact full-string match is impossible there).
        flat = _norm(text)
        for name in _NAMES:
            head = "".join(name.split()[:3])
            assert _norm(head) in flat, head
        assert _norm("الشركة الرئيسية") in flat  # tail of the long Arabic name


def test_totals_and_footer_follow_the_last_product():
    purchase = _many(50)
    for document in ("invoice", "statement"):
        raw = (_invoice_pdf(purchase) if document == "invoice"
               else _statement_pdf(purchase))
        blocks = _blocks(raw)
        normalized = [_norm(text) for text, _y in blocks]
        i_first = next(i for i, t in enumerate(normalized) if "R0001" in t)
        i_last = next(i for i, t in enumerate(normalized) if "R0050" in t)
        total_label = _norm(label("total", "ar"))
        i_total = max(
            i for i, t in enumerate(normalized) if total_label in t
        )
        # Reading order (PDF blocks come top-to-bottom): first product →
        # last product → totals → footer.
        assert i_first < i_last < i_total
        assert normalized[-1] == _norm("Supermarket Pro")
        # Nothing was clipped at the bottom: the lowest block sits inside
        # the 80mm page.
        _width, height = _media(raw)[0]
        assert blocks[-1][1] < height - 5


def test_measured_height_matches_the_page():
    purchase = _many(50)
    data = build_purchase_document(purchase, locale="ar", generated_at=STAMP)
    measured = invoice_80mm.estimate_height(data)
    _width, height = _media(render_invoice(data, "80mm", compress=False))[0]
    assert height == pytest.approx(measured, abs=1.0)
    assert measured > 400 * mm, "50 products must exceed the old 400mm cap"


def test_statement_height_is_measured_not_budgeted():
    statement = build_purchase_statement_document(
        _many(50), locale="ar", generated_at=STAMP
    )
    measured = purchase_statement.estimate_height(statement)
    assert measured == pytest.approx(
        purchase_rows.measured_height(
            purchase_statement.build_thermal_flowables(statement)
        )
    )
    assert measured > 400 * mm


def test_purchase_page_height_is_monotonic_in_the_line_count():
    heights = [_media(_invoice_pdf(_many(count)))[0][1]
               for count in (1, 10, 50, 100)]
    assert heights == sorted(heights)
    assert heights[-1] > heights[0]


# ── regression: other documents keep their own layouts ─────────────────────


def test_a4_purchase_and_statement_are_unchanged():
    purchase = _returned_purchase()
    a4_invoice = render_invoice(
        build_purchase_document(purchase, locale="ar", generated_at=STAMP),
        "A4", compress=False,
    )
    a4_statement = render_invoice(
        build_purchase_statement_document(purchase, locale="ar",
                                          generated_at=STAMP),
        "A4", compress=False,
    )
    flat_invoice = _flat(a4_invoice)
    flat_statement = _flat(a4_statement)
    # A4 keeps the base label on the invoice and the 10-column header here.
    assert _norm(label("base", "ar")) in flat_invoice
    for label_key in ("col_orig_qty_short", "col_ret_qty_short",
                      "col_net_line"):
        assert _norm(label(label_key, "ar")) in flat_statement, label_key
    for raw in (a4_invoice, a4_statement):
        media = _media(raw)
        assert len(media) == 1
        assert media[0][0] == pytest.approx(210 * MM, abs=0.5)
        assert media[0][1] == pytest.approx(297 * MM, abs=0.5)


def _shared_doc(locale: str, count: int = 3) -> DocumentData:
    return DocumentData(
        store=StoreBlock(name="Store Alpha", phone="0550", footer="Merci"),
        header=HeaderBlock(
            document_number="RET-000001",
            document_title="Return",
            occurred_at="2026-12-14 10:15",
            status_label=None,
        ),
        customer=None,
        supplier=None,
        cashier_name="Admin",
        lines=[
            LineItem(
                kind="product",
                name=f"Returned item {index}",
                unit_label="piece",
                qty="2",
                unit_price="100.00 DA",
                line_total="200.00 DA",
                barcode=BARCODE,
                base_qty="2",
                affects_inventory=False,
            )
            for index in range(count)
        ],
        totals=TotalsBlock(subtotal="200.00 DA", total="200.00 DA"),
        meta=MetaBlock(locale=locale, generated_at="2026-12-14 10:15"),
    )


def test_return_80mm_keeps_barcode_base_and_capped_segment():
    doc = _shared_doc("ar")
    flat = _flat(render_invoice(doc, "80mm", compress=False))
    assert BARCODE in flat
    assert _norm(label("base", "ar")) in flat
    assert _norm(label("financial_only", "ar")) in flat
    # A long return document still uses the old 400mm segment.
    long_doc = _shared_doc("ar", count=60)
    assert invoice_80mm.estimate_height(long_doc) <= 400 * mm


def test_pos_80mm_receipt_still_uses_its_own_template():
    sale = DocumentData(
        store=StoreBlock(name="Store Alpha", phone="0550", footer="Merci"),
        header=HeaderBlock(
            document_number="SALE-0001",
            document_title="Receipt",
            occurred_at="2026-12-14 10:15",
            status_label=None,
        ),
        customer=None,
        supplier=None,
        cashier_name="Admin",
        lines=[
            LineItem(kind="product", name="Coca Cola 1L", unit_label="piece",
                     qty="2", unit_price="160.00 DA", line_total="320.00 DA",
                     base_qty="24"),
        ],
        totals=TotalsBlock(subtotal="320.00 DA", total="320.00 DA",
                           paid="500.00 DA", change="180.00 DA"),
        meta=MetaBlock(locale="fr", generated_at="2026-12-14 10:15"),
        receipt=ReceiptSummary(stamp="10:15:00  14/12/2026", cashier="Admin",
                               article_count=1, total_qty="2", qty_unit="pcs"),
    )
    text = _text(render_invoice(sale, "80mm", compress=False))
    assert "Désignation" in text  # the receipt's own 4-column layout
    _width, height = _media(render_invoice(sale, "80mm", compress=False))[0]
    assert height <= 400 * MM + 1


def test_purchase_financial_values_are_not_rewritten():
    purchase = _returned_purchase()
    before = (
        purchase.total,
        purchase.returned_total,
        purchase.net_total,
        purchase.applied_payable_reduction,
        purchase.unapplied_return_amount,
        purchase.net_remaining,
        [line.line_total for line in purchase.lines],
        [line.returned_quantity for line in purchase.lines],
    )
    build_purchase_document(purchase, locale="ar", generated_at=STAMP)
    build_purchase_statement_document(purchase, locale="ar", generated_at=STAMP)
    after = (
        purchase.total,
        purchase.returned_total,
        purchase.net_total,
        purchase.applied_payable_reduction,
        purchase.unapplied_return_amount,
        purchase.net_remaining,
        [line.line_total for line in purchase.lines],
        [line.returned_quantity for line in purchase.lines],
    )
    assert before == after
