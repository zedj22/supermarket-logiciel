"""Bulk product operations — category assignment, archive and profit sorting.

Covers the Products screen's multi-select toolbar:
- POST /products/bulk/category (atomic category move, validation, dedupe)
- POST /products/bulk/archive  (soft delete only — history preserved)
- GET  /products?sort_by=profit (computed ordering)

The archive tests are the data-safety contract: a bulk delete must NEVER
cascade into sale / purchase / return / inventory history, must release
barcodes exactly like the single-product delete, and must report every id
it could not touch.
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
from app.models.catalog import Product, ProductBarcode
from app.models.inventory import InventoryMovement
from app.models.purchase import Purchase, PurchaseLine
from app.models.sale import Sale, SaleLine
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


def _product_payload(**overrides) -> dict:
    payload = {
        "name": "Test Product",
        "price": "100.000",
        "cost": "80.000",
        "quantity": "10.000",
    }
    payload.update(overrides)
    return payload


def _create(client: TestClient, headers: dict, **overrides) -> dict:
    resp = client.post(
        "/api/v1/products", json=_product_payload(**overrides), headers=headers
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_category(client: TestClient, headers: dict, name: str) -> dict:
    resp = client.post("/api/v1/categories", json={"name": name}, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


# ---------------------------------------------------------------------------
# Bulk category assignment
# ---------------------------------------------------------------------------


class TestBulkAssignCategory:
    def test_assigns_every_selected_product(self, client, admin_headers):
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(client, admin_headers, name="Cola")
        p2 = _create(client, admin_headers, name="Juice")

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={
                "product_ids": [p1["id"], p2["id"]],
                "category_id": drinks["id"],
            },
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["requested"] == 2
        assert body["succeeded"] == 2
        assert body["rejected"] == []
        assert set(body["product_ids"]) == {p1["id"], p2["id"]}

        for product_id in (p1["id"], p2["id"]):
            got = client.get(
                f"/api/v1/products/{product_id}", headers=admin_headers
            ).json()
            assert got["category_id"] == drinks["id"]
            assert got["category_name"] == "Drinks"

    def test_touches_only_the_category(self, client, admin_headers):
        """Prices, cost, stock, barcode and name must survive untouched."""
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(
            client,
            admin_headers,
            name="Cola",
            price="123.500",
            cost="90.250",
            quantity="7.000",
            barcode="4001234567890",
        )

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [p1["id"]], "category_id": drinks["id"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text

        got = client.get(
            f"/api/v1/products/{p1['id']}", headers=admin_headers
        ).json()
        assert got["name"] == "Cola"
        assert Decimal(str(got["price"])) == Decimal("123.500")
        assert Decimal(str(got["cost"])) == Decimal("90.250")
        assert Decimal(str(got["quantity"])) == Decimal("7.000")
        assert got["barcode"] == "4001234567890"

    def test_clearing_the_category(self, client, admin_headers):
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(client, admin_headers, name="Cola", category_id=drinks["id"])

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [p1["id"]], "category_id": None},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        got = client.get(
            f"/api/v1/products/{p1['id']}", headers=admin_headers
        ).json()
        assert got["category_id"] is None

    def test_unknown_category_rejects_the_whole_request(
        self, client, admin_headers, db
    ):
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(client, admin_headers, name="Cola", category_id=drinks["id"])
        p2 = _create(client, admin_headers, name="Juice", category_id=drinks["id"])

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={
                "product_ids": [p1["id"], p2["id"]],
                "category_id": str(uuid.uuid4()),
            },
            headers=admin_headers,
        )
        assert resp.status_code == 422, resp.text
        # Nothing was written: both products keep their original category.
        for product_id in (p1["id"], p2["id"]):
            got = client.get(
                f"/api/v1/products/{product_id}", headers=admin_headers
            ).json()
            assert got["category_id"] == drinks["id"]

    def test_archived_category_rejects_the_request(self, client, admin_headers):
        drinks = _create_category(client, admin_headers, "Drinks")
        old = _create_category(client, admin_headers, "Old")
        p1 = _create(client, admin_headers, name="Cola", category_id=drinks["id"])
        archived = client.delete(
            f"/api/v1/categories/{old['id']}", headers=admin_headers
        )
        assert archived.status_code == 200, archived.text

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [p1["id"]], "category_id": old["id"]},
            headers=admin_headers,
        )
        assert resp.status_code == 422, resp.text
        got = client.get(
            f"/api/v1/products/{p1['id']}", headers=admin_headers
        ).json()
        assert got["category_id"] == drinks["id"]

    def test_empty_selection_is_rejected(self, client, admin_headers):
        drinks = _create_category(client, admin_headers, "Drinks")
        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [], "category_id": drinks["id"]},
            headers=admin_headers,
        )
        assert resp.status_code == 422, resp.text

    def test_duplicate_ids_are_counted_once(self, client, admin_headers, db):
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(client, admin_headers, name="Cola")

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={
                "product_ids": [p1["id"], p1["id"], p1["id"]],
                "category_id": drinks["id"],
            },
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["requested"] == 1
        assert body["succeeded"] == 1
        assert body["product_ids"] == [p1["id"]]
        # No duplicate product row was created by the operation.
        names = db.scalars(select(Product.name)).all()
        assert names.count("Cola") == 1

    def test_missing_products_are_reported_not_skipped(
        self, client, admin_headers
    ):
        drinks = _create_category(client, admin_headers, "Drinks")
        p1 = _create(client, admin_headers, name="Cola")
        ghost = str(uuid.uuid4())

        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [p1["id"], ghost], "category_id": drinks["id"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["requested"] == 2
        assert body["succeeded"] == 1
        assert [r["product_id"] for r in body["rejected"]] == [ghost]
        assert body["rejected"][0]["reason"] == "not_found"

    def test_all_missing_products_change_nothing(self, client, admin_headers):
        drinks = _create_category(client, admin_headers, "Drinks")
        resp = client.post(
            "/api/v1/products/bulk/category",
            json={
                "product_ids": [str(uuid.uuid4()), str(uuid.uuid4())],
                "category_id": drinks["id"],
            },
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["succeeded"] == 0
        assert len(body["rejected"]) == 2

    def test_requires_product_update_permission(self, client, cashier_headers):
        resp = client.post(
            "/api/v1/products/bulk/category",
            json={"product_ids": [str(uuid.uuid4())], "category_id": None},
            headers=cashier_headers,
        )
        assert resp.status_code == 403, resp.text


# ---------------------------------------------------------------------------
# Bulk archive (soft delete)
# ---------------------------------------------------------------------------


class TestBulkArchive:
    def test_archives_every_selected_product(self, client, admin_headers):
        p1 = _create(client, admin_headers, name="Cola")
        p2 = _create(client, admin_headers, name="Juice")

        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [p1["id"], p2["id"]]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["succeeded"] == 2
        assert body["rejected"] == []

        active = client.get(
            "/api/v1/products", headers=admin_headers
        ).json()
        assert active["total"] == 0
        archived = client.get(
            "/api/v1/products",
            params={"status": "archived"},
            headers=admin_headers,
        ).json()
        assert archived["total"] == 2

    def test_releases_barcodes_like_the_single_delete(
        self, client, admin_headers, db
    ):
        """A deleted product's codes must be reusable by a new article."""
        p1 = _create(client, admin_headers, name="Cola", barcode="555666777")
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [p1["id"]]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text

        row = db.get(Product, uuid.UUID(p1["id"]))
        db.refresh(row)
        assert row.barcode is None
        assert (
            db.scalars(
                select(ProductBarcode).where(
                    ProductBarcode.product_id == row.id
                )
            ).all()
            == []
        )
        # The freed code can be assigned to a brand-new product.
        again = _create(client, admin_headers, name="Cola 2", barcode="555666777")
        assert again["barcode"] == "555666777"

    def test_history_rows_are_preserved(self, client, admin_headers, db):
        """Never cascade-delete sale / purchase / inventory history."""
        p1 = _create(client, admin_headers, name="Cola")

        sale = Sale(
            invoice_number=f"INV-{uuid.uuid4().hex[:10]}",
            subtotal=10.0,
            discount=0.0,
            total=10.0,
            paid=10.0,
            change=0.0,
        )
        db.add(sale)
        db.flush()
        db.add(
            SaleLine(
                sale_id=sale.id,
                product_id=uuid.UUID(p1["id"]),
                product_name="Cola",
                product_unit="piece",
                unit_price=10.0,
                unit_cost=6.0,
                quantity=1.0,
                line_discount=0.0,
                line_total=10.0,
            )
        )
        purchase = Purchase(
            invoice_number=f"PUR-{uuid.uuid4().hex[:10]}",
            subtotal=10.0,
            total=10.0,
            paid=10.0,
        )
        db.add(purchase)
        db.flush()
        db.add(
            PurchaseLine(
                purchase_id=purchase.id,
                product_id=uuid.UUID(p1["id"]),
                product_name="Cola",
                product_unit="piece",
                unit_cost=6.0,
                quantity=1.0,
                line_total=6.0,
            )
        )
        db.add(
            InventoryMovement(
                product_id=uuid.UUID(p1["id"]),
                movement_type="adjustment",
                quantity_change=1.0,
                quantity_before=9.0,
                quantity_after=10.0,
                reason="seed",
            )
        )
        db.commit()
        # Creating the product with an opening quantity already journaled a
        # movement, so the assertion below is "unchanged", never "one row".
        movements_before = len(db.scalars(select(InventoryMovement)).all())
        assert movements_before >= 1

        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [p1["id"]]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text

        db.expire_all()
        assert len(db.scalars(select(SaleLine)).all()) == 1
        assert len(db.scalars(select(PurchaseLine)).all()) == 1
        assert (
            len(db.scalars(select(InventoryMovement)).all())
            == movements_before
        )
        # The product row itself survives — archived, never destroyed.
        row = db.get(Product, uuid.UUID(p1["id"]))
        assert row is not None and row.archived_at is not None

    def test_missing_products_are_reported(self, client, admin_headers):
        p1 = _create(client, admin_headers, name="Cola")
        ghost = str(uuid.uuid4())
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [p1["id"], ghost]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["succeeded"] == 1
        assert [r["product_id"] for r in body["rejected"]] == [ghost]

    def test_repeated_ids_archive_once(self, client, admin_headers):
        p1 = _create(client, admin_headers, name="Cola")
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [p1["id"], p1["id"]]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["requested"] == 1
        assert resp.json()["succeeded"] == 1

    def test_empty_selection_is_rejected(self, client, admin_headers):
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": []},
            headers=admin_headers,
        )
        assert resp.status_code == 422, resp.text

    def test_requires_product_archive_permission(self, client, cashier_headers):
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [str(uuid.uuid4())]},
            headers=cashier_headers,
        )
        assert resp.status_code == 403, resp.text

    def test_requires_authentication(self, client):
        resp = client.post(
            "/api/v1/products/bulk/archive",
            json={"product_ids": [str(uuid.uuid4())]},
        )
        assert resp.status_code == 401, resp.text


# ---------------------------------------------------------------------------
# Profit sorting
# ---------------------------------------------------------------------------


class TestProfitSort:
    def _seed(self, client, headers) -> None:
        # profit: 100-80=20, 200-50=150, 300-300=0
        _create(client, headers, name="Low", price="100.000", cost="80.000")
        _create(client, headers, name="High", price="200.000", cost="50.000")
        _create(client, headers, name="Zero", price="300.000", cost="300.000")

    def test_profit_ascending(self, client, admin_headers):
        self._seed(client, admin_headers)
        resp = client.get(
            "/api/v1/products",
            params={"sort_by": "profit", "sort_order": "asc"},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert [p["name"] for p in resp.json()["items"]] == [
            "Zero",
            "Low",
            "High",
        ]

    def test_profit_descending(self, client, admin_headers):
        self._seed(client, admin_headers)
        resp = client.get(
            "/api/v1/products",
            params={"sort_by": "profit", "sort_order": "desc"},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert [p["name"] for p in resp.json()["items"]] == [
            "High",
            "Low",
            "Zero",
        ]

    def test_profit_sort_respects_search_and_category_filters(
        self, client, admin_headers
    ):
        drinks = _create_category(client, admin_headers, "Drinks")
        _create(
            client,
            admin_headers,
            name="Cola",
            price="100.000",
            cost="80.000",
            category_id=drinks["id"],
        )
        _create(
            client,
            admin_headers,
            name="Juice",
            price="200.000",
            cost="50.000",
            category_id=drinks["id"],
        )
        _create(client, admin_headers, name="Bread", price="300.000", cost="10.000")

        resp = client.get(
            "/api/v1/products",
            params={
                "sort_by": "profit",
                "sort_order": "desc",
                "category_id": drinks["id"],
            },
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert [p["name"] for p in resp.json()["items"]] == ["Juice", "Cola"]

        resp = client.get(
            "/api/v1/products",
            params={
                "sort_by": "profit",
                "sort_order": "desc",
                "search": "Bre",
            },
            headers=admin_headers,
        )
        assert [p["name"] for p in resp.json()["items"]] == ["Bread"]

    def test_profit_sort_paginates_consistently(self, client, admin_headers):
        for index in range(6):
            _create(
                client,
                admin_headers,
                name=f"P{index}",
                price=str(100 + index * 10),
                cost="50.000",
            )
        page1 = client.get(
            "/api/v1/products",
            params={
                "sort_by": "profit",
                "sort_order": "asc",
                "page": 1,
                "page_size": 3,
            },
            headers=admin_headers,
        ).json()
        page2 = client.get(
            "/api/v1/products",
            params={
                "sort_by": "profit",
                "sort_order": "asc",
                "page": 2,
                "page_size": 3,
            },
            headers=admin_headers,
        ).json()
        assert page1["pages"] == 2
        names = [p["name"] for p in page1["items"] + page2["items"]]
        assert names == ["P0", "P1", "P2", "P3", "P4", "P5"]

    def test_unknown_sort_field_is_rejected(self, client, admin_headers):
        resp = client.get(
            "/api/v1/products",
            params={"sort_by": "avg_cost"},
            headers=admin_headers,
        )
        assert resp.status_code == 422, resp.text

    def test_existing_sort_fields_still_work(self, client, admin_headers):
        _create(client, admin_headers, name="B", price="300.000")
        _create(client, admin_headers, name="A", price="100.000")
        resp = client.get(
            "/api/v1/products",
            params={"sort_by": "price", "sort_order": "asc"},
            headers=admin_headers,
        )
        assert [p["name"] for p in resp.json()["items"]] == ["A", "B"]
        resp = client.get(
            "/api/v1/products",
            params={"sort_by": "name", "sort_order": "desc"},
            headers=admin_headers,
        )
        assert [p["name"] for p in resp.json()["items"]] == ["B", "A"]
