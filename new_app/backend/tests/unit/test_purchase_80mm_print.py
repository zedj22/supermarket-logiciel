"""80mm purchase printing: separator RULES + the complete end summary.

Both 80mm purchase documents (original invoice and the adjusted statement
after returns) must print every product separator as a real PDF stroke that
survives the thermal driver's raster step, and must print the full summary
after the last product on the same continuous page.

The separators used to be drawn as a 0.4pt 50%-grey hairline: that is ~1.1
dots at 203 dpi and needs dithering to grey, so the preview showed a line
that the printer dropped.  They are now 1.0pt solid black and are part of
the table drawing (never preview-only).
"""

from __future__ import annotations

from decimal import Decimal

import pymupdf
import pytest

from app.printing.document_data import (
    build_purchase_document,
    build_purchase_statement_document,
)
from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.templates import purchase_rows
from tests.unit.test_purchase_80mm_continuous import (
    STAMP,
    _invoice_pdf,
    _line,
    _many,
    _media,
    _norm,
    _pages,
    _purchase,
    _returned_purchase,
    _statement_pdf,
)

LOCALES = ("ar", "fr", "en")
DOCUMENTS = ("invoice", "statement")


def _pdf(purchase, document: str, locale: str = "ar") -> bytes:
    if document == "invoice":
        return _invoice_pdf(purchase, locale)
    return _statement_pdf(purchase, locale)


def _data(purchase, document: str, locale: str = "ar"):
    build = (build_purchase_document if document == "invoice"
             else build_purchase_statement_document)
    return build(purchase, locale=locale, generated_at=STAMP)


def _page_text(raw: bytes) -> str:
    page = pymupdf.open(stream=raw, filetype="pdf")[0]
    return " ".join(page.get_text().split())


def _rules(raw: bytes) -> list[dict]:
    """Full-width horizontal strokes of the first page, as drawn."""
    page = pymupdf.open(stream=raw, filetype="pdf")[0]
    out = []
    for drawing in page.get_drawings():
        rect = drawing["rect"]
        if rect.width > 150 and rect.height <= 0.8:
            out.append(drawing)
    return out


def _bare(value: str) -> str:
    """`_norm` without brackets: bidi moves `(` to the other side."""
    return _norm(value).replace("(", "").replace(")", "")


def _contains_label(flat: str, text: str) -> bool:
    """Word-order tolerant label check.

    A multi-word Arabic label inside a right-aligned table cell comes back
    with its words reversed (pymupdf split + bidi, pre-existing), so every
    word is checked on its own instead of the whole phrase.
    """
    words = [_bare(word) for word in text.split()]
    return all(word in _bare(flat) for word in words)


def _summary_top(page, locale: str) -> float:
    key = _bare(label("purchase_line_count", locale))
    return next(
        b[1] for b in page.get_text("blocks")
        if b[4].strip() and key in _bare(b[4])
    )


# ── ISSUE 1: every product has a printed separator ─────────────────────────


@pytest.mark.parametrize("document", DOCUMENTS)
@pytest.mark.parametrize("locale", LOCALES)
def test_separator_is_a_solid_black_rule_under_every_product(document, locale):
    purchase = _returned_purchase()
    data = _data(purchase, document, locale)
    raw = render_invoice(data, "80mm", compress=False)
    rules = _rules(raw)
    assert len(rules) >= len(data.lines), "one rule per product at least"
    for drawing in rules:
        assert drawing["type"] in ("s", "f")
        assert drawing.get("color") in ((0.0, 0.0, 0.0), None) or (
            drawing.get("fill") in ((0.0, 0.0, 0.0), None)
        )
        assert drawing.get("width", 1.0) >= 1.0


def test_every_product_has_a_rule_below_its_value_row():
    """Each product block ends with one rule and the count matches exactly."""
    purchase = _returned_purchase()
    for document in DOCUMENTS:
        for locale in LOCALES:
            raw = _pdf(purchase, document, locale)
            page = pymupdf.open(stream=raw, filetype="pdf")[0]
            summary_y = _summary_top(page, locale)
            rules = [d["rect"] for d in _rules(raw) if d["rect"].y0 < summary_y]
            value_rows = [b for b in page.get_text("blocks") if " × " in b[4]]
            assert len(value_rows) == len(purchase.lines)
            # One rule per product above the summary — no rule missing, none
            # extra (the total box lives below the summary).
            assert len(rules) == len(purchase.lines), (document, locale)
            for block in value_rows:
                # In the statement two return rows follow the value row, so
                # the rule sits a little lower than on the invoice.
                below = [r for r in rules
                         if block[3] < r.y0 <= block[3] + 46]
                assert below, f"{document}/{locale}: no rule under {block[4]!r}"
            assert rules[-1].y0 < summary_y


@pytest.mark.parametrize("count", [1, 10, 50, 100])
@pytest.mark.parametrize("document", DOCUMENTS)
def test_long_receipt_keeps_one_rule_per_product_on_one_page(document, count):
    purchase = _many(count)
    raw = _pdf(purchase, document)
    assert _pages(raw) == 1
    rules = _rules(raw)
    # Every product gets its own rule (plus the boxed total edge).
    assert len(rules) >= count
    assert _media(raw)[0][1] > 0


def test_rules_never_cross_text_and_stay_inside_the_page():
    """No overlap with product text, no rule clipped by the 80mm edge."""
    purchase = _returned_purchase()
    for document in DOCUMENTS:
        for locale in LOCALES:
            raw = _pdf(purchase, document, locale)
            page = pymupdf.open(stream=raw, filetype="pdf")[0]
            blocks = [b for b in page.get_text("blocks") if b[4].strip()]
            for drawing in _rules(raw):
                rect = drawing["rect"]
                assert rect.x0 > 4 and rect.x1 < page.rect.width - 4
                for block in blocks:
                    assert not (block[1] < rect.y0 < block[3]), (
                        document, locale, block[4][:30]
                    )


def test_separator_weight_is_printer_friendly():
    # A 203 dpi head prints ~2.8 dots at this weight; 0.4pt grey printed 0.
    assert purchase_rows.SEPARATOR >= 1.0
    assert purchase_rows.SEPARATOR_COLOR == "black"


# ── ISSUE 2: complete summary after the last product ───────────────────────


def test_invoice_summary_prints_every_available_field():
    lines = [
        # one shared unit → the quantity total is printed
        _line("Sugar", qty="10", cost="100"),
        _line("Flour", qty="3", cost="250"),
    ]
    purchase = _purchase(lines, paid="400")
    data = _data(purchase, "invoice", "en")
    raw = render_invoice(data, "80mm", compress=False)
    text = _page_text(raw)
    flat = _norm(text)

    assert _norm("Product lines") in flat
    assert _norm("2") in flat
    assert _norm("Total quantity") in flat
    assert _norm("13 piece") in flat  # 10 + 3, one shared unit

    for value in (
        data.totals.subtotal,
        data.totals.total,
        data.totals.paid,
        data.totals.remaining,
        data.totals.payment_status,
    ):
        assert _norm(value) in flat, value

    # No discount was set → no discount row, no invented zero.
    assert _norm(label("col_invoice_discount", "en")) not in flat
    assert _norm(label("overpayment", "en")) not in flat
    assert raw.count(b"%PDF") == 1


def test_invoice_prints_the_discount_when_one_exists():
    base = _purchase([_line("Sugar", qty="10", cost="100")], paid="0")
    purchase = base.model_copy(update={
        "discount": Decimal("50"),
        "subtotal": base.total,
        "total": base.total - Decimal("50"),
    })
    data = build_purchase_document(purchase, locale="fr", generated_at=STAMP)
    flat = _norm(_page_text(render_invoice(data, "80mm", compress=False)))
    assert _norm(label("col_invoice_discount", "fr")) in flat
    assert _norm("50.00 DA") in flat
    assert _norm("1 000.00 DA") in flat  # subtotal
    assert _norm("950.00 DA") in flat  # discounted total


def test_mixed_units_do_not_print_a_quantity_total():
    purchase = _purchase(
        [_line("Sugar", qty="10", cost="100", unit="piece"),
         _line("Flour", qty="3", cost="250", unit="carton")],
        paid="0",
    )
    data = build_purchase_document(purchase, locale="en", generated_at=STAMP)
    flat = _norm(_page_text(render_invoice(data, "80mm", compress=False)))
    assert _norm("Product lines") in flat
    assert _norm("Total quantity") not in flat


@pytest.mark.parametrize("locale", LOCALES)
def test_statement_prints_the_whole_return_summary(locale):
    purchase = _returned_purchase()
    data = _data(purchase, "statement", locale)
    raw = render_invoice(data, "80mm", compress=False)
    flat = _norm(_page_text(raw))
    st = data.statement
    assert st is not None

    # Goods summary rows.
    assert _norm(label("purchase_line_count", locale)) in flat
    assert _norm(str(len(data.lines))) in flat
    for key in ("col_ret_qty_short", "col_rem_qty_short",
                "col_ret_amount_short", "col_net_line"):
        assert _norm(label(key, locale)) in flat, key

    # Quantity block.
    for value in (st.original_qty, st.returned_qty, st.remaining_qty):
        assert _norm(value) in flat
    for key in ("stmt_original_qty", "stmt_returned_qty", "stmt_remaining_qty",
                "stmt_qty_units_note"):
        assert _contains_label(_bare(flat), label(key, locale)), key

    # Money block: every adjusted figure, exactly as the data has it.
    for key, value in (
        ("total", st.original_total),
        ("amount_paid", st.paid),
        ("stmt_returned_value", st.returned_total),
        ("stmt_net_total", st.net_total),
        ("stmt_applied", st.applied_reduction),
        ("stmt_unapplied", st.unapplied_amount),
        ("stmt_net_remaining", st.net_remaining),
    ):
        assert _contains_label(flat, label(key, locale)), key
        assert _norm(value) in flat, (key, value)

    # Return documents stay listed with number, date and total.
    assert st.returns
    assert _norm(st.returns[0].number) in flat
    assert _norm(st.returns[0].total) in flat


def test_statement_final_payable_is_boxed():
    """The net payable row is framed by two full-width 1pt black rules."""
    raw = _statement_pdf(_returned_purchase(), "en")
    page = pymupdf.open(stream=raw, filetype="pdf")[0]
    label_text = _norm(label("stmt_net_remaining", "en"))
    net_block = next(
        b for b in page.get_text("blocks") if label_text in _norm(b[4])
    )
    rules = _rules(raw)
    assert any(abs(r["rect"].y0 - net_block[1]) < 6 for r in rules), "top"
    assert any(abs(r["rect"].y0 - net_block[3]) < 8 for r in rules), "bottom"
    for drawing in rules:
        assert drawing["width"] >= 1.0
        assert drawing["color"] == (0.0, 0.0, 0.0)


def test_summary_comes_after_the_last_product():
    purchase = _many(10)
    for document in DOCUMENTS:
        for locale in LOCALES:
            raw = _pdf(purchase, document, locale)
            page = pymupdf.open(stream=raw, filetype="pdf")[0]
            texts = [(_norm(b[4]), b[1], b[3]) for b in page.get_text("blocks")
                     if b[4].strip()]
            family_y = min(y for text, y, _ in texts if "R0010" in text)
            summary_y = _summary_top(page, locale)
            footer_y = max(y for text, _, y in texts
                           if text == _norm("Supermarket Pro"))
            assert family_y < summary_y < footer_y
            # Nothing of the summary is on an earlier line, and the last
            # product rule is above it.
            assert all(y < summary_y for text, y, _ in texts
                       if "R0010" in text)


def test_summary_does_not_duplicate_values():
    purchase = _purchase([_line("Sugar", qty="10", cost="100")], paid="1000")
    data = build_purchase_document(purchase, locale="en", generated_at=STAMP)
    page = pymupdf.open(stream=render_invoice(data, "80mm", compress=False),
                        filetype="pdf")[0]
    blocks = [_norm(b[4]) for b in page.get_text("blocks") if b[4].strip()]
    # `Total quantity` also starts with `Total` — exclude it explicitly.
    qty = _norm(label("purchase_total_qty", "en"))
    for key in ("subtotal", "total", "amount_paid", "remaining",
                "purchase_line_count"):
        name = _norm(label(key, "en"))
        hits = [b for b in blocks if b.startswith(name) and not b.startswith(qty)]
        assert len(hits) == 1, (name, hits)
    # The totals are printed once each: no repeated amount rows.
    for value in (data.totals.subtotal, data.totals.total, data.totals.paid,
                  data.totals.remaining):
        assert blocks.count(_norm(label("total", "en")) + _norm(value)) <= 1
    assert _page_text(render_invoice(data, "80mm", compress=False)).count(
        label("overpayment", "en")) == 0
