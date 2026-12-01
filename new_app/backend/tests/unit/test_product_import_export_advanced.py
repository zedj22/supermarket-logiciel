"""Advanced product Excel export / import — service + API tests.

Covers the Objective 2 acceptance list on top of the base transfer suite
(``test_product_import_export.py``):

- export: every product (not a page), immutable product id, Arabic names,
  an Instructions sheet, formatted number columns, dated filename
- import preview: to-update / to-create / unchanged / invalid / duplicate
  counters and field-level (previous → new) change lists
- update by product id, by barcode, by SKU; create when nothing matches
- duplicate barcode / SKU rows inside one workbook
- invalid prices and VAT, missing optional columns
- empty cells never overwrite stored values
- stock quantities never change through import
- the whole apply is one transaction: a critical database failure rolls
  every row back
- large workbook handling
- downloadable error report
"""

from __future__ import annotations

import csv
import io
import re
import uuid
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from openpyxl import Workbook, load_workbook
from sqlalchemy import create_engine, select
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

import app.services.catalog as catalog_module
from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Product
from app.schemas.product_transfer import EXPORT_FIELDS
from app.services.auth import AuthService


# ---------------------------------------------------------------------------
# Fixtures (same harness as the base transfer suite)
# ---------------------------------------------------------------------------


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
def TestingSession(engine):
    return sessionmaker(bind=engine, autoflush=False)


@pytest.fixture()
def db(engine, TestingSession):
    session = TestingSession()
    from app.core.seed import seed_roles_and_permissions

    seed_roles_and_permissions(session)
    service = AuthService(session)
    service.setup_first_admin(name="Admin", pin="1234", pin_confirm="1234")
    yield session
    session.close()


@pytest.fixture()
def client(engine, TestingSession, db):
    def override_get_db():
        session = TestingSession()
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


def _login(client: TestClient, full_name: str, pin: str) -> dict:
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == full_name)
    resp = client.post(
        "/api/v1/auth/login", json={"user_id": user_id, "pin": pin}
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


@pytest.fixture()
def admin_headers(client):
    return _login(client, "Admin", "1234")


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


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


def _csv(rows: list[list[str]], headers_row=None) -> bytes:
    buffer = io.StringIO(newline="")
    writer = csv.writer(buffer, lineterminator="\r\n")
    writer.writerow(headers_row or list(EXPORT_FIELDS))
    for row in rows:
        writer.writerow(row)
    return buffer.getvalue().encode("utf-8-sig")


def _row(
    *,
    product_id: str = "",
    name: str = "",
    barcode: str = "",
    sku: str = "",
    category: str = "",
    unit: str = "",
    sale_price: str = "",
    purchase_price: str = "",
    wholesale_price: str = "",
    wholesale_min_qty: str = "",
    vat_rate: str = "",
    low_stock_threshold: str = "",
    allow_negative_stock: str = "",
    expiry_date: str = "",
    description: str = "",
    image_path: str = "",
    is_active: str = "true",
    current_stock: str = "",
) -> list[str]:
    """A full-width row in EXPORT_FIELDS order."""
    return [
        product_id, name, barcode, sku, category, unit, sale_price,
        purchase_price, wholesale_price, wholesale_min_qty, vat_rate,
        low_stock_threshold, allow_negative_stock, expiry_date, description,
        image_path, is_active, current_stock,
    ]


def _import(
    client,
    headers,
    content: bytes,
    filename: str = "products.csv",
    *,
    dry_run: bool = True,
    on_conflict: str = "update",
):
    return client.post(
        "/api/v1/products/import",
        files={"file": (filename, content, "text/csv")},
        data={
            "dry_run": str(dry_run).lower(),
            "on_conflict": on_conflict,
        },
        headers=headers,
    )


def _xlsx(rows: list[list[str]], headers_row=None) -> bytes:
    workbook = Workbook(write_only=True)
    sheet = workbook.create_sheet(title="Products")
    sheet.append(headers_row or list(EXPORT_FIELDS))
    for row in rows:
        sheet.append(row)
    buffer = io.BytesIO()
    workbook.save(buffer)
    return buffer.getvalue()


def _export(client, headers, **body):
    body.setdefault("format", "xlsx")
    body.setdefault("scope", "all")
    return client.post(
        "/api/v1/products/export", json=body, headers=headers
    )


def _products_sheet(content: bytes):
    workbook = load_workbook(io.BytesIO(content), read_only=True)
    sheet = workbook["Products"]
    rows = list(sheet.iter_rows(values_only=True))
    return workbook, rows


def _header_index(name: str) -> int:
    return list(EXPORT_FIELDS).index(name)


# ---------------------------------------------------------------------------
# Export
# ---------------------------------------------------------------------------


def test_export_xlsx_contains_every_product_not_only_a_page(
    client, admin_headers
):
    for index in range(3):
        _create_product(
            client,
            admin_headers,
            name=f"Produit {index}",
            barcode=f"91000000000{index}",
        )
    resp = _export(client, admin_headers, status="all", locale="fr")
    assert resp.status_code == 200, resp.text
    assert resp.headers["X-Export-Rows"] == "3"
    assert re.search(
        r"products_all_\d{4}-\d{2}-\d{2}-\d{6}\.xlsx",
        resp.headers["content-disposition"],
    )
    workbook, rows = _products_sheet(resp.content)
    assert len(rows) == 4  # header + 3 products
    assert list(rows[0]) == list(EXPORT_FIELDS)
    workbook.close()


def test_export_keeps_product_id_exactly_and_arabic_names(
    client, admin_headers
):
    created = _create_product(
        client, admin_headers, name="خبز عربي", barcode="9200000000001"
    )
    resp = _export(client, admin_headers, status="all")
    workbook, rows = _products_sheet(resp.content)
    id_index = _header_index("product_id")
    name_index = _header_index("name")
    data_row = rows[1]
    assert data_row[id_index] == created["id"]
    assert data_row[name_index] == "خبز عربي"
    workbook.close()


def test_export_xlsx_has_instructions_sheet_with_rules(
    client, admin_headers
):
    _create_product(client, admin_headers, barcode="9300000000001")
    resp = _export(client, admin_headers)
    workbook = load_workbook(io.BytesIO(resp.content), read_only=True)
    assert workbook.sheetnames[0] == "Products"
    assert "Instructions" in workbook.sheetnames
    instructions = workbook["Instructions"]
    text = " ".join(
        str(cell)
        for row in instructions.iter_rows(values_only=True)
        for cell in row
        if cell is not None
    )
    assert "current_stock" in text
    assert "never changes stock" in text
    assert "barcode" in text
    assert "product_id" in text
    workbook.close()


def test_export_xlsx_formats_money_columns(client, admin_headers):
    _create_product(
        client, admin_headers, barcode="9400000000001", price="12.500"
    )
    resp = _export(client, admin_headers)
    workbook = load_workbook(io.BytesIO(resp.content), read_only=True)
    sheet = workbook["Products"]
    rows = list(sheet.iter_rows())
    assert rows[0][_header_index("sale_price")].value == "sale_price"
    assert rows[1][_header_index("sale_price")].value == 12.5
    assert rows[1][_header_index("sale_price")].number_format == "0.000"
    workbook.close()


# ---------------------------------------------------------------------------
# Preview: counters + field-level changes
# ---------------------------------------------------------------------------


def test_preview_reports_counts_and_field_changes(client, admin_headers):
    product = _create_product(
        client,
        admin_headers,
        name="Ancien nom",
        barcode="9500000000001",
        price="100",
        cost="70",
    )
    content = _csv(
        [
            _row(
                product_id=product["id"],
                name="Nouveau nom",
                barcode="9500000000001",
                sale_price="150",
                purchase_price="80",
            )
        ]
    )
    resp = _import(client, admin_headers, content, dry_run=True)
    assert resp.status_code == 200, resp.text
    report = resp.json()

    assert report["total_rows"] == 1
    assert report["updated"] == 1
    assert report["created"] == 0
    assert report["unchanged"] == 0
    assert report["invalid"] == 0
    assert report["duplicates"] == 0

    row = report["rows"][0]
    assert row["product_id"] == product["id"]
    changes = {change["field"]: change for change in row["changes"]}
    assert set(changes) == {"name", "sale_price", "purchase_price"}
    assert changes["name"]["previous"] == "Ancien nom"
    assert changes["name"]["new"] == "Nouveau nom"
    assert changes["sale_price"]["previous"] == "100"
    assert changes["sale_price"]["new"] == "150"


def test_apply_updates_name_and_prices(client, admin_headers, db):
    product = _create_product(
        client, admin_headers, name="Old", barcode="9600000000001", price="10"
    )
    content = _csv(
        [_row(
            product_id=product["id"],
            name="New",
            barcode="9600000000001",
            sale_price="12",
            purchase_price="9",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["updated"] == 1
    assert report["failed"] == 0

    db.expire_all()
    refreshed = db.get(Product, uuid.UUID(product["id"]))
    assert refreshed.name == "New"
    assert Decimal(refreshed.price) == Decimal("12")
    assert Decimal(refreshed.cost) == Decimal("9")


def test_apply_updates_wholesale_pricing(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        barcode="9700000000001",
        wholesale_price="90",
        wholesale_min_qty="10",
    )
    content = _csv(
        [_row(
            product_id=product["id"],
            name="Test Product",
            barcode="9700000000001",
            sale_price="100",
            purchase_price="80",
            wholesale_price="85.5",
            wholesale_min_qty="12",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["updated"] == 1
    db.expire_all()
    refreshed = db.get(Product, uuid.UUID(product["id"]))
    assert Decimal(refreshed.wholesale_price) == Decimal("85.5")
    assert Decimal(refreshed.wholesale_min_qty) == Decimal("12")


def test_preview_marks_unchanged_rows(client, admin_headers):
    product = _create_product(
        client, admin_headers, name="Stable", barcode="9800000000001"
    )
    content = _csv(
        [_row(
            product_id=product["id"],
            name="Stable",
            barcode="9800000000001",
            sale_price="100",
            purchase_price="80",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=True).json()
    assert report["updated"] == 1
    assert report["unchanged"] == 1
    assert report["rows"][0]["changes"] == []


# ---------------------------------------------------------------------------
# Matching rules
# ---------------------------------------------------------------------------


def test_new_row_creates_product_with_generated_id(
    client, admin_headers, db
):
    content = _csv([_row(name="Nouveau", barcode="9900000000001", sale_price="30")])
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["created"] == 1
    assert report["failed"] == 0
    db.expire_all()
    created = db.scalar(select(Product).where(Product.name == "Nouveau"))
    assert created is not None
    assert created.barcode == "9900000000001"
    assert report["rows"][0]["product_id"] == str(created.id)


def test_match_by_barcode_when_product_id_is_unknown(
    client, admin_headers, db
):
    product = _create_product(
        client, admin_headers, name="CodeBarre", barcode="7000000000009"
    )
    content = _csv(
        [_row(
            product_id=str(uuid.uuid4()),
            name="CodeBarre",
            barcode="7000000000009",
            sale_price="44",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["updated"] == 1
    assert any("barcode" in m for m in report["rows"][0]["messages"])
    db.expire_all()
    assert Decimal(
        db.get(Product, uuid.UUID(product["id"])).price
    ) == Decimal("44")


def test_match_by_sku_when_barcode_is_absent(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        name="ParSku",
        barcode="7100000000009",
        sku="SKU-ABC-1",
    )
    content = _csv(
        [_row(name="ParSku", sku="SKU-ABC-1", sale_price="51")]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["updated"] == 1
    assert report["created"] == 0
    db.expire_all()
    assert Decimal(
        db.get(Product, uuid.UUID(product["id"])).price
    ) == Decimal("51")


def test_product_is_never_matched_by_name_alone(client, admin_headers, db):
    _create_product(client, admin_headers, name="Homonyme", barcode="7200000000009")
    content = _csv(
        [_row(name="Homonyme", barcode="7300000000009", sale_price="20")]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["created"] == 1
    db.expire_all()
    assert len(db.scalars(select(Product)).all()) == 2


# ---------------------------------------------------------------------------
# Duplicates
# ---------------------------------------------------------------------------


def test_duplicate_barcode_rows_are_duplicates(client, admin_headers):
    content = _csv(
        [
            _row(name="Dup 1", barcode="7400000000009", sale_price="10"),
            _row(name="Dup 2", barcode="7400000000009", sale_price="20"),
        ]
    )
    report = _import(client, admin_headers, content, dry_run=True).json()
    assert report["created"] == 1
    assert report["duplicates"] == 1
    assert report["failed"] == 1
    second = next(r for r in report["rows"] if r["row"] == 2)
    assert second["duplicate"] is True
    assert "barcode" in " ".join(second["messages"])


def test_duplicate_sku_rows_are_duplicates(client, admin_headers):
    content = _csv(
        [
            _row(name="Sku 1", barcode="7500000000009", sku="DUP-SKU", sale_price="10"),
            _row(name="Sku 2", barcode="7600000000009", sku="DUP-SKU", sale_price="20"),
        ]
    )
    report = _import(client, admin_headers, content, dry_run=True).json()
    assert report["duplicates"] == 1
    assert report["invalid"] == 0
    assert "sku" in " ".join(report["rows"][1]["messages"])


# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------


def test_invalid_prices_and_vat_are_reported_with_row_numbers(
    client, admin_headers
):
    content = _csv(
        [
            _row(name="Bad price", barcode="7700000000009", sale_price="-5"),
            _row(
                name="Bad vat",
                barcode="7800000000009",
                sale_price="10",
                vat_rate="7",
            ),
            _row(
                name="Bad cost",
                barcode="7900000000009",
                sale_price="10",
                purchase_price="-2",
            ),
        ]
    )
    report = _import(client, admin_headers, content, dry_run=True).json()
    assert report["created"] == 0
    assert report["invalid"] == 3
    by_row = {row["row"]: row for row in report["rows"]}
    assert "sale_price" in " ".join(by_row[1]["messages"])
    assert "vat_rate" in " ".join(by_row[2]["messages"])
    assert "purchase_price" in " ".join(by_row[3]["messages"])


def test_missing_optional_columns_is_safe(client, admin_headers, db):
    content = _csv(
        [["Nouveau minimal", "19"]],
        headers_row=["name", "sale_price"],
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["created"] == 1
    db.expire_all()
    product = db.scalar(select(Product).where(Product.name == "Nouveau minimal"))
    assert product is not None
    assert Decimal(product.price) == Decimal("19")


def test_empty_cells_never_overwrite_existing_values(
    client, admin_headers, db
):
    product = _create_product(
        client,
        admin_headers,
        name="Keep",
        barcode="8000000000009",
        price="100",
        description="Conserver ce texte",
    )
    content = _csv(
        [_row(
            product_id=product["id"],
            name="Keep",
            barcode="8000000000009",
            sale_price="",
            purchase_price="",
            description="",
            vat_rate="",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["failed"] == 0
    db.expire_all()
    refreshed = db.get(Product, uuid.UUID(product["id"]))
    assert Decimal(refreshed.price) == Decimal("100")
    assert refreshed.description == "Conserver ce texte"
    assert refreshed.vat_rate == 0


# ---------------------------------------------------------------------------
# Inventory safety
# ---------------------------------------------------------------------------


def test_stock_quantities_never_change_through_import(
    client, admin_headers, db
):
    product = _create_product(
        client,
        admin_headers,
        barcode="8100000000009",
        quantity="17",
    )
    content = _csv(
        [_row(
            product_id=product["id"],
            name="Test Product",
            barcode="8100000000009",
            sale_price="100",
            purchase_price="80",
            current_stock="999",
        )]
    )
    report = _import(client, admin_headers, content, dry_run=False).json()
    assert report["failed"] == 0
    assert report["ignored_fields"] == ["current_stock"]
    db.expire_all()
    assert Decimal(
        db.get(Product, uuid.UUID(product["id"])).quantity
    ) == Decimal("17")


# ---------------------------------------------------------------------------
# Transaction safety
# ---------------------------------------------------------------------------


def test_critical_database_failure_rolls_back_the_whole_import(
    client, admin_headers, db, monkeypatch
):
    existing = _create_product(
        client, admin_headers, name="Existing", barcode="8200000000009"
    )

    def _explode(self, product_id, request):
        raise SQLAlchemyError("simulated database failure")

    monkeypatch.setattr(catalog_module.ProductService, "update", _explode)

    content = _csv(
        [
            _row(name="Should Not Exist", barcode="8300000000009", sale_price="5"),
            _row(
                product_id=existing["id"],
                name="Existing",
                barcode="8200000000009",
                sale_price="6",
            ),
        ]
    )
    resp = _import(client, admin_headers, content, dry_run=False)
    assert resp.status_code == 409, resp.text
    assert resp.json()["error"]["code"] == "IMPORT_ROLLED_BACK"

    db.expire_all()
    assert db.scalar(
        select(Product).where(Product.name == "Should Not Exist")
    ) is None
    assert Decimal(
        db.get(Product, uuid.UUID(existing["id"])).price
    ) == Decimal("100")


def test_large_workbook_is_imported_completely(client, admin_headers, db):
    rows = [
        _row(
            name=f"Produit {index:03d}",
            barcode=f"9{index:012d}",
            sale_price="10",
        )
        for index in range(150)
    ]
    content = _xlsx(rows)
    resp = _import(
        client, admin_headers, content, filename="large.xlsx", dry_run=True
    )
    assert resp.status_code == 200, resp.text
    assert resp.json()["created"] == 150
    assert resp.json()["failed"] == 0

    applied = _import(
        client, admin_headers, content, filename="large.xlsx", dry_run=False
    ).json()
    assert applied["created"] == 150
    db.expire_all()
    assert len(db.scalars(select(Product)).all()) == 150


# ---------------------------------------------------------------------------
# Downloadable error report
# ---------------------------------------------------------------------------


def test_error_report_lists_row_numbers_and_problems(client, admin_headers):
    content = _csv(
        [
            _row(name="Ok", barcode="8400000000009", sale_price="10"),
            _row(name="Bad", barcode="8500000000009", sale_price="-1"),
            _row(name="Dup", barcode="8400000000009", sale_price="10"),
        ]
    )
    resp = client.post(
        "/api/v1/products/import/error-report",
        files={"file": ("products.csv", content, "text/csv")},
        data={"on_conflict": "update"},
        headers=admin_headers,
    )
    assert resp.status_code == 200, resp.text
    assert "attachment" in resp.headers["content-disposition"]
    workbook = load_workbook(io.BytesIO(resp.content), read_only=True)
    assert "Errors" in workbook.sheetnames
    assert "Summary" in workbook.sheetnames
    rows = list(workbook["Errors"].iter_rows(values_only=True))
    assert rows[0][0] == "row"
    reported = {row[0] for row in rows[1:]}
    assert reported == {2, 3}
    actions = {row[0]: row[1] for row in rows[1:]}
    assert actions[2] == "invalid"
    assert actions[3] == "duplicate"
    workbook.close()


def test_error_report_requires_product_create_permission(
    client, admin_headers
):
    resp = client.post(
        "/api/v1/products/import/error-report",
        files={"file": ("p.csv", b"name,price\n", "text/csv")},
    )
    assert resp.status_code == 401
