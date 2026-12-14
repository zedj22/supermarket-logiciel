"""80mm purchase documents: line numbering + the totals at the BOTTOM.

Two guarantees are checked against the real PDF, never against a helper:

* every product row starts with `1.`, `2.`, `3.` … in document order, in its
  own cell so a wrapped name never runs under the number;
* the financial summary follows the last product on the SAME page, above the
  footer — when the measured page height is too short, the renderer grows the
  page instead of moving the totals to page 2 (where the preview would look
  like it stops after the last product).
"""

from __future__ import annotations

import pymupdf
import pytest
from reportlab.lib.units import mm

from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.templates import invoice_80mm, purchase_statement
from tests.unit.test_purchase_80mm_continuous import (
    STAMP,
    _invoice_pdf,
    _line,
    _many,
    _norm,
    _pages,
    _purchase,
    _returned_purchase,
    _statement_pdf,
)

from app.printing.document_data import (
    build_purchase_document,
    build_purchase_statement_document,
)

LOCALES = ("ar", "fr", "en")
DOCUMENTS = ("invoice", "statement")
COUNTS = (1, 10, 50, 100)


def _pdf(purchase, document: str, locale: str = "ar") -> bytes:
    if document == "invoice":
        return _invoice_pdf(purchase, locale)
    return _statement_pdf(purchase, locale)


def _data(purchase, document: str, locale: str = "ar"):
    build = (build_purchase_document if document == "invoice"
             else build_purchase_statement_document)
    return build(purchase, locale=locale, generated_at=STAMP)


def _numbers(raw: bytes) -> list[tuple[float, str]]:
    """`(y, text)` for every `<int>.` token, top to bottom."""
    page = pymupdf.open(stream=raw, filetype="pdf")[0]
    out = []
    for word in page.get_text("words"):
        x0, y0, x1, y1, text = word[:5]
        if text.endswith(".") and text[:-1].isdigit():
            out.append((y0, text))
    return sorted(out)


# ── numbering ───────────────────────────────────────────────────────────────


@pytest.mark.parametrize("document", DOCUMENTS)
@pytest.mark.parametrize("locale", LOCALES)
def test_numbers_start_at_one_and_are_sequential(document, locale):
    purchase = _purchase(
        [_line("Sugar", qty="10", cost="100"),
         _line("Flour", qty="4", cost="250"),
         _line("Salt", qty="1", cost="600")],
        paid="0",
    )
    tokens = _numbers(_pdf(purchase, document, locale))
    assert [text for _y, text in tokens] == ["1.", "2.", "3."]


@pytest.mark.parametrize("document", DOCUMENTS)
@pytest.mark.parametrize("count", COUNTS)
def test_numbering_reaches_the_last_product(document, count):
    purchase = _many(count)
    raw = _pdf(purchase, document)
    tokens = _numbers(raw)
    expected = [f"{i}." for i in range(1, count + 1)]
    assert [text for _y, text in tokens] == expected
    # Top to bottom: the y grows with the number, so the order is preserved.
    ys = [y for y, _text in tokens]
    assert ys == sorted(ys)
    assert len(set(ys)) == count


def test_same_product_twice_gets_two_numbers():
    purchase = _purchase(
        [_line("Sugar", qty="10", cost="100"),
         _line("Sugar", qty="2", cost="100")],
        paid="0",
    )
    raw = _pdf(purchase, "invoice", "en")
    text = pymupdf.open(stream=raw, filetype="pdf")[0].get_text()
    assert "1. Sugar" in " ".join(text.split()) or (
        "1." in text and "2." in text
    )
    assert [t for _y, t in _numbers(raw)] == ["1.", "2."]


def test_long_name_wraps_beside_the_number():
    long_name = "Extra fine couscous moyen 2kg premium selection " * 2
    purchase = _purchase([_line(long_name, qty="5", cost="250")], paid="0")
    for locale in ("en", "fr"):
        page = pymupdf.open(stream=_pdf(purchase, "invoice", locale),
                            filetype="pdf")[0]
        words = page.get_text("words")
        number = next(w for w in words if w[4] == "1.")
        value = next(w for w in words if w[4] == "×")
        # Every word of the wrapped name block sits above the value row.
        name_words = [w for w in words
                      if w[1] >= number[1] - 1 and w[3] <= value[1] + 1
                      and w[4] != number[4]]
        assert len(name_words) > 4, "the name must occupy several lines"
        for word in name_words:
            assert word[0] >= number[2] - 0.5, "text must not cross the number"
        # Each name line starts at the same left edge (aligned beside the
        # number), so a wrapped name never slides under it.
        starts = {}
        for word in name_words:
            starts.setdefault(round(word[1]), []).append(word[0])
        edges = [min(xs) for xs in starts.values()]
        assert len(edges) >= 2, "the name must wrap"
        assert max(edges) - min(edges) < 1.0


def test_arabic_number_is_on_the_right_edge():
    purchase = _purchase([_line("Sugar", qty="10", cost="100")], paid="0")
    page = pymupdf.open(stream=_pdf(purchase, "invoice", "ar"),
                        filetype="pdf")[0]
    number = next(w for w in page.get_text("words") if w[4] == "1.")
    # RTL: the number hugs the right margin of the 80mm content box.
    assert number[2] > page.rect.width - 40


# ── summary at the bottom ───────────────────────────────────────────────────


@pytest.mark.parametrize("document", DOCUMENTS)
@pytest.mark.parametrize("count", COUNTS)
def test_summary_is_on_the_only_page_after_the_last_number(document, count):
    purchase = _many(count)
    data = _data(purchase, document)
    raw = render_invoice(data, "80mm", compress=False)
    assert _pages(raw) == 1
    page = pymupdf.open(stream=raw, filetype="pdf")[0]
    assert abs(page.rect.width / mm - 80.0) < 0.1
    assert page.rect.height / mm >= 140.0

    flat = _norm(page.get_text())
    last_number = _numbers(raw)[-1][0]
    total = (data.statement.original_total if data.statement is not None
             else data.totals.total)
    total_block = next(
        b for b in page.get_text("blocks") if _norm(total) in _norm(b[4])
    )
    footer = next(
        b for b in page.get_text("blocks") if _norm(b[4]) == _norm("Supermarket Pro")
        and b[1] > last_number
    )
    assert last_number < total_block[1] < footer[1]
    assert _norm(label("total", "ar")) in flat or _norm(str(data.totals.total)) in flat


@pytest.mark.parametrize("document", DOCUMENTS)
def test_undersized_page_is_grown_until_the_summary_fits(document, monkeypatch):
    """A too-small estimate must never move the totals to a second page."""
    purchase = _many(30)
    if document == "invoice":
        monkeypatch.setattr(
            invoice_80mm, "estimate_height", lambda data: 60 * mm
        )
    else:
        monkeypatch.setattr(
            purchase_statement, "estimate_height", lambda data: 60 * mm
        )
    data = _data(purchase, document, "en")
    raw = render_invoice(data, "80mm", compress=False)
    assert _pages(raw) == 1
    text = _norm(pymupdf.open(stream=raw, filetype="pdf")[0].get_text())
    assert _norm("31.") not in text  # only 30 products here
    assert _norm("30.") in text, "last numbered product missing"
    assert _norm(data.totals.total) in text or _norm(
        data.statement.net_remaining
    ) in text
    assert _norm("Supermarket Pro") in text
