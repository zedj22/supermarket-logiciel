"""A4 purchase invoice — the `#` column.

The column was 6mm wide, i.e. 11pt of usable width after the 3pt cell
padding.  `10` at 9.5pt is ~11.2pt wide, so ReportLab split it into `1` and
`0` on two lines: a row showed a stray `0` under its neighbour's number,
and every number from 10 up was broken vertically.

These tests read the drawn PDF: the numbers must be `1..n`, each as ONE
word on ONE line, in the `#` column, for 1 / 9 / 10 / 99 / 100 / 999 rows.
"""

from __future__ import annotations

import unicodedata

import pymupdf
import pytest
from reportlab.lib.units import mm
from reportlab.pdfbase.pdfmetrics import stringWidth

from app.printing.document_data import build_purchase_document
from app.printing.render import render_invoice
from app.printing.templates import invoice_a4
from tests.unit.test_purchase_80mm_continuous import STAMP, _many

#: Same 15mm side margin `render.render_invoice` gives the A4 page.
MARGIN = 15 * mm

COUNTS = (1, 9, 10, 99, 100, 999)


def _pdf(count: int, locale: str = "ar") -> bytes:
    data = build_purchase_document(_many(count), locale=locale,
                                   generated_at=STAMP)
    return render_invoice(data, "A4", compress=False)


def _column_centre(page, rtl: bool) -> float:
    """Centre of the `#` column: first column at the left, last for RTL.

    The cell is located from the page geometry instead of the header text:
    in Arabic the `#` is glued to the Arabic product header (`المنتج#`) and
    comes back as one word.
    """
    half = invoice_a4.PURCHASE_COL_WIDTHS[0] / 2
    if rtl:
        return page.rect.width - MARGIN - half
    return MARGIN + half


def _purchase_numbers(raw: bytes, *, rtl: bool) -> list[list[tuple[float, str, float]]]:
    """Per page: `(y, text, line_height)` of every number in the `#` column."""
    doc = pymupdf.open(stream=raw, filetype="pdf")
    pages: list[list[tuple[float, str, float]]] = []
    for page in doc:
        centre = _column_centre(page, rtl)
        rows: list[tuple[float, str, float]] = []
        for x0, y0, x1, y1, text in (w[:5] for w in page.get_text("words")):
            if not text.isdigit():
                continue
            if abs((x0 + x1) / 2 - centre) <= 6:
                rows.append((y0, text, y1 - y0))
        pages.append(rows)
    return pages


def _flat(pages: list[list[tuple[float, str, float]]]) -> list[str]:
    return [text for rows in pages for _y, text, _h in rows]


@pytest.mark.parametrize("locale", ["ar", "fr", "en"])
def test_numbers_start_at_one_and_step_by_one(locale):
    pages = _purchase_numbers(_pdf(10, locale), rtl=locale == "ar")
    assert _flat(pages) == [str(i) for i in range(1, 11)]


@pytest.mark.parametrize("count", COUNTS)
def test_every_line_is_numbered_once_in_order(count):
    pages = _purchase_numbers(_pdf(count), rtl=True)
    assert _flat(pages) == [str(i) for i in range(1, count + 1)]
    # Inside a page the numbers run top to bottom: none jumped a row.
    for rows in pages:
        ys = [y for y, _t, _h in rows]
        assert ys == sorted(ys)


@pytest.mark.parametrize("count", COUNTS)
def test_no_number_is_zero_and_none_wraps(count):
    pages = _purchase_numbers(_pdf(count), rtl=True)
    texts = _flat(pages)
    assert "0" not in texts
    # A wrapped `10` is drawn as two words on two baselines; every number
    # here is one word on one line.
    for rows in pages:
        for _y, text, height in rows:
            assert height < 16, f"{text} occupies {height:.1f}pt (wrapped?)"
    if count >= 10:
        assert "10" in texts and "1" in texts


def test_three_digit_numbers_fit_the_column():
    width = invoice_a4.PURCHASE_COL_WIDTHS[0]
    usable = width - 2 * 3  # 3pt LEFTPADDING/RIGHTPADDING of the cell
    needed = stringWidth("999", "IBMPlexSansArabic", 9.5)
    assert needed <= usable, f"{needed:.1f}pt needed, {usable:.1f}pt usable"
    texts = _flat(_purchase_numbers(_pdf(999), rtl=True))
    assert "100" in texts and "999" in texts
    assert len(texts) == 999


def test_numbers_are_centred_in_their_cell():
    """Every number sits within 1pt of the cell centre (1- and 2-digit)."""
    for locale, rtl in (("ar", True), ("en", False)):
        doc = pymupdf.open(stream=_pdf(12, locale), filetype="pdf")
        texts = [
            w[4] for page in doc for w in page.get_text("words")
            if w[4].isdigit()
            and abs((w[0] + w[2]) / 2 - _column_centre(page, rtl)) <= 1.0
        ]
        assert len(texts) == 12, locale
        assert set(texts) == {str(i) for i in range(1, 13)}


def test_widths_are_purchase_only_and_keep_the_180mm_body():
    # Scope guard: the sale/return A4 invoices keep their old geometry.
    assert invoice_a4.COL_WIDTHS[0] == pytest.approx(6 * mm)
    assert invoice_a4.CUSTOMER_COL_WIDTHS[0] == pytest.approx(6 * mm)
    assert sum(invoice_a4.PURCHASE_COL_WIDTHS) == pytest.approx(180 * mm)
    assert sum(invoice_a4.COL_WIDTHS) == pytest.approx(180 * mm)
    assert invoice_a4.PURCHASE_COL_WIDTHS[0] == pytest.approx(10 * mm)
    # The product name keeps a readable column.
    assert invoice_a4.PURCHASE_COL_WIDTHS[1] == pytest.approx(48 * mm)
