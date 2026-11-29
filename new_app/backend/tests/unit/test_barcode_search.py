"""Secondary-barcode search across Products, catalog search and Inventory.

Contract under test:
* ``GET /api/v1/products?search=`` matches the MAIN barcode, every
  SECONDARY barcode, and the name — always ONE row per product;
* ``GET /api/v1/products/search?q=`` (bounded picker search) does the same;
* ``GET /api/v1/inventory?search=`` finds the stock row of a product from
  any of its codes, still one row, with stock values intact;
* archive status keeps its meaning: a code released by archiving never
  surfaces an archived product in a normal (active) search.

The suite runs the real FastAPI app against in-memory SQLite.
"""

from __future__ import annotations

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
def testing_session(engine):
    return sessionmaker(bind=engine, autoflush=False)


@pytest.fixture()
def db(engine, testing_session):
    session = testing_session()
    from app.core.seed import seed_roles_and_permissions

    seed_roles_and_permissions(session)
    AuthService(session).setup_first_admin(
        name="Admin", pin="1234", pin_confirm="1234"
    )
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


@pytest.fixture()
def admin_headers(client):
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == "Admin")
    resp = client.post(
        "/api/v1/auth/login", json={"user_id": user_id, "pin": "1234"}
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


MAIN = "613000000001"
SECONDARIES = ["613000000002", "613000000003", "613000000004"]


def _create(client: TestClient, headers, **overrides) -> dict:
    payload = {
        "name": overrides.pop("name", "Coca-Cola 1L"),
        "price": "100.000",
        "cost": "60.000",
        "quantity": overrides.pop("quantity", "7.000"),
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


@pytest.fixture()
def coca(client, admin_headers):
    return _create(
        client,
        admin_headers,
        barcode=MAIN,
        barcodes=SECONDARIES,
        sku="COCA-1L",
    )


def _ids(resp) -> list[str]:
    assert resp.status_code == 200, resp.text
    return [item["id"] for item in resp.json()["items"]]


# ----------------------------------------------------------------------
# Products list
# ----------------------------------------------------------------------


def test_products_search_by_main_barcode(client, admin_headers, coca):
    resp = client.get(
        "/api/v1/products", params={"search": MAIN}, headers=admin_headers
    )
    body = resp.json()
    assert [i["id"] for i in body["items"]] == [coca["id"]]
    assert body["total"] == 1


@pytest.mark.parametrize("code", SECONDARIES)
def test_products_search_by_secondary_barcode(
    client, admin_headers, coca, code
):
    resp = client.get(
        "/api/v1/products", params={"search": code}, headers=admin_headers
    )
    body = resp.json()
    assert [i["id"] for i in body["items"]] == [coca["id"]]
    assert body["total"] == 1


def test_products_search_secondary_returns_single_row(client, admin_headers, coca):
    """A product with 3 matching codes must still appear exactly once."""
    # A term shared by the main code and every secondary code.
    resp = client.get(
        "/api/v1/products",
        params={"search": "61300000000", "page_size": 50},
        headers=admin_headers,
    )
    body = resp.json()
    assert body["total"] == 1
    assert [i["id"] for i in body["items"]] == [coca["id"]]


def test_products_search_by_name_still_works(client, admin_headers, coca):
    resp = client.get(
        "/api/v1/products", params={"search": "coca"}, headers=admin_headers
    )
    assert [i["id"] for i in resp.json()["items"]] == [coca["id"]]


def test_products_search_leaves_neighbour_products_alone(client, admin_headers, coca):
    other = _create(
        client,
        admin_headers,
        name="Fanta 1L",
        barcode="613000000099",
        barcodes=["613000000098"],
    )
    resp = client.get(
        "/api/v1/products",
        params={"search": "613000000098"},
        headers=admin_headers,
    )
    assert [i["id"] for i in resp.json()["items"]] == [other["id"]]
    # Neighbour codes never leak into the Coca-Cola result.
    assert coca["id"] not in _ids(resp)


def test_bounded_search_endpoint_matches_secondary(client, admin_headers, coca):
    resp = client.get(
        "/api/v1/products/search",
        params={"q": SECONDARIES[1]},
        headers=admin_headers,
    )
    body = resp.json()
    assert [i["id"] for i in body["items"]] == [coca["id"]]
    assert body["total"] == 1


def test_secondary_search_respects_pagination(client, admin_headers, coca):
    second = _create(
        client,
        admin_headers,
        name="Sprite 1L",
        barcode="613000000011",
        barcodes=["613000000012"],
    )
    resp = client.get(
        "/api/v1/products",
        params={"search": "6130000000", "page": 1, "page_size": 1},
        headers=admin_headers,
    )
    body = resp.json()
    assert body["total"] == 2
    assert body["pages"] == 2
    assert len(body["items"]) == 1
    page_two = client.get(
        "/api/v1/products",
        params={"search": "6130000000", "page": 2, "page_size": 1},
        headers=admin_headers,
    ).json()
    seen = {body["items"][0]["id"], page_two["items"][0]["id"]}
    assert seen == {coca["id"], second["id"]}


def test_archived_product_hidden_from_secondary_search(client, admin_headers, coca):
    assert (
        client.delete(
            f"/api/v1/products/{coca['id']}", headers=admin_headers
        ).status_code
        == 200
    )
    resp = client.get(
        "/api/v1/products",
        params={"search": SECONDARIES[0], "status": "all"},
        headers=admin_headers,
    )
    assert resp.json()["items"] == []


# ----------------------------------------------------------------------
# Inventory
# ----------------------------------------------------------------------


@pytest.mark.parametrize("code", [MAIN, *SECONDARIES])
def test_inventory_search_by_any_barcode(client, admin_headers, coca, code):
    resp = client.get(
        "/api/v1/inventory", params={"search": code}, headers=admin_headers
    )
    body = resp.json()
    assert body["total"] == 1
    assert len(body["items"]) == 1
    row = body["items"][0]
    assert row["product_id"] == coca["id"]
    assert float(row["quantity"]) == 7.0
    assert float(row["stock_value"]) > 0


def test_inventory_search_does_not_duplicate_rows(client, admin_headers, coca):
    resp = client.get(
        "/api/v1/inventory",
        params={"search": "61300000000", "page_size": 50},
        headers=admin_headers,
    )
    body = resp.json()
    assert body["total"] == 1
    assert [i["product_id"] for i in body["items"]] == [coca["id"]]


def test_inventory_search_by_name_still_works(client, admin_headers, coca):
    resp = client.get(
        "/api/v1/inventory", params={"search": "coca"}, headers=admin_headers
    )
    assert [i["product_id"] for i in resp.json()["items"]] == [coca["id"]]
