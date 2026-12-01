"""The real operator round trip: export → edit → import back.

These tests drive the actual HTTP endpoint with the actual generated
workbook, edit it the way a person edits it in Microsoft Excel (same
library that reads/writes .xlsx), and import the saved file again:

    export .xlsx → open → change name + selling price → save → preview
    → apply → database contains the new values, stock untouched

Plus the CSV encodings Excel produces on a French / Arabic Windows:
UTF-8 with BOM, Windows-1252 and Windows-1256 (and UTF-16 without a BOM,
which Excel's "Unicode Text" produces).
"""

from __future__ import annotations

import io
import uuid
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from openpyxl import load_workbook
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Product
from app.services.auth import AuthService

XLSX_MEDIA = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


# ---------------------------------------------------------------------------
# Fixtures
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


@pytest.fixture()
def admin_headers(client):
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == "Admin")
    resp = client.post(
        "/api/v1/auth/login", json={"user_id": user_id, "pin": "1234"}
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _create_product(client, headers, **overrides) -> dict:
    payload = {
        "name": overrides.pop("name", "Test Product"),
        "barcode": overrides.pop("barcode", "1000000000001"),
        "price": overrides.pop("price", "100.000"),
        "cost": overrides.pop("cost", "80.000"),
        "quantity": overrides.pop("quantity", "10.000"),
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _export(client, headers, fmt: str = "xlsx", **body) -> bytes:
    resp = client.post(
        "/api/v1/products/export",
        json={"format": fmt, "scope": "all", **body},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.content


def _import(
    client,
    headers,
    content: bytes,
    filename: str,
    *,
    dry_run: bool,
    media_type: str = XLSX_MEDIA,
) -> dict:
    resp = client.post(
        "/api/v1/products/import",
        files={"file": (filename, content, media_type)},
        data={
            "dry_run": str(dry_run).lower(),
            "on_conflict": "update",
        },
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _row_of(report: dict, product_id: str) -> dict:
    for row in report["rows"]:
        if row.get("product_id") == product_id:
            return row
    raise AssertionError(f"no report row for {product_id}: {report['rows']}")


def _changes(row: dict) -> dict[str, dict]:
    return {change["field"]: change for change in row["changes"]}


def _workbook_row_for(sheet, product_id: str) -> int:
    headers = [cell.value for cell in sheet[1]]
    column = headers.index("product_id") + 1
    for index in range(2, sheet.max_row + 1):
        if sheet.cell(index, column).value == product_id:
            return index
    raise AssertionError(f"product {product_id} missing from the workbook")


def _decimals_equal(left, right: str) -> bool:
    return Decimal(str(left)) == Decimal(right)


# ---------------------------------------------------------------------------
# XLSX: the workflow from the bug report
# ---------------------------------------------------------------------------


def test_xlsx_export_edit_import_updates_existing_product(
    client, admin_headers, db
):
    product = _create_product(
        client,
        admin_headers,
        name="Ancien nom",
        barcode="1000000000001",
        price="100.000",
        cost="80.000",
        quantity="10.000",
    )

    exported = _export(client, admin_headers)
    workbook = load_workbook(io.BytesIO(exported))
    sheet = workbook.worksheets[0]

    headers = [cell.value for cell in sheet[1]]
    assert "product_id" in headers and "current_stock" in headers
    row = _workbook_row_for(sheet, product["id"])
    column = {name: headers.index(name) + 1 for name in headers}

    # Identifiers survive as text and are pinned to Excel's text format.
    assert sheet.cell(row, column["product_id"]).value == product["id"]
    assert sheet.cell(row, column["product_id"]).number_format == "@"
    assert sheet.cell(row, column["barcode"]).value == "1000000000001"
    assert sheet.cell(row, column["barcode"]).number_format == "@"
    # Money and quantities keep their Excel number formats.
    assert float(sheet.cell(row, column["sale_price"]).value) == 100.0
    assert sheet.cell(row, column["sale_price"]).number_format == "0.000"
    assert float(sheet.cell(row, column["current_stock"]).value) == 10.0
    assert sheet.cell(row, column["current_stock"]).number_format == "0.###"

    # Edit exactly what an operator edits in Excel.
    sheet.cell(row, column["name"]).value = "Nouveau nom"
    sheet.cell(row, column["sale_price"]).value = 150.5
    sheet.cell(row, column["barcode"]).value = "1000000000002"

    buffer = io.BytesIO()
    workbook.save(buffer)
    workbook.close()
    edited = buffer.getvalue()

    preview = _import(
        client, admin_headers, edited, "products.xlsx", dry_run=True
    )
    assert preview["dry_run"] is True
    assert preview["updated"] == 1
    assert preview["failed"] == 0

    row_report = _row_of(preview, product["id"])
    changes = _changes(row_report)
    assert changes["name"]["previous"] == "Ancien nom"
    assert changes["name"]["new"] == "Nouveau nom"
    assert changes["sale_price"]["previous"] == "100"
    assert changes["sale_price"]["new"] == "150.5"
    assert changes["barcode"]["new"] == "1000000000002"

    db.expire_all()
    untouched = db.get(Product, uuid.UUID(product["id"]))
    assert untouched.name == "Ancien nom"

    applied = _import(
        client, admin_headers, edited, "products.xlsx", dry_run=False
    )
    assert applied["applied"] is True
    assert applied["updated"] == 1
    assert applied["failed"] == 0

    db.expire_all()
    refreshed = db.get(Product, uuid.UUID(product["id"]))
    assert refreshed.name == "Nouveau nom"
    assert refreshed.barcode == "1000000000002"
    assert _decimals_equal(refreshed.price, "150.5")
    # Inventory safety: the workbook's current_stock column is read-only.
    assert _decimals_equal(refreshed.quantity, "10")


def test_xlsx_export_without_edits_is_a_noop(client, admin_headers, db):
    product = _create_product(
        client, admin_headers, name="Zeste de citron", barcode="1000000000010"
    )
    exported = _export(client, admin_headers)

    report = _import(
        client, admin_headers, exported, "products.xlsx", dry_run=False
    )
    assert report["failed"] == 0
    assert report["updated"] == 1
    assert _row_of(report, product["id"])["changes"] == []

    db.expire_all()
    refreshed = db.get(Product, uuid.UUID(product["id"]))
    assert refreshed.name == "Zeste de citron"


def test_xlsx_export_preserves_arabic_and_french_names(
    client, admin_headers
):
    arabic = _create_product(
        client, admin_headers, name="شاي أخضر", barcode="1000000000040"
    )
    french = _create_product(
        client, admin_headers, name="Crème fraîche épaisse", barcode="1000000000041"
    )
    workbook = load_workbook(io.BytesIO(_export(client, admin_headers)))
    try:
        sheet = workbook.worksheets[0]
        headers = [cell.value for cell in sheet[1]]
        column = headers.index("name") + 1
        names = {
            sheet.cell(row, column).value
            for row in range(2, sheet.max_row + 1)
        }
        assert arabic["name"] in names
        assert french["name"] in names
    finally:
        workbook.close()


def test_xlsx_instructions_sheet_is_second_and_readable(
    client, admin_headers
):
    _create_product(client, admin_headers)
    workbook = load_workbook(io.BytesIO(_export(client, admin_headers)))
    try:
        assert workbook.sheetnames[0] == "Products"
        assert len(workbook.sheetnames) == 2
        instructions = workbook.worksheets[1]
        text = " ".join(
            str(cell.value)
            for row in instructions.iter_rows()
            for cell in row
            if cell.value is not None
        )
        assert "product_id" in text
        assert "current_stock" in text
    finally:
        workbook.close()


# ---------------------------------------------------------------------------
# CSV encodings Excel writes on Windows
# ---------------------------------------------------------------------------


def test_csv_utf8_bom_roundtrip(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        name="Eau minérale",
        barcode="1000000000020",
    )
    exported = _export(client, admin_headers, "csv")
    assert exported.startswith(b"\xef\xbb\xbf")

    report = _import(
        client, admin_headers, exported, "products.csv", dry_run=False,
        media_type="text/csv",
    )
    assert report["failed"] == 0
    assert _row_of(report, product["id"])["name"] == "Eau minérale"
    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).name == "Eau minérale"


def test_csv_windows1252_french_roundtrip(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        name="Boîte de crème fraîche",
        barcode="1000000000021",
    )
    text = _export(client, admin_headers, "csv").decode("utf-8-sig")
    # Excel "CSV (Comma delimited)" on a French Windows: ANSI (cp1252).
    saved = text.encode("cp1252")

    preview = _import(
        client, admin_headers, saved, "edited.csv", dry_run=True,
        media_type="text/csv",
    )
    assert preview["failed"] == 0
    row = _row_of(preview, product["id"])
    assert row["name"] == "Boîte de crème fraîche"
    assert row["changes"] == []

    _import(
        client, admin_headers, saved, "edited.csv", dry_run=False,
        media_type="text/csv",
    )
    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).name == (
        "Boîte de crème fraîche"
    )


def test_csv_windows1256_arabic_edit_roundtrip(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        name="شاي أخضر",
        barcode="1000000000022",
    )
    text = _export(client, admin_headers, "csv").decode("utf-8-sig")
    edited = text.replace("شاي أخضر", "شاي أحمر")
    assert edited != text
    # Excel "CSV (Comma delimited)" on an Arabic Windows: cp1256.
    saved = edited.encode("cp1256")

    preview = _import(
        client, admin_headers, saved, "edited.csv", dry_run=True,
        media_type="text/csv",
    )
    assert preview["failed"] == 0
    row = _row_of(preview, product["id"])
    changes = _changes(row)
    assert changes["name"]["previous"] == "شاي أخضر"
    assert changes["name"]["new"] == "شاي أحمر"

    applied = _import(
        client, admin_headers, saved, "edited.csv", dry_run=False,
        media_type="text/csv",
    )
    assert applied["updated"] == 1
    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).name == "شاي أحمر"


def test_csv_utf16_without_bom_is_decoded(client, admin_headers, db):
    product = _create_product(
        client, admin_headers, name="Thé vert", barcode="1000000000023"
    )
    text = _export(client, admin_headers, "csv").decode("utf-8-sig")
    saved = text.encode("utf-16-le")

    report = _import(
        client, admin_headers, saved, "products.csv", dry_run=False,
        media_type="text/csv",
    )
    assert report["failed"] == 0
    assert _row_of(report, product["id"])["name"] == "Thé vert"
    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).name == "Thé vert"


def test_csv_binary_payload_is_rejected_with_xlsx_hint(
    client, admin_headers
):
    resp = client.post(
        "/api/v1/products/import",
        files={"file": ("edited.csv", b"name,price\n\x00\x01,2\n", "text/csv")},
        data={"dry_run": "true", "on_conflict": "update"},
        headers=admin_headers,
    )
    assert resp.status_code == 422
    error = resp.json()["error"]
    assert error["code"] == "IMPORT_ENCODING_UNSUPPORTED"
    assert ".xlsx" in error["message"]


# ---------------------------------------------------------------------------
# Matching inside the edited workbook
# ---------------------------------------------------------------------------


def test_barcode_matching_after_product_id_is_cleared(
    client, admin_headers, db
):
    product = _create_product(
        client,
        admin_headers,
        name="Match par code-barres",
        barcode="1000000000030",
    )
    exported = _export(client, admin_headers, "csv")
    text = exported.decode("utf-8-sig")

    lines = text.splitlines()
    header = next(c for c in lines if c.startswith("product_id,"))
    columns = header.split(",")
    id_index = columns.index("product_id")
    name_index = columns.index("name")
    edited_lines = []
    for line in lines:
        if line.startswith(product["id"]):
            cells = line.split(",")
            cells[id_index] = ""  # operator cleared the ID column
            cells[name_index] = "Renommé par code-barres"
            line = ",".join(cells)
        edited_lines.append(line)
    edited = "\n".join(edited_lines).encode("utf-8-sig")

    report = _import(
        client, admin_headers, edited, "products.csv", dry_run=False,
        media_type="text/csv",
    )
    assert report["failed"] == 0
    assert report["created"] == 0
    assert report["updated"] == 1
    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    assert stored.name == "Renommé par code-barres"
