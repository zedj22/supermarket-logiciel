"""Reports → Sales Receipts history tests.

Isolated SQLite in-memory database only (no development/production DB is
touched). Covers: date filters/boundaries, complete pagination with stable
ordering and unique tie-breaker, search (receipt/customer/phone/product/
barcode/SKU, Arabic/French), detail accuracy + snapshots, profit with
returns/voids, permission restrictions, customer-print data separation
and read-only behaviour.
"""

from __future__ import annotations

import uuid
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, func, select
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Product
from app.models.inventory import InventoryMovement
from app.models.party import Customer
from app.models.sale import Sale
from app.printing.document_data import DocumentData, build_sale_document
from app.schemas.sale import SaleResponse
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
    service.create_user(name="Cashier Ali", pin="3333", role_names=["cashier"])
    session.commit()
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
        with TestClient(app, raise_server_exceptions=False) as c:
            yield c
    finally:
        app.dependency_overrides.clear()


def _login(client: TestClient, full_name: str, pin: str) -> dict:
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == full_name)
    resp = client.post("/api/v1/auth/login", json={"user_id": user_id, "pin": pin})
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


@pytest.fixture()
def admin(client):
    return _login(client, "Admin", "1234")


@pytest.fixture()
def cashier(client):
    return _login(client, "Cashier Ali", "3333")


_seq = {"n": 0}


ALGIERS = ZoneInfo("Africa/Algiers")


def _today() -> date:
    """Today's calendar date in the store timezone (default Africa/Algiers)."""
    return datetime.now(ALGIERS).date()


def _product(client, headers, **overrides) -> dict:
    _seq["n"] += 1
    n = _seq["n"]
    payload = {
        "name": overrides.pop("name", f"Receipt Product {n}"),
        "barcode": overrides.pop("barcode", f"RC{700000 + n}"),
        "sku": overrides.pop("sku", f"SKU-{n:04d}"),
        "price": overrides.pop("price", "100.000"),
        "cost": overrides.pop("cost", "60.000"),
        "quantity": overrides.pop("quantity", "5000.000"),
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _customer(client, headers, name: str, phone: str | None = None) -> dict:
    resp = client.post(
        "/api/v1/customers",
        json={"name": name, "phone": phone},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _line(product_id: str, quantity: str = "1.000", unit_price: str = "100.000", **extra) -> dict:
    item = {
        "product_id": product_id,
        "quantity": quantity,
        "unit_price": unit_price,
        "line_discount": "0.000",
    }
    item.update(extra)
    return item


def _sale(client, headers, items: list[dict], **overrides) -> dict:
    payload = {
        "client_request_id": str(uuid.uuid4()),
        "items": items,
        "invoice_discount": "0.000",
        "payment_method": "cash",
        "paid": "0.000",
        "device_id": "POS-1",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/sales", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _params(**kwargs) -> dict:
    day = kwargs.pop("day", _today())
    payload = {"date_from": day.isoformat(), "date_to": day.isoformat()}
    payload.update(kwargs)
    return payload


def _receipts(client, headers, **kwargs) -> dict:
    day = kwargs.pop("day", _today())
    resp = client.get(
        "/api/v1/reports/receipts",
        params=_params(day=day, **kwargs),
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


# ── Listing, pagination, ordering ─────────────────────────────────────────


def test_empty_date_range_returns_zero_receipts(client, admin):
    body = _receipts(client, admin, day=_today() - timedelta(days=3))
    assert body["items"] == []
    assert body["total"] == 0
    assert body["pages"] == 0


def test_single_receipt_row_fields(client, admin):
    product = _product(client, admin, name="Solo Widget", price="100.000", cost="60.000")
    customer = _customer(client, admin, "Solo Customer", "0555123456")
    sale = _sale(
        client,
        admin,
        [_line(product["id"], quantity="2.000")],
        paid="200.000",
        customer_id=customer["id"],
    )
    body = _receipts(client, admin)
    assert body["total"] == 1
    row = body["items"][0]
    assert row["sale_id"] == sale["id"]
    assert row["invoice_number"] == sale["invoice_number"]
    assert row["customer_name"] == "Solo Customer"
    assert row["customer_phone"] == "0555123456"
    assert row["product_count"] == 1
    assert Decimal(row["total_quantity"]) == Decimal("2.000")
    assert Decimal(row["total"]) == Decimal("200.000")
    assert Decimal(row["discounts"]) == Decimal("0.000")
    assert row["status"] == "completed"
    assert row["payment_status"] == "paid"
    assert row["has_returns"] is False
    # Internal profit: revenue 200 - cogs 120 = 80; markup 80/120 = 66.66%
    assert row["profit_available"] is True
    assert Decimal(row["cogs"]) == Decimal("120.000")
    assert Decimal(row["gross_profit"]) == Decimal("80.000")
    assert Decimal(str(row["margin_pct"])) == Decimal("66.66")


def test_pagination_reaches_every_receipt_without_duplicates(client, admin):
    product = _product(client, admin)
    created = []
    for i in range(7):
        created.append(
            _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
        )
    seen: list[str] = []
    page = 1
    while True:
        body = _receipts(client, admin, page=page, page_size=3)
        assert body["total"] == 7
        assert body["pages"] == 3
        for row in body["items"]:
            seen.append(row["sale_id"])
        if page >= body["pages"]:
            break
        page += 1
    assert len(seen) == 7
    assert len(set(seen)) == 7
    assert set(seen) == set(created)


def test_stable_ordering_with_identical_timestamps(client, admin, db):
    product = _product(client, admin)
    stamp = datetime(2026, 6, 10, 12, 0, 0, tzinfo=timezone.utc)
    ids = []
    for _ in range(5):
        sale = _sale(client, admin, [_line(product["id"])], paid="100.000")
        ids.append(sale["id"])
    for sid in ids:
        row = db.get(Sale, uuid.UUID(sid))
        row.sale_date = stamp
    db.commit()

    body = _receipts(client, admin, day=date(2026, 6, 10), page=1, page_size=5)
    order = [r["sale_id"] for r in body["items"]]
    assert sorted(order) == sorted(ids)
    assert len(set(order)) == 5

    # Ascending sort is the exact reverse of the same total order.
    asc = _receipts(
        client, admin, day=date(2026, 6, 10), page=1, page_size=5, sort="date_asc"
    )
    assert [r["sale_id"] for r in asc["items"]] == list(reversed(order))


def test_many_receipts_are_all_reachable(client, admin):
    product = _product(client, admin)
    created = set()
    for i in range(60):
        created.add(
            _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
        )
    seen: list[str] = []
    page = 1
    while True:
        body = _receipts(client, admin, page=page, page_size=25)
        seen.extend(r["sale_id"] for r in body["items"])
        if page >= body["pages"]:
            break
        page += 1
    assert body["total"] == 60
    assert len(seen) == 60
    assert set(seen) == created


# ── Date filters and boundaries ───────────────────────────────────────────


def test_date_range_boundaries_across_year(client, admin, db):
    product = _product(client, admin)
    dec_sale = _sale(client, admin, [_line(product["id"])], paid="100.000")
    jan_sale = _sale(client, admin, [_line(product["id"])], paid="100.000")
    # Algiers is UTC+1: 23:59:59 local Dec 31 = 22:59:59Z; local Jan 1 00:00 = 23:00Z Dec 31.
    row = db.get(Sale, uuid.UUID(dec_sale["id"]))
    row.sale_date = datetime(2025, 12, 31, 22, 59, 59, tzinfo=timezone.utc)
    row2 = db.get(Sale, uuid.UUID(jan_sale["id"]))
    row2.sale_date = datetime(2025, 12, 31, 23, 0, 0, tzinfo=timezone.utc)
    db.commit()

    dec = _receipts(
        client, admin, date_from="2025-12-01", date_to="2025-12-31"
    )
    assert dec["total"] == 1
    assert dec["items"][0]["sale_id"] == dec_sale["id"]

    jan = _receipts(client, admin, date_from="2026-01-01", date_to="2026-01-31")
    assert jan["total"] == 1
    assert jan["items"][0]["sale_id"] == jan_sale["id"]

    both = _receipts(client, admin, date_from="2025-12-31", date_to="2026-01-01")
    assert both["total"] == 2

    # Next-day exclusion: 2025-12-30 → 2025-12-30 has nothing.
    empty = _receipts(
        client, admin, date_from="2025-12-30", date_to="2025-12-30"
    )
    assert empty["total"] == 0

    bad = client.get(
        "/api/v1/reports/receipts",
        params={"date_from": "2026-01-02", "date_to": "2026-01-01"},
        headers=admin,
    )
    assert bad.status_code == 422
    assert bad.json()["error"]["code"] == "REPORT_INVALID_RANGE"


# ── Search ────────────────────────────────────────────────────────────────


def test_search_by_invoice_customer_phone_product_barcode_sku(client, admin):
    p1 = _product(
        client, admin, name="زيت الزيتون", sku="OLIVE-01", barcode="BAROLIVE001"
    )
    p2 = _product(client, admin, name="Farine Élite", sku="FAR-09", barcode="FAR12345")
    customer = _customer(client, admin, "Ahmed Benali", "0666778899")
    s1 = _sale(
        client, admin, [_line(p1["id"])], paid="100.000", customer_id=customer["id"]
    )
    s2 = _sale(client, admin, [_line(p2["id"])], paid="100.000")

    assert [r["sale_id"] for r in _receipts(client, admin, q=s1["invoice_number"])["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="ahmed")["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="0666778899")["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="الزيتون")["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="BAROLIVE001")["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="OLIVE-01")["items"]] == [s1["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="farine")["items"]] == [s2["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="Élite")["items"]] == [s2["id"]]
    assert [r["sale_id"] for r in _receipts(client, admin, q="FAR12345")["items"]] == [s2["id"]]
    assert _receipts(client, admin, q="no-such-thing-xyz")["total"] == 0
    # LIKE wildcards are escaped, never treated as patterns.
    assert _receipts(client, admin, q="%")["total"] == 0

    # Search respects the selected date range.
    earlier = _receipts(
        client, admin, day=_today() - timedelta(days=1), q=s1["invoice_number"]
    )
    assert earlier["total"] == 0


def test_search_many_matches_paginates(client, admin):
    p = _product(client, admin, name="Common Product")
    for _ in range(18):
        _sale(client, admin, [_line(p["id"])], paid="100.000")
    seen: list[str] = []
    page = 1
    while True:
        body = _receipts(client, admin, q="Common Product", page=page, page_size=5)
        assert body["total"] == 18
        seen.extend(r["sale_id"] for r in body["items"])
        if page >= body["pages"]:
            break
        page += 1
    assert len(seen) == 18
    assert len(set(seen)) == 18


# ── Detail, snapshots, profit, returns, voids ─────────────────────────────


def _detail(client, headers, sale_id: str) -> dict:
    resp = client.get(f"/api/v1/reports/receipts/{sale_id}", headers=headers)
    assert resp.status_code == 200, resp.text
    return resp.json()


def test_detail_is_historical_and_reconciles_with_reports(client, admin, db):
    product = _product(client, admin, name="Original Name", price="100.000", cost="60.000")
    customer = _customer(client, admin, "Detail Customer", "0777000111")
    sale = _sale(
        client,
        admin,
        [_line(product["id"], quantity="2.000")],
        invoice_discount="20.000",
        paid="180.000",
        customer_id=customer["id"],
        note="delivery note",
    )
    detail = _detail(client, admin, sale["id"])
    assert detail["invoice_number"] == sale["invoice_number"]
    assert detail["customer_name"] == "Detail Customer"
    assert detail["customer_phone"] == "0777000111"
    assert detail["note"] == "delivery note"
    assert detail["cashier_name"] == "Admin"
    assert len(detail["lines"]) == 1
    line = detail["lines"][0]
    assert line["product_name"] == "Original Name"
    assert line["product_sku"] == product["sku"]
    assert line["product_barcode"] == product["barcode"]
    assert Decimal(line["unit_price"]) == Decimal("100.000")
    assert Decimal(line["unit_cost"]) == Decimal("60.000")
    assert Decimal(line["quantity"]) == Decimal("2.000")
    assert Decimal(line["line_cost"]) == Decimal("120.000")

    totals = detail["totals"]
    assert Decimal(totals["subtotal"]) == Decimal("200.000")
    assert Decimal(totals["discount"]) == Decimal("20.000")
    assert Decimal(totals["total"]) == Decimal("180.000")
    assert Decimal(totals["cogs"]) == Decimal("120.000")
    assert Decimal(totals["gross_profit"]) == Decimal("60.000")
    assert totals["profit_available"] is True

    # The receipt's profit reconciles with the financial/product reports.
    fin = client.get(
        "/api/v1/reports/financial", params=_params(), headers=admin
    ).json()
    assert Decimal(fin["cogs"]) == Decimal(totals["cogs"])
    assert Decimal(fin["gross_profit"]) == Decimal(totals["gross_profit"])

    # Later catalog/cost changes never rewrite the historical receipt.
    row = db.get(Product, uuid.UUID(product["id"]))
    row.name = "Renamed Product"
    row.price = 999.0
    row.avg_cost = 999.0
    db.commit()
    after = _detail(client, admin, sale["id"])
    assert after["lines"][0]["product_name"] == "Original Name"
    assert Decimal(after["lines"][0]["unit_price"]) == Decimal("100.000")
    assert Decimal(after["lines"][0]["unit_cost"]) == Decimal("60.000")
    assert Decimal(after["totals"]["cogs"]) == Decimal("120.000")


def test_profit_is_adjusted_by_partial_return(client, admin):
    product = _product(client, admin, price="100.000", cost="60.000")
    sale = _sale(client, admin, [_line(product["id"], quantity="2.000")], paid="200.000")
    line_id = sale["lines"][0]["id"]
    ret = client.post(
        "/api/v1/returns",
        json={
            "client_request_id": str(uuid.uuid4()),
            "sale_id": sale["id"],
            "reason": "defective",
            "lines": [{"sale_line_id": line_id, "quantity": "1.000"}],
            "device_id": "POS-1",
        },
        headers=admin,
    )
    assert ret.status_code == 201, ret.text

    detail = _detail(client, admin, sale["id"])
    totals = detail["totals"]
    assert totals["returns_count"] == 1
    assert Decimal(totals["returns_total"]) == Decimal("100.000")
    assert Decimal(totals["returns_cost"]) == Decimal("60.000")
    assert Decimal(totals["net_revenue"]) == Decimal("100.000")
    assert Decimal(totals["cogs"]) == Decimal("120.000")
    assert Decimal(totals["cogs_net"]) == Decimal("60.000")
    assert Decimal(totals["gross_profit"]) == Decimal("40.000")
    assert Decimal(str(totals["margin_pct"])) == Decimal("66.66")
    line = detail["lines"][0]
    assert Decimal(line["returned_quantity"]) == Decimal("1.000")
    assert Decimal(line["returned_amount"]) == Decimal("100.000")
    assert Decimal(line["returned_cost"]) == Decimal("60.000")
    assert Decimal(line["line_gross_profit"]) == Decimal("40.000")

    row = _receipts(client, admin)["items"][0]
    assert row["has_returns"] is True
    assert row["returns_count"] == 1
    assert Decimal(row["returns_total"]) == Decimal("100.000")
    assert Decimal(row["gross_profit"]) == Decimal("40.000")


def test_margin_pct_is_markup_on_cost_not_revenue_margin(client, admin):
    # price 150, cost 100 → profit 50. Markup on cost = 50 / 100 = 50.00%.
    # Gross margin on revenue would be 50 / 150 = 33.33% — must NOT appear.
    product = _product(client, admin, price="150.000", cost="100.000")
    sale = _sale(client, admin, [_line(product["id"])], paid="150.000")

    row = _receipts(client, admin)["items"][0]
    assert Decimal(str(row["margin_pct"])) == Decimal("50.00")
    assert Decimal(row["gross_profit"]) == Decimal("50.000")

    detail = _detail(client, admin, sale["id"])
    totals = detail["totals"]
    assert Decimal(str(totals["margin_pct"])) == Decimal("50.00")
    assert Decimal(str(detail["lines"][0]["line_margin_pct"])) == Decimal("50.00")


def test_pack_receipt_counts_one_product_and_reconciles_cogs(client, admin):
    a = _product(client, admin, name="Pack Component A", cost="10.000", price="15.000")
    b = _product(client, admin, name="Pack Component B", cost="20.000", price="25.000")
    pack_resp = client.post(
        "/api/v1/packs",
        json={
            "name": "Bundle Pack",
            "barcode": "RC-BUNDLE-001",
            "price": "100.000",
            "components": [
                {"product_id": a["id"], "quantity": "2.000"},
                {"product_id": b["id"], "quantity": "1.000"},
            ],
        },
        headers=admin,
    )
    assert pack_resp.status_code == 201, pack_resp.text
    pack = pack_resp.json()
    sale = _sale(
        client,
        admin,
        [{"pack_id": pack["id"], "quantity": "1.000", "unit_price": "100.000"}],
        paid="100.000",
    )

    # One pack is one charged product (component lines are not charged).
    row = _receipts(client, admin)["items"][0]
    assert row["product_count"] == 1
    assert Decimal(row["total_quantity"]) == Decimal("1.000")
    # COGS = 2 * 10 + 1 * 20 = 40; profit = 100 - 40 = 60; markup = 150.00%.
    assert Decimal(row["cogs"]) == Decimal("40.000")
    assert Decimal(row["gross_profit"]) == Decimal("60.000")
    assert Decimal(str(row["margin_pct"])) == Decimal("150.00")

    detail = _detail(client, admin, sale["id"])
    totals = detail["totals"]
    assert Decimal(totals["cogs"]) == Decimal("40.000")
    assert Decimal(totals["gross_profit"]) == Decimal("60.000")
    assert sum(
        (Decimal(line["line_cost"]) for line in detail["lines"]), Decimal("0")
    ) == Decimal("40.000")
    assert sum(
        (Decimal(line["line_gross_profit"]) for line in detail["lines"]), Decimal("0")
    ) == Decimal("60.000")

    fin = client.get("/api/v1/reports/financial", params=_params(), headers=admin).json()
    assert Decimal(fin["cogs"]) == Decimal("40.000")
    assert Decimal(fin["gross_profit"]) == Decimal("60.000")


def test_voided_receipt_has_no_profit_and_void_indicator(client, admin):
    product = _product(client, admin)
    sale = _sale(client, admin, [_line(product["id"])], paid="100.000")
    void = client.post(
        f"/api/v1/sales/{sale['id']}/void",
        json={"reason": "wrong item"},
        headers=admin,
    )
    assert void.status_code == 200, void.text

    row = _receipts(client, admin, status="all")["items"][0]
    assert row["status"] == "void"
    assert row["profit_available"] is False
    assert row["gross_profit"] is None
    assert row["margin_pct"] is None
    assert row["void_reason"] == "wrong item"

    detail = _detail(client, admin, sale["id"])
    assert detail["status"] == "void"
    assert detail["voided_by_name"] == "Admin"
    assert detail["totals"]["profit_available"] is False
    assert detail["totals"]["gross_profit"] is None
    assert detail["lines"][0]["line_gross_profit"] is None


def test_custom_line_marks_profit_as_partial(client, admin):
    product = _product(client, admin)
    sale = _sale(
        client,
        admin,
        [
            _line(product["id"]),
            {"custom_name": "Mystery Item", "quantity": "1.000", "unit_price": "50.000"},
        ],
        paid="150.000",
    )
    detail = _detail(client, admin, sale["id"])
    assert detail["totals"]["profit_partial"] is True
    assert detail["totals"]["profit_available"] is True


# ── Permissions + strict customer-print separation ────────────────────────


def test_cashier_cannot_read_receipts_or_profit(client, admin, cashier):
    product = _product(client, admin)
    sale = _sale(client, admin, [_line(product["id"])], paid="100.000")

    list_resp = client.get(
        "/api/v1/reports/receipts", params=_params(), headers=cashier
    )
    assert list_resp.status_code == 403, list_resp.text
    detail_resp = client.get(
        f"/api/v1/reports/receipts/{sale['id']}", headers=cashier
    )
    assert detail_resp.status_code == 403, detail_resp.text
    # No internal cost/profit leaks in the denied body.
    assert "gross_profit" not in list_resp.text
    assert "gross_profit" not in detail_resp.text


def _all_strings(value) -> list[str]:
    if isinstance(value, DocumentData):
        out: list[str] = []
        for field_name in value.__dataclass_fields__:
            out.extend(_all_strings(getattr(value, field_name)))
        return out
    if isinstance(value, (list, tuple)):
        out = []
        for item in value:
            out.extend(_all_strings(item))
        return out
    if hasattr(value, "__dataclass_fields__"):
        out = []
        for field_name in value.__dataclass_fields__:
            out.extend(_all_strings(getattr(value, field_name)))
        return out
    if isinstance(value, str):
        return [value]
    return []


def test_customer_print_document_excludes_cost_and_profit(client, admin):
    product = _product(client, admin, name="Print Item", price="100.000", cost="77.777")
    sale = _sale(client, admin, [_line(product["id"], quantity="1.000")], paid="100.000")

    detail = _detail(client, admin, sale["id"])
    # Admin detail DOES carry the internal values…
    assert Decimal(detail["lines"][0]["unit_cost"]) == Decimal("77.777")
    assert Decimal(detail["totals"]["cogs"]) == Decimal("77.777")
    assert Decimal(detail["totals"]["gross_profit"]) == Decimal("22.223")

    # …while the customer print builder consumes the plain SaleResponse and
    # omits every internal field. Only the customer-facing sale document is
    # built by the print service (document_type="sale").
    sale_resp = SaleResponse.model_validate(
        client.get(f"/api/v1/sales/{sale['id']}", headers=admin).json()
    )
    assert Decimal(str(sale_resp.lines[0].unit_cost)) == Decimal("77.777")
    doc = build_sale_document(sale_resp, locale="en")
    text = " ".join(_all_strings(doc)).lower()
    assert "77.777" not in text
    assert "22.223" not in text
    assert "unit_cost" not in text
    assert "gross_profit" not in text
    assert "profit" not in text
    assert "margin" not in text

    # The real print endpoint renders the customer PDF and never mutates.
    resp = client.post(
        "/api/v1/print",
        json={
            "document_type": "sale",
            "document_id": sale["id"],
            "paper": "80mm",
            "locale": "en",
        },
        headers=admin,
    )
    assert resp.status_code == 200, resp.text
    assert resp.headers["content-type"].startswith("application/pdf")
    assert resp.content.startswith(b"%PDF")


def test_viewing_and_printing_do_not_mutate_data(client, admin, db):
    product = _product(client, admin, price="100.000", cost="60.000")
    customer = _customer(client, admin, "Stable Customer")
    sale = _sale(
        client,
        admin,
        [_line(product["id"], quantity="2.000")],
        paid="100.000",
        payment_method="partial",
        customer_id=customer["id"],
    )

    def snapshot():
        sale_row = db.get(Sale, uuid.UUID(sale["id"]))
        db.expire_all()
        sale_row = db.get(Sale, uuid.UUID(sale["id"]))
        prod = db.get(Product, uuid.UUID(product["id"]))
        cust = db.get(Customer, uuid.UUID(customer["id"]))
        return (
            db.scalar(select(func.count(Sale.id))),
            sale_row.total,
            sale_row.paid,
            sale_row.status,
            prod.quantity,
            prod.avg_cost,
            cust.balance,
            db.scalar(select(func.count(InventoryMovement.id))),
        )

    before = snapshot()
    _receipts(client, admin)
    _detail(client, admin, sale["id"])
    print_resp = client.post(
        "/api/v1/print",
        json={
            "document_type": "sale",
            "document_id": sale["id"],
            "paper": "80mm",
            "locale": "fr",
        },
        headers=admin,
    )
    assert print_resp.status_code == 200
    after = snapshot()
    assert after == before


# ── Store-timezone (Africa/Algiers) date filtering ────────────────────────


def _set_sale_date(db, sale_id: str, moment: datetime) -> None:
    row = db.get(Sale, uuid.UUID(sale_id))
    row.sale_date = moment
    db.commit()


def _ids(body: dict) -> set[str]:
    return {r["sale_id"] for r in body["items"]}


def test_local_day_half_open_window_includes_start_and_excludes_next_midnight(
    client, admin, db
):
    product = _product(client, admin)
    ids = {}
    for name in (
        "before",
        "start",
        "mid1",
        "mid2",
        "end",
        "after",
    ):
        ids[name] = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    # Algiers = UTC+1. Local day 2026-06-10 = [2026-06-09 23:00Z, 2026-06-10 23:00Z).
    _set_sale_date(db, ids["before"], datetime(2026, 6, 9, 22, 59, 59, tzinfo=timezone.utc))
    _set_sale_date(db, ids["start"], datetime(2026, 6, 9, 23, 0, 0, tzinfo=timezone.utc))
    _set_sale_date(db, ids["mid1"], datetime(2026, 6, 10, 9, 30, 0, tzinfo=timezone.utc))
    _set_sale_date(db, ids["mid2"], datetime(2026, 6, 10, 22, 59, 59, tzinfo=timezone.utc))
    _set_sale_date(db, ids["end"], datetime(2026, 6, 10, 23, 0, 0, tzinfo=timezone.utc))
    _set_sale_date(db, ids["after"], datetime(2026, 6, 11, 5, 0, 0, tzinfo=timezone.utc))

    body = _receipts(client, admin, day=date(2026, 6, 10))
    assert body["total"] == 3
    assert _ids(body) == {ids["start"], ids["mid1"], ids["mid2"]}

    # The exact next-local-midnight receipt belongs to the next day, not this one.
    next_day = _receipts(client, admin, day=date(2026, 6, 11))
    assert ids["end"] in _ids(next_day)
    assert ids["after"] in _ids(next_day)
    assert ids["start"] not in _ids(next_day)

    # Custom range includes the end day in full and excludes the day after it.
    custom = _receipts(
        client, admin, date_from="2026-06-10", date_to="2026-06-11"
    )
    assert _ids(custom) == {
        ids["start"],
        ids["mid1"],
        ids["mid2"],
        ids["end"],
        ids["after"],
    }


def test_multiple_receipts_same_local_day_all_returned(client, admin, db):
    product = _product(client, admin)
    created = []
    for minute in (0, 15, 30, 45):
        sid = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
        _set_sale_date(
            db, sid, datetime(2026, 7, 4, 10, minute, 0, tzinfo=timezone.utc)
        )
        created.append(sid)
    body = _receipts(client, admin, day=date(2026, 7, 4), sort="date_asc")
    assert body["total"] == 4
    assert len(body["items"]) == 4
    assert _ids(body) == set(created)


def test_midnight_month_and_year_transitions_use_local_day(client, admin, db):
    product = _product(client, admin)
    # Local Jun 30 23:30 = 22:30Z Jun 30; local Jul 1 00:30 = 23:30Z Jun 30.
    june = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    july = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    _set_sale_date(db, june, datetime(2026, 6, 30, 22, 30, 0, tzinfo=timezone.utc))
    _set_sale_date(db, july, datetime(2026, 6, 30, 23, 30, 0, tzinfo=timezone.utc))
    # Local Dec 31 23:30 = 22:30Z Dec 31; local Jan 1 00:30 = 23:30Z Dec 31.
    dec = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    jan = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    _set_sale_date(db, dec, datetime(2025, 12, 31, 22, 30, 0, tzinfo=timezone.utc))
    _set_sale_date(db, jan, datetime(2025, 12, 31, 23, 30, 0, tzinfo=timezone.utc))

    june_body = _receipts(client, admin, date_from="2026-06-01", date_to="2026-06-30")
    july_body = _receipts(client, admin, date_from="2026-07-01", date_to="2026-07-31")
    assert _ids(june_body) == {june}
    assert _ids(july_body) == {july}

    dec_body = _receipts(client, admin, date_from="2025-12-01", date_to="2025-12-31")
    jan_body = _receipts(client, admin, date_from="2026-01-01", date_to="2026-01-31")
    assert _ids(dec_body) == {dec}
    assert _ids(jan_body) == {jan}


def test_africa_algiers_conversion_and_explicit_tz_override(client, admin, db):
    product = _product(client, admin)
    sale = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    # Real-world case: 00:02 local Oct 18 in Algiers is 23:02Z Oct 17.
    _set_sale_date(db, sale, datetime(2026, 10, 17, 23, 2, 41, tzinfo=timezone.utc))

    algiers_day = _receipts(client, admin, day=date(2026, 10, 18), tz="Africa/Algiers")
    assert algiers_day["total"] == 1
    assert _ids(algiers_day) == {sale}
    # Default timezone is the store timezone (Africa/Algiers).
    assert _ids(_receipts(client, admin, day=date(2026, 10, 18))) == {sale}
    assert _receipts(client, admin, day=date(2026, 10, 17))["total"] == 0

    # Explicit UTC interpretation resolves the same instant to Oct 17 instead.
    utc_prev = _receipts(client, admin, day=date(2026, 10, 17), tz="UTC")
    utc_next = _receipts(client, admin, day=date(2026, 10, 18), tz="UTC")
    assert _ids(utc_prev) == {sale}
    assert utc_next["total"] == 0

    bad = client.get(
        "/api/v1/reports/receipts",
        params={"date_from": "2026-10-18", "date_to": "2026-10-18", "tz": "Not/AZone"},
        headers=admin,
    )
    assert bad.status_code == 422
    assert bad.json()["error"]["code"] == "REPORT_INVALID_TIMEZONE"


def test_empty_local_day_returns_no_receipts(client, admin, db):
    product = _product(client, admin)
    sale = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
    _set_sale_date(db, sale, datetime(2026, 8, 5, 12, 0, 0, tzinfo=timezone.utc))
    body = _receipts(client, admin, day=date(2026, 8, 6))
    assert body["items"] == []
    assert body["total"] == 0
    assert body["pages"] == 0


def test_search_and_local_date_filter_work_together(client, admin, db):
    product = _product(client, admin, name="Boundary Widget")
    customer = _customer(client, admin, "Boundary Buyer")
    in_range = _sale(
        client,
        admin,
        [_line(product["id"])],
        paid="100.000",
        customer_id=customer["id"],
    )["id"]
    out_range = _sale(
        client,
        admin,
        [_line(product["id"])],
        paid="100.000",
        customer_id=customer["id"],
    )["id"]
    _set_sale_date(db, in_range, datetime(2026, 9, 1, 23, 30, 0, tzinfo=timezone.utc))
    _set_sale_date(db, out_range, datetime(2026, 9, 1, 22, 30, 0, tzinfo=timezone.utc))

    body = _receipts(client, admin, day=date(2026, 9, 2), q="boundary")
    assert body["total"] == 1
    assert _ids(body) == {in_range}
    assert _receipts(client, admin, day=date(2026, 9, 2), q="nomatch")["total"] == 0


def test_pagination_counts_follow_changed_local_date_range(client, admin, db):
    product = _product(client, admin)
    first_day = []
    for hour in (8, 9, 10, 11, 12):
        sid = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
        _set_sale_date(db, sid, datetime(2026, 5, 3, hour, 0, 0, tzinfo=timezone.utc))
        first_day.append(sid)
    second_day = []
    for hour in (8, 9):
        sid = _sale(client, admin, [_line(product["id"])], paid="100.000")["id"]
        _set_sale_date(db, sid, datetime(2026, 5, 4, hour, 0, 0, tzinfo=timezone.utc))
        second_day.append(sid)

    page1 = _receipts(
        client, admin, day=date(2026, 5, 3), page=1, page_size=2
    )
    assert page1["total"] == 5
    assert page1["pages"] == 3
    assert page1["page"] == 1

    # Changing the range resets totals/pages for page 1 of the new range.
    changed = _receipts(
        client, admin, day=date(2026, 5, 4), page=1, page_size=2
    )
    assert changed["total"] == 2
    assert changed["pages"] == 1
    assert _ids(changed) == set(second_day)
    assert set(first_day).isdisjoint(_ids(changed))
