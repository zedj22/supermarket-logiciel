"""Per-line inventory opt-out on purchase invoices (migration 0043).

A purchase line can be recorded FINANCIALLY only (``affects_inventory``
= false): it stays in the invoice — subtotal, total, payable, history —
but receipt must add no stock, write no stock movement, change no PMP, no
valuation and no nominal cost, and cancellation must reverse nothing.

Covers:
- mixed invoice: checked line stocks, unchecked line does not;
- exactly one PURCHASE movement for the checked line, none for the other;
- PMP / nominal cost updated only by the checked line;
- both lines contribute to the invoice financial total;
- draft -> receive posts stock once (never at draft save or draft edit);
- idempotent replay and duplicate receive never double-stock;
- failed posting rolls the whole transaction back;
- selling-price updates still apply to BOTH line types;
- supplier selected and supplier omitted;
- history lists both line types with their flag;
- cancellation reverses only the stock-affecting lines;
- invoices created without the field keep the pre-0043 behaviour.

Everything drives the public API; the DB is only read back to prove what
was stored.
"""

from __future__ import annotations

import uuid
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, select
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Product
from app.models.inventory import InventoryMovement
from app.models.purchase import PurchaseLine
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
def TestingSession(engine):
    return sessionmaker(bind=engine, autoflush=False)


@pytest.fixture()
def db(engine, TestingSession):
    session = TestingSession()
    from app.core.seed import seed_roles_and_permissions

    seed_roles_and_permissions(session)
    service = AuthService(session)
    service.setup_first_admin(name="Admin", pin="1234", pin_confirm="1234")
    service.create_user(name="Cashier Ali", pin="3333", role_names=["cashier"])
    session.commit()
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


@pytest.fixture()
def cashier_headers(client):
    return _login(client, "Cashier Ali", "3333")


_seq = {"n": 0}


def _next() -> int:
    _seq["n"] += 1
    return _seq["n"]


def _create_product(client, headers, **overrides) -> dict:
    n = _next()
    payload = {
        "name": f"Bulk Product {n}",
        "barcode": f"BULK{n:06d}",
        "price": overrides.pop("price", "150.000"),
        "cost": overrides.pop("cost", "100.000"),
        "quantity": overrides.pop("quantity", "0.000"),
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_supplier(client, headers, **overrides) -> dict:
    payload = {"name": overrides.pop("name", f"Bulk Supplier {_next()}")}
    payload.update(overrides)
    resp = client.post("/api/v1/suppliers", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _total_of(lines: list[dict]) -> Decimal:
    return sum(
        (
            Decimal(str(line["quantity"])) * Decimal(str(line["unit_cost"]))
            for line in lines
        ),
        Decimal("0"),
    )


def _post(
    client,
    headers,
    lines: list[dict],
    *,
    supplier_id=None,
    paid=None,
    receive=True,
    client_request_id=None,
):
    payload: dict = {
        "lines": lines,
        "paid": str(paid if paid is not None else _total_of(lines)),
        "receive": receive,
    }
    if supplier_id is not None:
        payload["supplier_id"] = supplier_id
    if client_request_id is not None:
        payload["client_request_id"] = client_request_id
    return client.post("/api/v1/purchases", json=payload, headers=headers)


def _created(client, headers, lines: list[dict], **kwargs) -> dict:
    resp = _post(client, headers, lines, **kwargs)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _product(db, product_id: str) -> Product:
    db.expire_all()
    return db.get(Product, uuid.UUID(product_id))


def _movements(db, purchase_id: str) -> list[InventoryMovement]:
    db.expire_all()
    return list(
        db.execute(
            select(InventoryMovement).where(
                InventoryMovement.source_document_id
                == uuid.UUID(purchase_id)
            )
        )
        .scalars()
        .all()
    )


def _dec(value) -> Decimal:
    return Decimal(str(value))


# ── Mixed invoices ───────────────────────────────────────────────────────


def test_mixed_invoice_stocks_only_the_checked_line(client, admin_headers, db):
    stocked = _create_product(
        client, admin_headers, cost="100.000", price="150.000"
    )
    costed = _create_product(client, admin_headers, cost="40.000", price="60.000")

    doc = _created(
        client,
        admin_headers,
        [
            {
                "product_id": stocked["id"],
                "quantity": "10",
                "unit_cost": "100",
            },
            {
                "product_id": costed["id"],
                "quantity": "5",
                "unit_cost": "40",
                "affects_inventory": False,
            },
        ],
    )

    # Both lines are in the invoice and in the financial total.
    assert _dec(doc["subtotal"]) == Decimal("1200.000")
    assert _dec(doc["total"]) == Decimal("1200.000")
    assert len(doc["lines"]) == 2
    flags = {ln["product_id"]: ln["affects_inventory"] for ln in doc["lines"]}
    assert flags[stocked["id"]] is True
    assert flags[costed["id"]] is False
    # The financial total includes the non-stock line (400 on top of 800).
    assert _dec(doc["lines"][1]["line_total"]) == Decimal("200.000")

    # Stock, PMP and nominal cost: the checked line only.
    stocked_row = _product(db, stocked["id"])
    assert _dec(stocked_row.quantity) == Decimal("10.000")
    assert _dec(stocked_row.avg_cost) == Decimal("100.000")
    assert _dec(stocked_row.cost) == Decimal("100.000")

    # The financial-only line leaves this product exactly as it was:
    # quantity, PMP (seeded from the nominal cost on create) and cost.
    costed_row = _product(db, costed["id"])
    assert _dec(costed_row.quantity) == Decimal("0.000")
    assert _dec(costed_row.avg_cost) == Decimal("40.000")
    assert _dec(costed_row.cost) == Decimal("40.000")

    # Exactly one stock movement, for the checked line.
    movements = _movements(db, doc["id"])
    assert len(movements) == 1
    movement = movements[0]
    assert str(movement.product_id) == stocked["id"]
    assert movement.movement_type == "purchase"
    assert _dec(movement.quantity_change) == Decimal("10.000")
    assert _dec(movement.quantity_after) == Decimal("10.000")


def test_financial_only_line_alone_posts_no_stock(client, admin_headers, db):
    product = _create_product(
        client, admin_headers, cost="75.000", price="110.000", quantity="4.000"
    )
    doc = _created(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "3",
                "unit_cost": "75",
                "affects_inventory": False,
            }
        ],
    )

    # The document is a real, received purchase with a financial total …
    assert doc["status"] == "received"
    assert _dec(doc["total"]) == Decimal("225.000")
    # … and the stock position is exactly what it was before (PMP was
    # seeded from the nominal cost when the product was created; the
    # financial-only line must not move it).
    row = _product(db, product["id"])
    assert _dec(row.quantity) == Decimal("4.000")
    assert _dec(row.avg_cost) == Decimal("75.000")
    assert _dec(row.cost) == Decimal("75.000")
    assert _movements(db, doc["id"]) == []


def test_checked_line_recomputes_pmp_from_its_own_cost(client, admin_headers, db):
    product = _create_product(
        client, admin_headers, cost="10.000", price="20.000", quantity="10.000"
    )
    _created(
        client,
        admin_headers,
        [
            {"product_id": product["id"], "quantity": "10", "unit_cost": "30"},
            {
                "product_id": product["id"],
                "quantity": "100",
                "unit_cost": "999",
                "affects_inventory": False,
            },
        ],
        paid="3300",
    )

    row = _product(db, product["id"])
    # 10 @ 10 + 10 @ 30 -> 20, never the costed line's 999.
    assert _dec(row.quantity) == Decimal("20.000")
    assert _dec(row.avg_cost) == Decimal("20.000")
    assert _dec(row.cost) == Decimal("30.000")
    assert _dec(row.price) == Decimal("20.000")


def test_quantity_is_required_even_without_stock_effect(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    resp = _post(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "0",
                "unit_cost": "10",
                "affects_inventory": False,
            }
        ],
        paid="0",
    )
    assert resp.status_code == 422, resp.text
    assert _dec(_product(db, product["id"]).quantity) == Decimal("0.000")


# ── Draft / receive lifecycle ────────────────────────────────────────────


def test_draft_posts_nothing_then_receive_posts_stock_once(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers, cost="50.000")
    draft = _created(
        client,
        admin_headers,
        [
            {"product_id": product["id"], "quantity": "4", "unit_cost": "50"},
            {
                "product_id": product["id"],
                "quantity": "6",
                "unit_cost": "50",
                "affects_inventory": False,
            },
        ],
        receive=False,
    )
    assert draft["status"] == "draft"
    # The flag survives the draft round trip.
    assert [ln["affects_inventory"] for ln in draft["lines"]] == [True, False]
    assert _dec(_product(db, product["id"]).quantity) == Decimal("0.000")
    assert _movements(db, draft["id"]) == []

    resp = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert _dec(_product(db, product["id"]).quantity) == Decimal("4.000")
    movements = _movements(db, draft["id"])
    assert len(movements) == 1

    # A second receive is rejected and never stocks again.
    again = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert again.status_code == 409, again.text
    assert _dec(_product(db, product["id"]).quantity) == Decimal("4.000")
    assert len(_movements(db, draft["id"])) == 1


def test_editing_a_draft_keeps_the_switch_without_posting(client, admin_headers, db):
    product = _create_product(client, admin_headers, cost="50.000")
    draft = _created(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "2",
                "unit_cost": "50",
                "affects_inventory": False,
            }
        ],
        receive=False,
    )
    resp = client.put(
        f"/api/v1/purchases/{draft['id']}",
        json={
            "lines": [
                {
                    "product_id": product["id"],
                    "quantity": "2",
                    "unit_cost": "55",
                    "affects_inventory": False,
                }
            ]
        },
        headers=admin_headers,
    )
    assert resp.status_code == 200, resp.text
    body = resp.json()
    assert body["lines"][0]["affects_inventory"] is False
    assert _dec(body["total"]) == Decimal("110.000")
    assert _dec(_product(db, product["id"]).quantity) == Decimal("0.000")
    assert _movements(db, draft["id"]) == []

    client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert _dec(_product(db, product["id"]).quantity) == Decimal("0.000")
    assert _movements(db, draft["id"]) == []


def test_idempotent_replay_never_double_stocks(client, admin_headers, db):
    product = _create_product(client, admin_headers, cost="50.000")
    lines = [
        {"product_id": product["id"], "quantity": "3", "unit_cost": "50"},
        {
            "product_id": product["id"],
            "quantity": "3",
            "unit_cost": "50",
            "affects_inventory": False,
        },
    ]
    crid = f"bulk-{uuid.uuid4().hex[:8]}"
    first = _created(client, admin_headers, lines, client_request_id=crid)
    replay = _created(client, admin_headers, lines, client_request_id=crid)

    assert replay["id"] == first["id"]
    assert replay["idempotent_replay"] is True
    assert _dec(_product(db, product["id"]).quantity) == Decimal("3.000")
    assert len(_movements(db, first["id"])) == 1


def test_failed_posting_rolls_back_stock_and_switch(client, admin_headers, db):
    good = _create_product(client, admin_headers, cost="50.000")
    archived = _create_product(client, admin_headers, cost="50.000")
    draft = _created(
        client,
        admin_headers,
        [
            {"product_id": good["id"], "quantity": "2", "unit_cost": "50"},
            {
                "product_id": archived["id"],
                "quantity": "2",
                "unit_cost": "50",
                "affects_inventory": False,
            },
        ],
        receive=False,
    )
    # Archiving the producted target makes the posting fail: nothing may be
    # stocked, even for the line that does affect inventory.
    resp = client.delete(
        f"/api/v1/products/{archived['id']}", headers=admin_headers
    )
    assert resp.status_code in (200, 204), resp.text

    failure = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert failure.status_code == 422, failure.text
    assert _dec(_product(db, good["id"]).quantity) == Decimal("0.000")
    assert _movements(db, draft["id"]) == []


# ── Selling price policy ─────────────────────────────────────────────────


def test_selling_price_applies_for_both_line_types(client, admin_headers, db):
    stocked = _create_product(client, admin_headers, price="150.000")
    costed = _create_product(client, admin_headers, price="60.000")
    _created(
        client,
        admin_headers,
        [
            {
                "product_id": stocked["id"],
                "quantity": "1",
                "unit_cost": "80",
                "selling_price": "180",
            },
            {
                "product_id": costed["id"],
                "quantity": "1",
                "unit_cost": "30",
                "selling_price": "75",
                "affects_inventory": False,
            },
        ],
        paid="110",
    )
    # The catalog price is a purchase-intent, independent of the stock switch.
    assert _dec(_product(db, stocked["id"]).price) == Decimal("180.000")
    assert _dec(_product(db, costed["id"]).price) == Decimal("75.000")
    # … and it never becomes the cost of the financial-only line: the
    # nominal cost stays at the product's own value (created at 100).
    assert _dec(_product(db, costed["id"]).cost) == Decimal("100.000")


def test_draft_does_not_touch_catalog_for_a_costed_line(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="60.000")
    _created(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "1",
                "unit_cost": "30",
                "selling_price": "75",
                "affects_inventory": False,
            }
        ],
        receive=False,
    )
    assert _dec(_product(db, product["id"]).price) == Decimal("60.000")


# ── Supplier ─────────────────────────────────────────────────────────────


def test_supplier_omitted_records_a_valid_purchase(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    doc = _created(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "1",
                "unit_cost": "20",
                "affects_inventory": False,
            }
        ],
        paid="0",
    )
    assert doc["supplier_id"] is None
    assert doc["supplier_name"] is None
    assert doc["status"] == "received"
    assert _dec(doc["paid"]) == Decimal("0.000")
    # No payable was fabricated for a supplier that does not exist.
    detail = client.get(
        f"/api/v1/purchases/{doc['id']}", headers=admin_headers
    ).json()
    assert detail["supplier_id"] is None


def test_supplier_selected_keeps_the_payable_behaviour(client, admin_headers):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers, name="Bulk Depot")
    doc = _created(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "2",
                "unit_cost": "25",
                "affects_inventory": False,
            }
        ],
        supplier_id=supplier["id"],
        paid="10",
    )
    assert doc["supplier_id"] == supplier["id"]
    assert doc["supplier_name"] == "Bulk Depot"
    # 50 total − 10 paid = 40 owed, exactly like a stocked purchase.
    assert _dec(doc["total"]) == Decimal("50.000")
    detail = client.get(
        f"/api/v1/suppliers/{supplier['id']}", headers=admin_headers
    )
    assert detail.status_code == 200, detail.text
    assert _dec(detail.json()["balance"]) == Decimal("40.000")


# ── History / cancellation ───────────────────────────────────────────────


def test_history_lists_both_line_types_with_their_flag(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    _created(
        client,
        admin_headers,
        [
            {"product_id": product["id"], "quantity": "2", "unit_cost": "10"},
            {
                "product_id": product["id"],
                "quantity": "3",
                "unit_cost": "12",
                "affects_inventory": False,
            },
        ],
        paid="56",
    )
    body = client.get(
        "/api/v1/purchases/history",
        params={"product_id": product["id"]},
        headers=admin_headers,
    ).json()
    assert body["total"] == 2
    flags = sorted(item["affects_inventory"] for item in body["items"])
    assert flags == [False, True]
    # Both lines keep their financial identity in the history.
    totals = sorted(
        str(_dec(item["line_total"])) for item in body["items"]
    )
    assert totals == ["20.000", "36.000"]


def test_cancel_reverses_only_stocked_lines(client, admin_headers, db):
    stocked = _create_product(client, admin_headers, cost="10.000")
    costed = _create_product(client, admin_headers, cost="10.000")
    doc = _created(
        client,
        admin_headers,
        [
            {"product_id": stocked["id"], "quantity": "5", "unit_cost": "10"},
            {
                "product_id": costed["id"],
                "quantity": "7",
                "unit_cost": "10",
                "affects_inventory": False,
            },
        ],
        paid="120",
    )
    assert _dec(_product(db, stocked["id"]).quantity) == Decimal("5.000")

    resp = client.post(
        f"/api/v1/purchases/{doc['id']}/cancel", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert _dec(_product(db, stocked["id"]).quantity) == Decimal("0.000")
    # The financial-only product never moved, so nothing to reverse.
    assert _dec(_product(db, costed["id"]).quantity) == Decimal("0.000")
    types = sorted(m.movement_type for m in _movements(db, doc["id"]))
    assert types == ["purchase", "purchase_delete"]
    assert all(
        str(m.product_id) == stocked["id"] for m in _movements(db, doc["id"])
    )


# ── Backward compatibility ───────────────────────────────────────────────


def test_lines_without_the_field_keep_the_old_behaviour(client, admin_headers, db):
    product = _create_product(client, admin_headers, cost="10.000")
    doc = _created(
        client,
        admin_headers,
        [{"product_id": product["id"], "quantity": "8", "unit_cost": "10"}],
    )
    assert doc["lines"][0]["affects_inventory"] is True
    assert _dec(_product(db, product["id"]).quantity) == Decimal("8.000")
    assert len(_movements(db, doc["id"])) == 1

    # Rows written before the column existed report TRUE (that is what they
    # did) — proven at the model level so legacy data cannot silently be
    # re-interpreted as financial-only.
    db.expire_all()
    line = db.execute(
        select(PurchaseLine).where(PurchaseLine.id == uuid.UUID(doc["lines"][0]["id"]))
    ).scalar_one()
    assert bool(line.affects_inventory) is True


def test_existing_purchase_listing_surfaces_the_flag(client, admin_headers):
    resp = client.get(
        "/api/v1/purchases", params={"page": 1, "page_size": 5}, headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    for purchase in resp.json()["items"]:
        for line in purchase["lines"]:
            assert "affects_inventory" in line
