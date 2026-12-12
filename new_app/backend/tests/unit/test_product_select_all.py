"""GET /products/select-all: every active product matching the filter."""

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


def test_select_all_returns_every_matching_product(client):
    headers = _login(client)
    category = client.post(
        "/api/v1/categories", json={"name": "Picker Cat"}, headers=headers
    ).json()
    for index in range(205):
        resp = client.post(
            "/api/v1/products",
            json={
                "name": f"Picker Product {index:03d}",
                "barcode": f"PICK{uuid.uuid4().hex[:8]}",
                "price": "100",
                "cost": "60",
                "quantity": "0",
                "category_id": category["id"],
            },
            headers=headers,
        )
        assert resp.status_code == 201, resp.text

    resp = client.get(
        "/api/v1/products/select-all",
        params={"category_id": category["id"]},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    body = resp.json()
    assert body["total"] == 205
    assert len(body["items"]) == 205
    assert len({item["id"] for item in body["items"]}) == 205

    search = client.get(
        "/api/v1/products/select-all",
        params={"search": "Product 04"},
        headers=headers,
    ).json()
    # 040-049 are the only names matching "Product 04".
    assert search["total"] == 10
    assert all("Product 04" in item["name"] for item in search["items"])

    # Archived rows are excluded from the picker's select-all.
    archived = body["items"][0]
    assert client.delete(
        f"/api/v1/products/{archived['id']}", headers=headers
    ).status_code in (200, 204)
    after = client.get(
        "/api/v1/products/select-all",
        params={"category_id": category["id"]},
        headers=headers,
    ).json()
    assert after["total"] == 204
