"""Product catalogue → A4 PDF (Products → Export PDF).

Reuses the Phase 15 report-table renderer and the bundled IBM Plex Sans
Arabic fonts, so this PDF has the same page geometry, repeated table
header on every page, ``store · page N / M`` footer and Arabic shaping as
every other printed report. The module only maps product rows to the
already-localized table contract:

    row number | barcode | product name | category |
    purchase price | selling price | available stock

Money uses the shared ``format_money`` helper (space-grouped thousands,
two decimals, ``DA`` suffix) and quantities the shared ``format_qty``
helper. Missing optional fields are rendered explicitly instead of
leaving a hole: no barcode → ``-``, no category → the localized
"Uncategorized" label. Long names wrap inside the name column.
"""

from __future__ import annotations

from collections.abc import Sequence
from datetime import datetime, timezone

from app.core.config import settings
from app.models.catalog import Product
from app.printing.labels import is_rtl, label
from app.printing.render import render_report_pdf
from app.printing.templates.report_table import ReportTableBlock, ReportTableInput
from app.printing.text import contains_arabic, format_money, format_qty

#: Column ratios for the seven catalogue columns. They sum to 1.0 and
#: keep the barcode and the two money columns readable on A4 portrait
#: while giving the product name the most room to wrap.
COLUMN_RATIOS = (0.05, 0.15, 0.23, 0.14, 0.13, 0.14, 0.16)

MISSING_BARCODE = "-"
_BIDI_SEPARATORS = " —–-"


def readable_name(name: str, locale: str) -> str:
    """Split a mixed Arabic/Latin name into one line per script.

    A cell like "Huile Elio 5L — زيت المائدة" is one bidi paragraph: when
    it wraps, the embedded script run moves across the other script's
    lines. An explicit newline becomes one Paragraph per line in the
    table cell, so each script wraps correctly on its own. The Arabic
    segment leads in Arabic documents; the Latin segment leads in French
    and English. Pure-Arabic and pure-Latin names are unchanged.
    """
    if not contains_arabic(name):
        return name
    words = name.split()
    flags = [contains_arabic(word) for word in words]
    if not any(flags) or all(flags):
        return name
    first = flags.index(True)
    last = len(flags) - 1 - flags[::-1].index(True)
    arabic = " ".join(words[first : last + 1]).strip(_BIDI_SEPARATORS)
    latin = " ".join(words[:first] + words[last + 1 :]).strip(_BIDI_SEPARATORS)
    if not arabic or not latin:
        return name
    # An explicit newline becomes two Paragraphs in one table cell (see
    # report_table._block_table): each script block wraps on its own, so
    # the bidi algorithm never moves one script across the other's lines.
    return f"{arabic}\n{latin}" if locale == "ar" else f"{latin}\n{arabic}"


def catalog_headers(locale: str) -> list[str]:
    """Localized headers in logical (LTR) order."""
    return [
        label("col_number", locale),
        label("col_barcode", locale),
        label("col_product", locale),
        label("col_category", locale),
        label("col_purchase_price", locale),
        label("col_selling_price", locale),
        label("col_stock_qty", locale),
    ]


def catalog_rows(products: Sequence[Product], locale: str) -> list[list[str]]:
    """One row per product, already formatted for the table renderer."""
    uncategorized = label("label_uncategorized", locale)
    rows: list[list[str]] = []
    for number, product in enumerate(products, start=1):
        rows.append(
            [
                str(number),
                product.barcode.strip() if product.barcode else MISSING_BARCODE,
                readable_name(product.name, locale),
                product.category.name if product.category else uncategorized,
                format_money(product.cost if product.cost is not None else 0),
                format_money(product.price if product.price is not None else 0),
                format_qty(product.quantity if product.quantity is not None else 0),
            ]
        )
    return rows


def catalog_input(
    products: Sequence[Product],
    *,
    locale: str,
    category_name: str | None = None,
    exported_at: datetime | None = None,
) -> ReportTableInput:
    """Build the renderer input (title, meta, table) for one export."""
    stamp = (exported_at or datetime.now(timezone.utc)).strftime("%Y-%m-%d %H:%M")
    meta_lines = [f"{label('label_exported_at', locale)}: {stamp}"]
    if category_name:
        meta_lines.append(f"{label('col_category', locale)}: {category_name}")
    meta_lines.append(f"{label('label_products_count', locale)}: {len(products)}")

    return ReportTableInput(
        title=label("product_catalog", locale),
        store_name=settings.STORE_NAME,
        meta_lines=meta_lines,
        blocks=[
            ReportTableBlock(
                headers=catalog_headers(locale),
                rows=catalog_rows(products, locale),
                widths=list(COLUMN_RATIOS),
                rtl_base_mixed=True,
            )
        ],
        # Seven columns fit A4 portrait; landscape would waste height on
        # a long catalogue and make the name column narrower.
        landscape=False,
        rtl=is_rtl(locale),
        locale=locale,
        generated_at="",
        empty_message=label("no_data", locale),
    )


def render_product_catalog_pdf(
    products: Sequence[Product],
    *,
    locale: str,
    category_name: str | None = None,
    exported_at: datetime | None = None,
    compress: bool = True,
) -> bytes:
    """Render the catalogue to PDF bytes."""
    return render_report_pdf(
        catalog_input(
            products,
            locale=locale,
            category_name=category_name,
            exported_at=exported_at,
        ),
        compress=compress,
    )
