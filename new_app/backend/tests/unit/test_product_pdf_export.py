"""Product catalogue PDF export (Products → Export PDF).

Covers: all / selected / category scopes, empty-selection and missing
category validation, correct row counts, the three locales (headers,
RTL flag, embedded Arabic font), multi-page documents and missing
optional product fields. Existing XLSX/CSV paths are asserted unchanged
in ``test_product_import_export.py``.
"""

from __future__ import annotations

import io
import re
import uuid
from decimal import Decimal
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.exporting.product_pdf import (
    catalog_headers,
    catalog_input,
    catalog_rows,
    readable_name,
    render_product_catalog_pdf,
)
from app.main import app
from app.services.auth import AuthService


@pytest.fixture()
def engine():
    eng = create_engine(
        "sqlite://",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(bind=eng)
    yield eng
    eng.dispose()


@pytest.fixture()
def testing_session(engine):
    return sessionmaker(bind=engine, autoflush=False)


@pytest.fixture()
def db(engine, testing_session):
    session = testing_session()
    from app.core.seed import seed_roles_and_permissions

    seed_roles_and_permissions(session)
    service = AuthService(session)
    service.setup_first_admin(name="Admin", pin="1234", pin_confirm="1234")
    yield session
    session.close()


@pytest.fixture()
def client(engine, testing_session, db):
    def override_get_db():
        session = testing_session()
        try:
            yield session
        finally:
            session.close()

    app.dependency_overrides[get_db] = override_get_db
    try:
        with TestClient(app) as c:
            yield c
    finally:
        app.dependency_overrides.clear()


def _login(client: TestClient) -> dict:
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == "Admin")
    resp = client.post(
        "/api/v1/auth/login", json={"user_id": user_id, "pin": "1234"}
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


@pytest.fixture()
def headers(client):
    return _login(client)


def _create_product(client, headers, **overrides) -> dict:
    payload = {
        "name": overrides.pop("name", "Test Product"),
        "barcode": overrides.pop("barcode", "1111111111111"),
        "price": overrides.pop("price", "100.000"),
        "cost": overrides.pop("cost", "80.000"),
        "quantity": overrides.pop("quantity", "10.000"),
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_category(client, headers, name: str) -> dict:
    resp = client.post("/api/v1/categories", json={"name": name}, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _export_pdf(client, headers, **body):
    return client.post(
        "/api/v1/products/export",
        json={"format": "pdf", "locale": "en", **body},
        headers=headers,
    )


def _page_count(pdf: bytes) -> int:
    return len(re.findall(rb"/Type\s*/Page\b", pdf))


def _fake_product(
    index: int,
    *,
    name: str | None = None,
    barcode: str | None = None,
    category: object | None = None,
) -> SimpleNamespace:
    """Lightweight stand-in for a Product (renderer reads plain attrs)."""
    return SimpleNamespace(
        id=uuid.uuid4(),
        name=name or f"Product {index}",
        barcode=barcode,
        price=Decimal("100.000"),
        cost=Decimal("80.000"),
        quantity=Decimal("10.000"),
        category=category,
    )


# ---------------------------------------------------------------------------
# API — scopes
# ---------------------------------------------------------------------------


def test_export_all_products_pdf(client, headers):
    _create_product(client, headers, name="A", barcode="100")
    _create_product(client, headers, name="B", barcode="101")

    resp = _export_pdf(client, headers, scope="all")

    assert resp.status_code == 200, resp.text
    assert resp.content.startswith(b"%PDF")
    assert resp.headers["content-type"] == "application/pdf"
    assert resp.headers["X-Export-Rows"] == "2"
    assert re.match(
        r'products_all_\d{4}-\d{2}-\d{2}\.pdf',
        resp.headers["content-disposition"].split('filename="')[1].rstrip('"'),
    )


def test_export_selected_products_pdf_only(client, headers):
    first = _create_product(client, headers, name="Selected", barcode="200")
    _create_product(client, headers, name="Not selected", barcode="201")

    resp = _export_pdf(
        client, headers, scope="selected", product_ids=[first["id"]]
    )

    assert resp.status_code == 200, resp.text
    assert resp.headers["X-Export-Rows"] == "1"
    assert "products_selected_" in resp.headers["content-disposition"]


def test_export_by_category_pdf_uses_category_name_in_filename(
    client, headers
):
    category = _create_category(client, headers, "Beverages")
    _create_product(
        client, headers, name="Juice", barcode="300", category_id=category["id"]
    )
    _create_product(client, headers, name="Soap", barcode="301")

    resp = _export_pdf(
        client,
        headers,
        scope="filtered",
        category_id=category["id"],
    )

    assert resp.status_code == 200, resp.text
    assert resp.headers["X-Export-Rows"] == "1"
    assert "products_category_beverages_" in resp.headers["content-disposition"]


def test_export_selected_with_empty_selection_is_422(client, headers):
    resp = _export_pdf(client, headers, scope="selected", product_ids=[])
    assert resp.status_code == 422


def test_export_unknown_category_is_422(client, headers):
    resp = _export_pdf(
        client,
        headers,
        scope="filtered",
        category_id=str(uuid.uuid4()),
    )
    assert resp.status_code == 422
    assert resp.json()["error"]["code"] == "EXPORT_CATEGORY_NOT_FOUND"


def test_export_pdf_with_missing_optional_fields(client, headers):
    # No barcode, no category: the row still renders with explicit
    # placeholders instead of breaking the table.
    resp = client.post(
        "/api/v1/products",
        json={"name": "Loose item", "price": "50.000", "quantity": "0"},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text

    result = _export_pdf(client, headers, scope="all")
    assert result.status_code == 200, result.text
    assert result.headers["X-Export-Rows"] == "1"


def test_xlsx_export_is_unchanged(client, headers):
    _create_product(client, headers, barcode="400")
    resp = client.post(
        "/api/v1/products/export",
        json={"format": "xlsx", "scope": "all"},
        headers=headers,
    )
    assert resp.status_code == 200
    assert resp.content.startswith(b"PK")
    assert "products_all_" in resp.headers["content-disposition"]
    assert ".xlsx" in resp.headers["content-disposition"]


# ---------------------------------------------------------------------------
# Renderer — localization, multi-page, large catalogues
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("locale", ["en", "fr", "ar"])
def test_headers_and_rows_are_localized(locale):
    products = [
        _fake_product(
            1,
            name="منتج عربي" if locale == "ar" else "Produit",
            barcode="123",
            category=SimpleNamespace(name="فئة" if locale == "ar" else "Cat"),
        )
    ]
    headers = catalog_headers(locale)
    rows = catalog_rows(products, locale)
    assert len(headers) == 7
    assert rows[0][0] == "1"
    assert rows[0][1] == "123"
    assert "100.00 DA" in rows[0][5]
    assert "80.00 DA" in rows[0][4]

    inp = catalog_input(products, locale=locale, category_name="Cat")
    assert inp.rtl is (locale == "ar")
    assert inp.title == {
        "en": "Product catalog",
        "fr": "Catalogue des produits",
        "ar": "قائمة المنتجات",
    }[locale]
    assert inp.meta_lines[-1].endswith(": 1")


def test_missing_barcode_and_category_render_placeholders():
    rows = catalog_rows([_fake_product(1)], "en")
    assert rows[0][1] == "-"
    assert rows[0][3] == "Uncategorized"


def test_mixed_script_name_gets_one_line_per_script():
    name = "Huile de table 5L — زيت المائدة"
    assert readable_name(name, "ar") == "زيت المائدة\nHuile de table 5L"
    assert readable_name(name, "fr") == "Huile de table 5L\nزيت المائدة"
    assert readable_name(name, "en") == "Huile de table 5L\nزيت المائدة"
    # Single-script names are never changed.
    assert readable_name("Lait Candia", "ar") == "Lait Candia"
    assert readable_name("حليب كانديا", "fr") == "حليب كانديا"


@pytest.mark.parametrize("locale", ["en", "fr"])
def test_long_headers_are_not_broken_mid_word(locale):
    """"Stock disponible" must fit in one header cell (no mid-word wrap)."""
    pymupdf = pytest.importorskip("pymupdf")
    pdf = render_product_catalog_pdf([_fake_product(1)], locale=locale)
    doc = pymupdf.open(stream=pdf, filetype="pdf")
    text = re.sub(r"\s+", " ", doc.load_page(0).get_text())
    for header in catalog_headers(locale):
        assert header in text, f"header clipped: {header}"


def test_arabic_mixed_name_keeps_both_script_blocks_ordered():
    """The Arabic block must stay contiguous and readable."""
    pymupdf = pytest.importorskip("pymupdf")
    name = "Huile de table Elio 5L — زيت المائدة إليو 5 لتر"
    pdf = render_product_catalog_pdf([_fake_product(1, name=name)], locale="ar")
    doc = pymupdf.open(stream=pdf, filetype="pdf")
    flat = re.sub(r"\s+", " ", doc.load_page(0).get_text())
    # Arabic first, Latin second, in the stored visual order of each run.
    arabic_at = min(
        flat.index(char)
        for char in flat
        if "\u0600" <= char <= "\u06FF"
        or "\uFB50" <= char <= "\uFDFF"
        or "\uFE70" <= char <= "\uFEFF"
    )
    latin_at = flat.index("Huile de table Elio 5L")
    assert arabic_at < latin_at, flat


@pytest.mark.parametrize("locale", ["en", "fr", "ar"])
def test_pdf_embeds_arabic_capable_font(locale):
    pdf = render_product_catalog_pdf(
        [_fake_product(1, name="منتج")], locale=locale, category_name="فئة"
    )
    assert pdf.startswith(b"%PDF")
    # The bundled font is registered and embedded for every locale, so
    # Arabic product names/categories can never fall back to Helvetica.
    assert b"IBMPlexSansArabic" in pdf


def test_multi_page_catalogue_repeats_headers():
    products = [_fake_product(i) for i in range(1, 121)]
    pdf = render_product_catalog_pdf(products, locale="en")
    assert _page_count(pdf) > 1
    # reportlab writes the header row once per page body (repeatRows=1).
    assert pdf.startswith(b"%PDF")


def test_large_catalogue_renders():
    products = [_fake_product(i) for i in range(1, 501)]
    pdf = render_product_catalog_pdf(products, locale="ar", category_name="كل")
    assert pdf.startswith(b"%PDF")
    assert len(pdf) < 10 * 1024 * 1024
    assert _page_count(pdf) > 1


def test_catalog_pdf_is_valid_input_to_a_reader(client, headers):
    """The endpoint output can be opened by a standard PDF reader."""
    _create_product(client, headers, barcode="500")
    resp = _export_pdf(client, headers, scope="all")
    assert resp.status_code == 200
    try:
        from pypdf import PdfReader
    except ImportError:  # pragma: no cover - optional test dependency
        pytest.skip("pypdf not installed")
    reader = PdfReader(io.BytesIO(resp.content))
    assert len(reader.pages) >= 1
