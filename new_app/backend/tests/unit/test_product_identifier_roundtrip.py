"""Barcode / SKU integrity through product export and import.

A barcode and a SKU are identifiers, not numbers. ``6135390000000`` must
never become ``6.13539E+12``, ``0012345678901`` must keep its leading
zero, and an unchanged export must import back without a single
barcode/SKU change.

The XLSX export writes both columns as Excel TEXT cells (``t="s"`` /
inline string, number format ``@``); the CSV export writes the exact raw
string (Excel's own conversion of a numeric-looking CSV cell on open is a
spreadsheet limitation, so the workbook is the lossless format). On
import, a value the spreadsheet already damaged is reported as a
validation issue instead of being guessed back.
"""

from __future__ import annotations

import csv
import io
import re
import uuid
import zipfile

import pytest
from fastapi.testclient import TestClient
from openpyxl import load_workbook
from openpyxl.utils import get_column_letter
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Product
from app.services.auth import AuthService

XLSX_MEDIA = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

#: Every identifier shape the ticket names: 13-digit barcode, 17/18-digit
#: barcode, leading zeros, alphanumeric, numeric-looking and zero-leading
#: SKUs.
IDENTIFIERS = [
    ("6135390000000", "612345"),
    ("12345678901234567", "SKU-000001"),
    ("0012345678901", "000123"),
    ("ABC-00123", "0012345678901"),
]


# ---------------------------------------------------------------------------
# Fixtures (same harness as the other product transfer suites)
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


def _export(client, headers, fmt: str = "xlsx") -> bytes:
    resp = client.post(
        "/api/v1/products/export",
        json={"format": fmt, "scope": "all"},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.content


def _export_locale(client, headers, locale: str) -> bytes:
    resp = client.post(
        "/api/v1/products/export",
        json={"scope": "all", "locale": locale},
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
) -> dict:
    media_type = XLSX_MEDIA if filename.endswith(".xlsx") else "text/csv"
    resp = client.post(
        "/api/v1/products/import",
        files={"file": (filename, content, media_type)},
        data={"dry_run": str(dry_run).lower(), "on_conflict": "update"},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _open_sheet(content: bytes):
    workbook = load_workbook(io.BytesIO(content))
    return workbook, workbook.worksheets[0]


def _columns(sheet) -> dict[str, int]:
    return {
        cell.value: cell.column
        for cell in sheet[1]
        if isinstance(cell.value, str)
    }


def _row_for(sheet, product_id: str) -> int:
    column = _columns(sheet)["product_id"]
    for index in range(2, sheet.max_row + 1):
        if sheet.cell(index, column).value == product_id:
            return index
    raise AssertionError(f"product {product_id} missing from the workbook")


def _save(sheet) -> bytes:
    workbook = sheet.parent
    buffer = io.BytesIO()
    workbook.save(buffer)
    workbook.close()
    return buffer.getvalue()


def _raw_cell_tag(content: bytes, coordinate: str) -> str:
    """The raw ``<c ...>`` tag of one cell, straight from the sheet XML."""
    with zipfile.ZipFile(io.BytesIO(content)) as archive:
        xml = archive.read("xl/worksheets/sheet1.xml").decode("utf-8")
    match = re.search(rf'<c r="{re.escape(coordinate)}"[^>]*>', xml)
    assert match is not None, f"cell {coordinate} missing from the XML"
    return match.group(0)


def _csv_rows(content: bytes) -> tuple[list[str], list[list[str]]]:
    text = content.decode("utf-8-sig")
    rows = list(csv.reader(io.StringIO(text, newline="")))
    return rows[0], rows[1:]


def _write_csv(header: list[str], rows: list[list[str]]) -> bytes:
    buffer = io.StringIO(newline="")
    writer = csv.writer(buffer, lineterminator="\r\n")
    writer.writerow(header)
    writer.writerows(rows)
    return buffer.getvalue().encode("utf-8-sig")


def _changed_fields(row: dict) -> set[str]:
    return {change["field"] for change in row["changes"]}


# ---------------------------------------------------------------------------
# XLSX export: identifiers are TEXT cells
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("barcode,sku", IDENTIFIERS)
def test_xlsx_identifiers_are_stored_as_text(
    client, admin_headers, barcode, sku
):
    product = _create_product(
        client, admin_headers, barcode=barcode, sku=sku
    )
    content = _export(client, admin_headers)

    workbook, sheet = _open_sheet(content)
    try:
        row = _row_for(sheet, product["id"])
        columns = _columns(sheet)
        for field, expected in (("barcode", barcode), ("sku", sku)):
            cell = sheet.cell(row, columns[field])
            # The value is exact...
            assert cell.value == expected
            # ...and it is stored as TEXT, not merely displayed like text.
            assert cell.data_type == "s"
            assert cell.number_format == "@"
            coordinate = f"{get_column_letter(columns[field])}{row}"
            tag = _raw_cell_tag(content, coordinate)
            assert 't="inlineStr"' in tag or 't="s"' in tag
            assert 't="n"' not in tag
    finally:
        workbook.close()


def test_xlsx_export_never_writes_scientific_notation(client, admin_headers):
    _create_product(
        client, admin_headers, barcode="6135390000000", sku="000123"
    )
    content = _export(client, admin_headers)
    with zipfile.ZipFile(io.BytesIO(content)) as archive:
        xml = archive.read("xl/worksheets/sheet1.xml").decode("utf-8")
    assert "6135390000000" in xml
    assert "E+12" not in xml
    assert "000123" in xml


# ---------------------------------------------------------------------------
# CSV export: exact raw strings, no workaround characters
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("barcode,sku", IDENTIFIERS)
def test_csv_identifiers_are_written_verbatim(
    client, admin_headers, barcode, sku
):
    _create_product(client, admin_headers, barcode=barcode, sku=sku)
    content = _export(client, admin_headers, "csv")
    assert content.startswith(b"\xef\xbb\xbf")  # UTF-8 BOM, as before
    header, rows = _csv_rows(content)
    row = rows[0]
    assert row[header.index("barcode")] == barcode
    assert row[header.index("sku")] == sku
    # No Excel formula workaround and no apostrophe prefix.
    assert not row[header.index("barcode")].startswith(("=", "'"))
    assert not row[header.index("sku")].startswith(("=", "'"))


# ---------------------------------------------------------------------------
# Round trips: export → import unchanged must be a no-op
# ---------------------------------------------------------------------------


def test_xlsx_round_trip_preserves_identifiers_without_changes(
    client, admin_headers, db
):
    created = [
        _create_product(
            client, admin_headers, name=f"Produit {index}", barcode=barcode,
            sku=sku,
        )
        for index, (barcode, sku) in enumerate(IDENTIFIERS)
    ]

    exported = _export(client, admin_headers)
    preview = _import(client, admin_headers, exported, "products.xlsx", dry_run=True)

    assert preview["failed"] == 0
    assert preview["created"] == 0
    assert preview["invalid"] == 0
    assert preview["updated"] == len(created)
    assert preview["unchanged"] == len(created)
    for row in preview["rows"]:
        # The ticket's criterion: no false barcode/SKU modification.
        assert _changed_fields(row) == set(), row

    applied = _import(
        client, admin_headers, exported, "products.xlsx", dry_run=False
    )
    assert applied["failed"] == 0
    for product in created:
        db.expire_all()
        stored = db.get(Product, uuid.UUID(product["id"]))
        assert stored.barcode == product["barcode"]
        assert stored.sku == product["sku"]


def test_csv_round_trip_preserves_identifiers_without_changes(
    client, admin_headers, db
):
    product = _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    exported = _export(client, admin_headers, "csv")

    preview = _import(client, admin_headers, exported, "products.csv", dry_run=True)
    assert preview["failed"] == 0
    assert preview["updated"] == 1
    assert _changed_fields(preview["rows"][0]) == set()

    applied = _import(
        client, admin_headers, exported, "products.csv", dry_run=False
    )
    assert applied["failed"] == 0
    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    assert stored.barcode == "0012345678901"
    assert stored.sku == "000123"


@pytest.mark.parametrize("length", [14, 15, 16, 17, 18])
def test_long_numeric_barcodes_round_trip(client, admin_headers, db, length):
    barcode = "9" + "0123456789" * 2
    barcode = barcode[:length].ljust(length, "7")
    product = _create_product(
        client, admin_headers, barcode=barcode, sku=f"REF{length}"
    )
    exported = _export(client, admin_headers)
    preview = _import(
        client, admin_headers, exported, "products.xlsx", dry_run=True
    )
    assert preview["failed"] == 0
    assert _changed_fields(preview["rows"][0]) == set()
    assert preview["rows"][0]["barcode"] == barcode

    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).barcode == barcode


# ---------------------------------------------------------------------------
# CSV opened and saved by Excel: leading zeros dropped
# ---------------------------------------------------------------------------
#
# Excel turns ``0012345678901`` into ``12345678901`` when it opens and
# saves a CSV, and a CSV has no cell types to prove it. The importer
# flags a row whose imported identifier is the stored identifier without
# its leading zeros: it is reported for review, never applied, and the
# zeros are never restored automatically.


def test_csv_leading_zero_loss_is_flagged_not_applied(
    client, admin_headers, db
):
    product = _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    header, rows = _csv_rows(_export(client, admin_headers, "csv"))
    rows[0][header.index("barcode")] = "12345678901"  # Excel drops the zero
    rows[0][header.index("sku")] = "123"
    damaged = _write_csv(header, rows)

    preview = _import(
        client, admin_headers, damaged, "products.csv", dry_run=True
    )
    assert preview["updated"] == 0
    assert preview["failed"] == 1
    assert preview["invalid"] == 1
    messages = " ".join(preview["rows"][0]["messages"]).lower()
    assert "leading zeros" in messages
    assert "cannot be recovered" in messages
    assert "barcode" in messages and "sku" in messages
    # The limitation is stated where the operator sees it.
    assert ".xlsx" in messages

    applied = _import(
        client, admin_headers, damaged, "products.csv", dry_run=False
    )
    assert applied["updated"] == 0
    assert applied["failed"] == 1

    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    # Nothing overwritten, nothing "restored" by guessing.
    assert stored.barcode == "0012345678901"
    assert stored.sku == "000123"


def test_csv_unchanged_leading_zero_identifiers_report_no_changes(
    client, admin_headers
):
    _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    exported = _export(client, admin_headers, "csv")
    preview = _import(
        client, admin_headers, exported, "products.csv", dry_run=True
    )
    assert preview["failed"] == 0
    assert preview["unchanged"] == 1
    assert _changed_fields(preview["rows"][0]) == set()


def test_csv_genuine_identifier_edit_is_applied(client, admin_headers, db):
    """A real edit (digits differ) is still applied, zeros included."""
    product = _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    header, rows = _csv_rows(_export(client, admin_headers, "csv"))
    rows[0][header.index("barcode")] = "0012345678902"
    rows[0][header.index("sku")] = "000124"
    edited = _write_csv(header, rows)

    preview = _import(
        client, admin_headers, edited, "products.csv", dry_run=True
    )
    assert preview["failed"] == 0
    changes = {
        change["field"]: change for change in preview["rows"][0]["changes"]
    }
    assert changes["barcode"]["new"] == "0012345678902"
    assert changes["sku"]["new"] == "000124"

    applied = _import(
        client, admin_headers, edited, "products.csv", dry_run=False
    )
    assert applied["updated"] == 1
    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    assert stored.barcode == "0012345678902"
    assert stored.sku == "000124"


def test_csv_edit_on_identifier_without_leading_zeros_is_applied(
    client, admin_headers
):
    _create_product(
        client, admin_headers, barcode="6123456789012", sku="SKU7"
    )
    header, rows = _csv_rows(_export(client, admin_headers, "csv"))
    rows[0][header.index("barcode")] = "6123456789013"
    edited = _write_csv(header, rows)

    preview = _import(
        client, admin_headers, edited, "products.csv", dry_run=True
    )
    assert preview["failed"] == 0
    changes = {
        change["field"]: change for change in preview["rows"][0]["changes"]
    }
    assert changes["barcode"]["new"] == "6123456789013"


def test_csv_long_identifier_import_warns_about_excel_rounding(
    client, admin_headers
):
    """16+ digit CSV identifiers get the documented warning, XLSX does not."""
    _create_product(
        client, admin_headers, barcode="123456789012345678"
    )
    csv_preview = _import(
        client,
        admin_headers,
        _export(client, admin_headers, "csv"),
        "products.csv",
        dry_run=True,
    )
    assert csv_preview["failed"] == 0
    warnings = " ".join(csv_preview["warnings"]).lower()
    assert "15 digits" in warnings
    assert "xlsx" in warnings

    xlsx_preview = _import(
        client,
        admin_headers,
        _export(client, admin_headers),
        "products.xlsx",
        dry_run=True,
    )
    assert "15 digits" not in " ".join(xlsx_preview["warnings"]).lower()


@pytest.mark.parametrize("length", [13, 14, 16, 18])
def test_csv_long_numeric_identifiers_round_trip(
    client, admin_headers, db, length
):
    barcode = ("9" + "0123456789" * 2)[:length].ljust(length, "7")
    product = _create_product(
        client, admin_headers, barcode=barcode, sku=f"R{length}"
    )
    exported = _export(client, admin_headers, "csv")
    preview = _import(
        client, admin_headers, exported, "products.csv", dry_run=True
    )
    assert preview["failed"] == 0
    assert _changed_fields(preview["rows"][0]) == set()
    assert preview["rows"][0]["barcode"] == barcode

    db.expire_all()
    assert db.get(Product, uuid.UUID(product["id"])).barcode == barcode


# ---------------------------------------------------------------------------
# Damaged workbooks: reported, never guessed
# ---------------------------------------------------------------------------


def test_numeric_barcode_that_lost_leading_zeros_is_reported(
    client, admin_headers, db
):
    product = _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    workbook, sheet = _open_sheet(_export(client, admin_headers))
    row = _row_for(sheet, product["id"])
    columns = _columns(sheet)
    # What Microsoft Excel does to "0012345678901" in a General cell.
    sheet.cell(row, columns["barcode"]).value = 12345678901
    sheet.cell(row, columns["barcode"]).number_format = "0"
    damaged = _save(sheet)
    workbook.close()

    preview = _import(
        client, admin_headers, damaged, "products.xlsx", dry_run=True
    )
    assert preview["updated"] == 0
    assert preview["failed"] == 1
    message = " ".join(preview["rows"][0]["messages"]).lower()
    assert "leading zeros" in message
    assert "cannot be recovered" in message

    db.expire_all()
    assert (
        db.get(Product, uuid.UUID(product["id"])).barcode == "0012345678901"
    )


def test_numeric_barcode_beyond_excel_precision_is_reported(
    client, admin_headers
):
    product = _create_product(
        client, admin_headers, barcode="12345678901234567", sku="SKU-1"
    )
    workbook, sheet = _open_sheet(_export(client, admin_headers))
    row = _row_for(sheet, product["id"])
    columns = _columns(sheet)
    # A number cell cannot hold 17 digits: Excel rounds from digit 16 on.
    sheet.cell(row, columns["barcode"]).value = 12345678901234567
    sheet.cell(row, columns["barcode"]).number_format = "0"
    damaged = _save(sheet)
    workbook.close()

    preview = _import(
        client, admin_headers, damaged, "products.xlsx", dry_run=True
    )
    assert preview["updated"] == 0
    assert preview["failed"] == 1
    message = " ".join(preview["rows"][0]["messages"]).lower()
    assert "15 significant digits" in message


def test_identifier_that_merely_contains_e_is_not_treated_as_damage(
    client, admin_headers
):
    """Only a real exponent shape is refused; ``12E34`` is a valid code."""
    _create_product(client, admin_headers, barcode="12E34", sku="9E1")
    exported = _export(client, admin_headers, "csv")
    preview = _import(client, admin_headers, exported, "products.csv", dry_run=True)
    assert preview["failed"] == 0
    assert _changed_fields(preview["rows"][0]) == set()
    assert preview["rows"][0]["barcode"] == "12E34"


def test_scientific_notation_barcode_in_csv_is_reported(client, admin_headers):
    _create_product(client, admin_headers, barcode="6135390000000")
    header, rows = _csv_rows(_export(client, admin_headers, "csv"))
    rows[0][header.index("barcode")] = "6.13539E+12"

    preview = _import(
        client,
        admin_headers,
        _write_csv(header, rows),
        "products.csv",
        dry_run=True,
    )
    assert preview["updated"] == 0
    assert preview["failed"] == 1
    message = " ".join(preview["rows"][0]["messages"]).lower()
    assert "scientific notation" in message


def test_text_cell_without_leading_zeros_is_a_real_edit(client, admin_headers):
    """A genuine text edit is still applied — only number cells are refused."""
    product = _create_product(
        client, admin_headers, barcode="0012345678901", sku="000123"
    )
    workbook, sheet = _open_sheet(_export(client, admin_headers))
    row = _row_for(sheet, product["id"])
    columns = _columns(sheet)
    cell = sheet.cell(row, columns["barcode"])
    cell.value = "0012345678902"  # text cell: an operator's edit
    cell.number_format = "@"
    edited = _save(sheet)
    workbook.close()

    preview = _import(
        client, admin_headers, edited, "products.xlsx", dry_run=True
    )
    assert preview["failed"] == 0
    changes = {
        change["field"]: change for change in preview["rows"][0]["changes"]
    }
    assert changes["barcode"]["new"] == "0012345678902"


# ---------------------------------------------------------------------------
# Matching order is untouched: product_id → barcode → SKU
# ---------------------------------------------------------------------------


def test_matching_order_stays_id_then_barcode_then_sku(client, admin_headers):
    by_id = _create_product(
        client, admin_headers, name="Par identifiant",
        barcode="7000000000001", sku="SKU-A",
    )
    by_barcode = _create_product(
        client, admin_headers, name="Par code-barres",
        barcode="7000000000002", sku="SKU-B",
    )
    by_sku = _create_product(
        client, admin_headers, name="Par reference",
        barcode="7000000000003", sku="SKU-C",
    )

    workbook, sheet = _open_sheet(_export(client, admin_headers))
    columns = _columns(sheet)
    id_row = _row_for(sheet, by_id["id"])
    barcode_row = _row_for(sheet, by_barcode["id"])
    sku_row = _row_for(sheet, by_sku["id"])
    sheet.cell(id_row, columns["name"]).value = "Renomme par id"
    sheet.cell(barcode_row, columns["name"]).value = "Renomme par barcode"
    sheet.cell(barcode_row, columns["product_id"]).value = None
    sheet.cell(sku_row, columns["name"]).value = "Renomme par sku"
    sheet.cell(sku_row, columns["product_id"]).value = None
    sheet.cell(sku_row, columns["barcode"]).value = None
    edited = _save(sheet)
    workbook.close()

    preview = _import(
        client, admin_headers, edited, "products.xlsx", dry_run=True
    )
    assert preview["failed"] == 0
    assert preview["created"] == 0
    resolved = {
        row["name"]: row["product_id"] for row in preview["rows"]
    }
    assert resolved["Renomme par id"] == by_id["id"]
    assert resolved["Renomme par barcode"] == by_barcode["id"]
    assert resolved["Renomme par sku"] == by_sku["id"]


# ---------------------------------------------------------------------------
# XLSX is the default format (the only one the UI offers)
# ---------------------------------------------------------------------------


def test_export_defaults_to_xlsx(client, admin_headers):
    """A request that names no format gets the workbook, not a CSV."""
    _create_product(client, admin_headers, barcode="8800000000001")
    resp = client.post(
        "/api/v1/products/export", json={"scope": "all"}, headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert resp.headers["content-type"].startswith(XLSX_MEDIA)
    assert resp.headers["content-disposition"].endswith('.xlsx"')
    workbook, _ = _open_sheet(resp.content)
    workbook.close()


def test_template_defaults_to_xlsx(client, admin_headers):
    """The template follows the same default (XLSX unless asked otherwise)."""
    resp = client.get("/api/v1/products/import/template", headers=admin_headers)
    assert resp.status_code == 200, resp.text
    assert resp.headers["content-type"].startswith(XLSX_MEDIA)
    assert resp.headers["content-disposition"].endswith('.xlsx"')
    workbook = load_workbook(io.BytesIO(resp.content), read_only=True)
    try:
        assert workbook.worksheets[0].title == "Products"
    finally:
        workbook.close()


# ---------------------------------------------------------------------------
# The Instructions sheet explains the identifier rule in every locale
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("locale", ["en", "fr", "ar"])
def test_instructions_sheet_explains_text_identifiers(
    client, admin_headers, locale
):
    """The workbook itself tells the operator not to make barcode / SKU
    numeric, in the language the export was requested in."""
    _create_product(client, admin_headers, barcode="0012345678901")
    workbook = load_workbook(
        io.BytesIO(_export_locale(client, admin_headers, locale))
    )
    try:
        instructions = workbook.worksheets[1]
        text = " ".join(
            str(cell.value)
            for row in instructions.iter_rows()
            for cell in row
            if cell.value is not None
        )
    finally:
        workbook.close()

    assert "barcode" in text
    assert "sku" in text.lower()
    # "stored as text" / "TEXTE" / Arabic \u0646\u0635 and "@" (the cell format)
    assert "@" in text
    assert {
        "en": "stored as TEXT",
        "fr": "stockes en TEXTE",
        "ar": "\u0643\u0646\u0635",
    }[locale] in text
    # And it warns against converting the columns to numbers.
    assert {
        "en": "Do not convert these columns to numbers",
        "fr": "Ne convertissez pas ces colonnes en nombres",
        "ar": "\u0623\u0631\u0642\u0627\u0645",
    }[locale] in text
