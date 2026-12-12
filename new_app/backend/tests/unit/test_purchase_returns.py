"""Partial purchase returns: lifecycle, stock, payable, idempotency."""

from __future__ import annotations

import uuid

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, select
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.inventory import InventoryMovement
from app.models.purchase import Purchase
from app.models.supplier_ledger import SupplierLedgerEntry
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


def _department(client, headers):
    resp = client.post(
        "/api/v1/suppliers",
        json={"name": "Return Supplier"},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _product(client, headers, name="Return Product"):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": name,
            "barcode": f"RET{uuid.uuid4().hex[:8]}",
            "price": "150.000",
            "cost": "100.000",
            "quantity": "0.000",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _purchase(client, headers, supplier_id, product_id, qty="10", paid="400"):
    resp = client.post(
        "/api/v1/purchases",
        json={
            "supplier_id": supplier_id,
            "lines": [
                {"product_id": product_id, "quantity": qty, "unit_cost": "100"}
            ],
            "paid": paid,
            "receive": True,
            "client_request_id": f"pur-{uuid.uuid4().hex}",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _return(client, headers, purchase, line_id, qty, crid=None):
    return client.post(
        f"/api/v1/purchases/{purchase['id']}/returns",
        json={
            "client_request_id": crid or f"ret-{uuid.uuid4().hex}",
            "lines": [{"purchase_line_id": line_id, "quantity": qty}],
        },
        headers=headers,
    )


def test_partial_return_reduces_stock_and_payable(client, headers, db, engine):
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client, headers, supplier["id"], product["id"], qty="10", paid="400"
    )
    line = purchase["lines"][0]

    resp = _return(client, headers, purchase, line["id"], "3")
    assert resp.status_code == 201, resp.text
    body = resp.json()
    assert body["total"] == "300.000"
    assert body["payable_reduction"] == "300.000"
    assert body["unapplied_amount"] == "0.000"
    assert body["return_number"].startswith("PRET-")
    assert len(body["lines"]) == 1

    detail = client.get(
        f"/api/v1/purchases/{purchase['id']}", headers=headers
    ).json()
    assert detail["returned_total"] == "300.000"
    assert detail["net_total"] == "700.000"
    assert detail["lines"][0]["returned_quantity"] == "3.000"
    assert detail["lines"][0]["remaining_returnable_quantity"] == "7.000"
    assert detail["returns"][0]["return_number"] == body["return_number"]
    # Original document is untouched.
    assert detail["total"] == "1000.000"
    assert detail["paid"] == "400.000"

    stock = client.get(
        f"/api/v1/products/{product['id']}", headers=headers
    ).json()["quantity"]
    assert stock == "7.000"

    session = sessionmaker(bind=engine)()
    try:
        movements = session.scalars(select(InventoryMovement)).all()
        assert any(
            m.movement_type == "purchase_return"
            and str(m.source_document_id) == body["id"]
            and m.quantity_change == -3
            for m in movements
        )
        ledger = session.scalars(select(SupplierLedgerEntry)).all()
        assert any(
            e.entry_type == "purchase_return" and e.amount == 300
            for e in ledger
        )
        purchase_row = session.get(Purchase, uuid.UUID(purchase["id"]))
        assert purchase_row.status == "received"
        assert float(purchase_row.total) == 1000
    finally:
        session.close()


def test_multiple_partial_returns_and_over_return_rejected(client, headers):
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(client, headers, supplier["id"], product["id"])
    line = purchase["lines"][0]

    assert _return(client, headers, purchase, line["id"], "3").status_code == 201
    assert _return(client, headers, purchase, line["id"], "5").status_code == 201
    over = _return(client, headers, purchase, line["id"], "3")
    assert over.status_code == 422, over.text
    assert "remaining" in over.text.lower()

    detail = client.get(
        f"/api/v1/purchases/{purchase['id']}", headers=headers
    ).json()
    assert detail["returned_total"] == "800.000"
    assert detail["lines"][0]["remaining_returnable_quantity"] == "2.000"
    assert len(detail["returns"]) == 2
    # Purchase: total 1000, paid 400 -> only 600 can ever be applied.
    applied = sum(
        float(r["payable_reduction"]) for r in detail["returns"]
    )
    unapplied = sum(
        float(r["unapplied_amount"]) for r in detail["returns"]
    )
    assert applied == 600
    assert unapplied == 200
    assert applied + unapplied == 800


def test_zero_negative_and_foreign_lines_rejected(client, headers):
    supplier = _department(client, headers)
    product = _product(client, headers)
    other = _product(client, headers, name="Other Product")
    purchase = _purchase(client, headers, supplier["id"], product["id"])
    other_purchase = _purchase(
        client, headers, supplier["id"], other["id"], qty="2"
    )
    line = purchase["lines"][0]

    assert _return(client, headers, purchase, line["id"], "0").status_code == 422
    assert _return(client, headers, purchase, line["id"], "-1").status_code == 422
    foreign = _return(
        client, headers, purchase, other_purchase["lines"][0]["id"], "1"
    )
    assert foreign.status_code == 422, foreign.text


def test_return_is_idempotent(client, headers):
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(client, headers, supplier["id"], product["id"])
    line = purchase["lines"][0]
    crid = f"ret-{uuid.uuid4().hex}"

    first = _return(client, headers, purchase, line["id"], "2", crid=crid)
    second = _return(client, headers, purchase, line["id"], "2", crid=crid)
    assert first.status_code == 201, first.text
    assert second.status_code == 201, second.text
    assert second.json()["id"] == first.json()["id"]
    assert second.json()["idempotent_replay"] is True

    detail = client.get(
        f"/api/v1/purchases/{purchase['id']}", headers=headers
    ).json()
    assert detail["lines"][0]["returned_quantity"] == "2.000"


def test_fully_paid_return_decreases_stock_without_credit(client, headers, db, engine):
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client, headers, supplier["id"], product["id"], qty="4", paid="400"
    )
    line = purchase["lines"][0]
    resp = _return(client, headers, purchase, line["id"], "2")
    assert resp.status_code == 201, resp.text
    body = resp.json()
    # No payable remained: the value stays explicit, not silently lost.
    assert body["total"] == "200.000"
    assert body["payable_reduction"] == "0.000"
    assert body["unapplied_amount"] == "200.000"

    session = sessionmaker(bind=engine)()
    try:
        entries = session.scalars(
            select(SupplierLedgerEntry).where(
                SupplierLedgerEntry.entry_type == "purchase_return"
            )
        ).all()
        assert entries == []
    finally:
        session.close()
    stock = client.get(
        f"/api/v1/products/{product['id']}", headers=headers
    ).json()["quantity"]
    assert stock == "2.000"


def test_unpaid_purchase_applies_full_return_and_keeps_it_total(client, headers):
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client, headers, supplier["id"], product["id"], qty="10", paid="0"
    )
    line = purchase["lines"][0]
    body = _return(client, headers, purchase, line["id"], "4").json()
    assert body["total"] == "400.000"
    assert body["payable_reduction"] == "400.000"
    assert body["unapplied_amount"] == "0.000"
    supplier_row = client.get(
        f"/api/v1/suppliers/{supplier['id']}", headers=headers
    ).json()
    assert supplier_row["balance"] == "600.000"


def test_paid_return_value_does_not_offset_a_future_purchase(
    client, headers
):
    """Documents the current model limitation: no supplier credit account.

    A fully paid return leaves ``unapplied_amount`` on the return document.
    The current supplier ledger has no credit/advance account, so a later
    purchase still posts its full payable instead of consuming that value.
    """
    supplier = _department(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client, headers, supplier["id"], product["id"], qty="4", paid="400"
    )
    line = purchase["lines"][0]
    returned = _return(client, headers, purchase, line["id"], "2").json()
    assert returned["unapplied_amount"] == "200.000"

    later_product = _product(client, headers, name="Later Product")
    later = _purchase(
        client,
        headers,
        supplier["id"],
        later_product["id"],
        qty="1",
        paid="0",
    )
    assert later["remaining"] == "100.000"
    supplier_row = client.get(
        f"/api/v1/suppliers/{supplier['id']}", headers=headers
    ).json()
    assert supplier_row["balance"] == "100.000"


def test_return_on_draft_rejected(client, headers):
    supplier = _department(client, headers)
    product = _product(client, headers)
    draft = client.post(
        "/api/v1/purchases",
        json={
            "supplier_id": supplier["id"],
            "lines": [
                {"product_id": product["id"], "quantity": "2", "unit_cost": "100"}
            ],
            "receive": False,
            "client_request_id": f"draft-{uuid.uuid4().hex}",
        },
        headers=headers,
    ).json()
    resp = _return(client, headers, draft, draft["lines"][0]["id"], "1")
    assert resp.status_code == 409, resp.text
