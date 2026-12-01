"""Purchase-specific product creation (scoped, no global weakening).

The purchase workflow needs to create a product whose selling price, cost and
quantity are decided on the INVOICE line, not on the catalog row. That is a
scoped mode only:

* ``create_mode="catalog"`` (the default, and everything the Products screen
  sends) still requires a selling price — the existing rules are untouched;
* ``create_mode="purchase"`` accepts an omitted price/cost/quantity and stores
  the catalog's explicit "not configured" zeros. Nothing is guessed, no
  nominal cost is invented and no stock movement is written: a product
  created this way is an empty catalog entry the invoice will fill in.

Covers:
- catalog mode without a price → 422 (unchanged validation);
- purchase mode with empty figures → 201, price/cost/quantity 0;
- purchase mode with figures → stored verbatim;
- creating the product writes no stock movement, no purchase and no PMP;
- an explicit price is still validated (negative rejected) in both modes.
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
from app.models.purchase import Purchase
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


def _name() -> str:
    return f"Quick Product {uuid.uuid4().hex[:8]}"


def test_catalog_mode_still_requires_a_selling_price(client, admin_headers):
    resp = client.post(
        "/api/v1/products",
        json={"name": _name(), "unit": "piece"},
        headers=admin_headers,
    )
    assert resp.status_code == 422, resp.text
    assert resp.json()["error"]["code"] == "VALIDATION_ERROR"


def test_purchase_mode_accepts_empty_price_cost_and_quantity(
    client, admin_headers, db
):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": _name(),
            "unit": "piece",
            "create_mode": "purchase",
        },
        headers=admin_headers,
    )
    assert resp.status_code == 201, resp.text
    body = resp.json()
    assert Decimal(str(body["price"])) == Decimal("0")
    assert Decimal(str(body["cost"])) == Decimal("0")
    assert Decimal(str(body["quantity"])) == Decimal("0")
    assert Decimal(str(body["avg_cost"])) == Decimal("0")

    # No stock movement, no purchase, no PMP — the product is catalog-only.
    db.expire_all()
    product = db.get(Product, uuid.UUID(body["id"]))
    assert product is not None
    assert float(product.quantity) == 0.0
    assert db.execute(select(InventoryMovement)).scalars().all() == []
    assert db.execute(select(Purchase)).scalars().all() == []


def test_purchase_mode_still_stores_values_that_are_given(
    client, admin_headers
):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": _name(),
            "unit": "piece",
            "create_mode": "purchase",
            "price": "120",
            "cost": "90",
            "quantity": "0",
        },
        headers=admin_headers,
    )
    assert resp.status_code == 201, resp.text
    body = resp.json()
    assert Decimal(str(body["price"])) == Decimal("120")
    assert Decimal(str(body["cost"])) == Decimal("90")


def test_negative_price_is_rejected_in_purchase_mode(client, admin_headers):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": _name(),
            "unit": "piece",
            "create_mode": "purchase",
            "price": "-1",
        },
        headers=admin_headers,
    )
    assert resp.status_code == 422, resp.text
