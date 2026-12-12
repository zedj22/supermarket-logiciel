"""Customer sales history: pagination, ordering, association."""

from __future__ import annotations

import uuid

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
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


def _customer(client, headers, name="Buyer"):
    resp = client.post(
        "/api/v1/customers", json={"name": name}, headers=headers
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _product(client, headers):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": "Sales History Product",
            "barcode": f"HIS{uuid.uuid4().hex[:8]}",
            "price": "100.000",
            "cost": "60.000",
            "quantity": "1000.000",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _sale(client, headers, customer_id, product_id):
    resp = client.post(
        "/api/v1/sales",
        json={
            "client_request_id": f"sale-{uuid.uuid4().hex}",
            "items": [
                {"product_id": product_id, "quantity": "1", "unit_price": "100"}
            ],
            "customer_id": customer_id,
            "payment_method": "cash",
            "paid": "100",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def test_customer_without_sales_has_empty_history(client, headers):
    customer = _customer(client, headers)
    resp = client.get(
        f"/api/v1/customers/{customer['id']}/sales", headers=headers
    )
    assert resp.status_code == 200, resp.text
    assert resp.json()["items"] == []
    assert resp.json()["total"] == 0


def test_sales_history_is_newest_first_and_paginated(client, headers):
    customer = _customer(client, headers)
    product = _product(client, headers)
    created = [_sale(client, headers, customer["id"], product["id"]) for _ in range(45)]
    created_ids = {s["id"] for s in created}

    seen: list[str] = []
    for page in (1, 2, 3):
        resp = client.get(
            f"/api/v1/customers/{customer['id']}/sales",
            params={"page": page, "page_size": 20},
            headers=headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["total"] == 45
        assert body["pages"] == 3
        seen.extend(item["id"] for item in body["items"])
    assert len(seen) == 45
    assert len(set(seen)) == 45
    assert set(seen) == created_ids

    # Newest first: sale dates never increase down the list.
    all_rows = client.get(
        f"/api/v1/customers/{customer['id']}/sales",
        params={"page": 1, "page_size": 100},
        headers=headers,
    ).json()["items"]
    dates = [row["sale_date"] for row in all_rows]
    assert dates == sorted(dates, reverse=True)
    assert all_rows[0]["customer_id"] == customer["id"]
    assert all_rows[0]["paid"] == "100.000"


def test_invoice_search_filters_only_this_customer(client, headers):
    one = _customer(client, headers, "One")
    two = _customer(client, headers, "Two")
    product = _product(client, headers)
    first = _sale(client, headers, one["id"], product["id"])
    _sale(client, headers, two["id"], product["id"])

    resp = client.get(
        f"/api/v1/customers/{one['id']}/sales",
        params={"q": first["invoice_number"]},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    assert [i["id"] for i in resp.json()["items"]] == [first["id"]]

    other = client.get(
        f"/api/v1/customers/{two['id']}/sales",
        params={"q": first["invoice_number"]},
        headers=headers,
    )
    assert other.json()["items"] == []


def test_unknown_customer_is_404(client, headers):
    resp = client.get(
        f"/api/v1/customers/{uuid.uuid4()}/sales", headers=headers
    )
    assert resp.status_code == 404, resp.text


def test_history_requires_customer_view(client):
    resp = client.get(f"/api/v1/customers/{uuid.uuid4()}/sales")
    assert resp.status_code == 401
