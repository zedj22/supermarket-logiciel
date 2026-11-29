"""Multiple barcodes per product — API, persistence and POS lookup.

Covered contract:
* one product keeps its MAIN barcode in ``products.barcode`` (unchanged),
* secondary codes are normalized rows in ``product_barcodes`` (unique),
* create/update stage them in the same transaction as the product,
* a code may not be shared by two products (in either role),
* ``GET /products/barcode-lookup`` resolves ANY associated code to the
  same product, so the POS scan path needs no special case,
* existing products keep working with only their main barcode.

The suite runs against in-memory SQLite through the real FastAPI app, so
validation, transactions and response shapes are exercised end to end.
"""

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
from app.models.catalog import Product, ProductBarcode
from app.models.sale import Sale, SaleLine
from app.services.auth import AuthService

# ----------------------------------------------------------------------
# Fixtures (mirror tests/unit/test_packs.py)
# ----------------------------------------------------------------------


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


_seq = {"n": 0}


def _create_product(client: TestClient, headers, **overrides) -> dict:
    _seq["n"] += 1
    payload = {
        "name": overrides.pop("name", f"Barcode Product {_seq['n']}"),
        "price": overrides.pop("price", "100.000"),
        "cost": "60.000",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    return resp


def _created(client: TestClient, headers, **overrides) -> dict:
    resp = _create_product(client, headers, **overrides)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _codes(client: TestClient, headers, product_id: str) -> list[str]:
    resp = client.get(
        f"/api/v1/products/{product_id}/barcodes", headers=headers
    )
    assert resp.status_code == 200, resp.text
    return [item["barcode"] for item in resp.json()["items"]]


def _db_codes(db, product_id) -> list[str]:
    db.expire_all()
    return list(
        db.scalars(
            select(ProductBarcode.barcode)
            .where(ProductBarcode.product_id == uuid.UUID(str(product_id)))
            .order_by(ProductBarcode.barcode)
        ).all()
    )


# ----------------------------------------------------------------------
# Creation
# ----------------------------------------------------------------------


class TestCreateWithBarcodes:
    def test_main_barcode_only_leaves_the_secondary_set_empty(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, barcode="613000000001", name="Coca-Cola 1L"
        )

        assert product["barcode"] == "613000000001"
        assert _codes(client, admin_headers, product["id"]) == []

    def test_create_registers_additional_barcodes_atomically(
        self, client, admin_headers, db
    ):
        product = _created(
            client,
            admin_headers,
            name="Coca-Cola 1L",
            barcode="613000000001",
            barcodes=["613000000002", "613000000003", "613000000004"],
        )

        # The main barcode is still the product field...
        assert product["barcode"] == "613000000001"
        # ...and the extras are normalized rows for that same product.
        assert sorted(_codes(client, admin_headers, product["id"])) == [
            "613000000002",
            "613000000003",
            "613000000004",
        ]
        assert len(_db_codes(db, product["id"])) == 3

    def test_barcodes_are_stripped_and_deduplicated_by_validation(
        self, client, admin_headers
    ):
        resp = _create_product(
            client,
            admin_headers,
            barcode="613000000001",
            barcodes=[" 613000000002 ", "613000000002"],
        )
        # Two entries that collapse to one code are a client bug: the
        # request is refused instead of silently storing a guess.
        assert resp.status_code == 422, resp.text

    def test_blank_secondary_barcode_is_rejected(self, client, admin_headers):
        resp = _create_product(
            client, admin_headers, barcode="613000000001", barcodes=["   "]
        )
        assert resp.status_code == 422, resp.text

    def test_secondary_equal_to_the_main_barcode_is_rejected(
        self, client, admin_headers
    ):
        resp = _create_product(
            client,
            admin_headers,
            barcode="613000000001",
            barcodes=["613000000001"],
        )
        assert resp.status_code == 409, resp.text
        assert resp.json()["error"]["details"]["barcode"] == "613000000001"

    def test_rejected_secondary_barcode_creates_no_product(
        self, client, admin_headers, db
    ):
        # Code owned by product A...
        a = _created(client, admin_headers, barcode="A-1")
        _created(client, admin_headers, barcode="B-1", barcodes=["SHARED-1"])

        # ...cannot be claimed by product C.
        resp = _create_product(
            client, admin_headers, name="Third", barcode="C-1",
            barcodes=["SHARED-1"],
        )
        assert resp.status_code == 409, resp.text
        db.expire_all()
        assert (
            db.scalar(select(Product).where(Product.name == "Third")) is None
        ), "the product must roll back with the rejected barcode"
        assert a["barcode"] == "A-1"


# ----------------------------------------------------------------------
# Uniqueness across products
# ----------------------------------------------------------------------


class TestUniqueness:
    def test_a_secondary_code_cannot_be_reused_by_another_product(
        self, client, admin_headers
    ):
        _created(client, admin_headers, barcode="A-1", barcodes=["SHARED-2"])
        resp = _create_product(
            client, admin_headers, barcode="B-1", barcodes=["SHARED-2"]
        )
        assert resp.status_code == 409, resp.text

    def test_a_secondary_code_cannot_shadow_another_products_main_barcode(
        self, client, admin_headers
    ):
        _created(client, admin_headers, barcode="A-1")
        resp = _create_product(
            client, admin_headers, barcode="B-1", barcodes=["A-1"]
        )
        assert resp.status_code == 409, resp.text

    def test_a_main_barcode_cannot_reuse_another_products_secondary(
        self, client, admin_headers
    ):
        _created(client, admin_headers, barcode="A-1", barcodes=["X-9"])
        resp = _create_product(client, admin_headers, barcode="X-9")
        assert resp.status_code == 409, resp.text

    def test_the_same_product_may_keep_its_own_secondary_code(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, barcode="A-1", barcodes=["X-9"]
        )
        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"barcodes": ["X-9"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert _codes(client, admin_headers, product["id"]) == ["X-9"]


# ----------------------------------------------------------------------
# Editing
# ----------------------------------------------------------------------


class TestEdit:
    def test_edit_preserves_the_main_and_the_loaded_secondary_set(
        self, client, admin_headers
    ):
        product = _created(
            client,
            admin_headers,
            barcode="613000000001",
            barcodes=["613000000002", "613000000003"],
        )

        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"name": "Coca-Cola 1L (new label)"},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        # No `barcodes` key in the body = not touched.
        assert body["barcode"] == "613000000001"
        assert sorted(_codes(client, admin_headers, product["id"])) == [
            "613000000002",
            "613000000003",
        ]

    def test_edit_adds_and_removes_secondary_barcodes(
        self, client, admin_headers
    ):
        product = _created(
            client,
            admin_headers,
            barcode="613000000001",
            barcodes=["613000000002", "613000000003"],
        )

        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"barcodes": ["613000000003", "613000000004"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["barcode"] == "613000000001"
        assert sorted(_codes(client, admin_headers, product["id"])) == [
            "613000000003",
            "613000000004",
        ]

    def test_edit_can_clear_the_secondary_set_without_touching_the_main(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, barcode="613000000001",
            barcodes=["613000000002"],
        )

        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"barcodes": []},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["barcode"] == "613000000001"
        assert _codes(client, admin_headers, product["id"]) == []

    def test_promoting_a_secondary_to_main_requires_removing_it_first(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, barcode="613000000001",
            barcodes=["613000000002"],
        )

        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"barcode": "613000000002"},
            headers=admin_headers,
        )
        assert resp.status_code == 409, resp.text
        # Nothing changed: still the original main + one secondary.
        body = client.get(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        ).json()
        assert body["barcode"] == "613000000001"
        assert _codes(client, admin_headers, product["id"]) == ["613000000002"]

    def test_promoting_after_removal_works(self, client, admin_headers):
        product = _created(
            client, admin_headers, barcode="613000000001",
            barcodes=["613000000002"],
        )

        resp = client.put(
            f"/api/v1/products/{product['id']}",
            json={"barcode": "613000000002", "barcodes": []},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["barcode"] == "613000000002"
        assert _codes(client, admin_headers, product["id"]) == []

    def test_rejected_edit_keeps_the_previous_barcode_set(
        self, client, admin_headers
    ):
        a = _created(client, admin_headers, barcode="A-1", barcodes=["A-2"])
        b = _created(client, admin_headers, barcode="B-1", barcodes=["B-2"])

        resp = client.put(
            f"/api/v1/products/{b['id']}",
            json={"barcodes": ["B-2", "A-1"]},
            headers=admin_headers,
        )
        assert resp.status_code == 409, resp.text
        assert _codes(client, admin_headers, b["id"]) == ["B-2"]
        assert _codes(client, admin_headers, a["id"]) == ["A-2"]


# ----------------------------------------------------------------------
# Dedicated collection endpoints
# ----------------------------------------------------------------------


class TestBarcodeEndpoints:
    def test_put_barcodes_replaces_the_whole_set(self, client, admin_headers):
        product = _created(client, admin_headers, barcode="A-1")

        resp = client.put(
            f"/api/v1/products/{product['id']}/barcodes",
            json={"barcodes": ["A-2", "A-3"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert sorted(item["barcode"] for item in resp.json()["items"]) == [
            "A-2",
            "A-3",
        ]

        resp = client.put(
            f"/api/v1/products/{product['id']}/barcodes",
            json={"barcodes": ["A-3"]},
            headers=admin_headers,
        )
        assert resp.status_code == 200, resp.text
        assert [item["barcode"] for item in resp.json()["items"]] == ["A-3"]
        # The main barcode is never part of this collection.
        body = client.get(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        ).json()
        assert body["barcode"] == "A-1"

    def test_put_barcodes_rejects_a_code_owned_by_another_product(
        self, client, admin_headers
    ):
        _created(client, admin_headers, barcode="A-1")
        b = _created(client, admin_headers, barcode="B-1")

        resp = client.put(
            f"/api/v1/products/{b['id']}/barcodes",
            json={"barcodes": ["A-1"]},
            headers=admin_headers,
        )
        assert resp.status_code == 409, resp.text
        assert _codes(client, admin_headers, b["id"]) == []

    def test_unknown_product_404s(self, client, admin_headers):
        missing = "00000000-0000-0000-0000-0000000000ff"
        assert (
            client.get(
                f"/api/v1/products/{missing}/barcodes", headers=admin_headers
            ).status_code
            == 404
        )
        assert (
            client.put(
                f"/api/v1/products/{missing}/barcodes",
                json={"barcodes": ["Z-1"]},
                headers=admin_headers,
            ).status_code
            == 404
        )


# ----------------------------------------------------------------------
# POS lookup
# ----------------------------------------------------------------------


class TestPosLookup:
    def _lookup(self, client, headers, code: str, **params):
        return client.get(
            "/api/v1/products/barcode-lookup",
            params={"barcode": code, **params},
            headers=headers,
        )

    def test_every_associated_barcode_resolves_to_the_same_product(
        self, client, admin_headers
    ):
        product = _created(
            client,
            admin_headers,
            name="Coca-Cola 1L",
            barcode="613000000001",
            barcodes=["613000000002", "613000000003", "613000000004"],
        )

        for code in [
            "613000000001",
            "613000000002",
            "613000000003",
            "613000000004",
        ]:
            resp = self._lookup(client, admin_headers, code)
            assert resp.status_code == 200, resp.text
            body = resp.json()
            assert body["found"] is True, code
            assert body["kind"] == "product", code
            assert body["product_id"] == product["id"], code
            assert body["product_name"] == "Coca-Cola 1L", code
            # The POS adds by product id using the SAME retail price /
            # stock snapshot for a main and a secondary scan.
            assert body["product_price"] == product["price"], code

    def test_unknown_barcode_is_preserved_as_not_found(
        self, client, admin_headers
    ):
        _created(client, admin_headers, barcode="A-1", barcodes=["A-2"])
        body = self._lookup(client, admin_headers, "NOPE-404").json()
        assert body["found"] is False
        assert body["product_id"] is None

    def test_archived_product_releases_both_kinds_of_barcode(
        self, client, admin_headers
    ):
        product = _created(client, admin_headers, barcode="A-1", barcodes=["A-2"])
        assert (
            client.delete(
                f"/api/v1/products/{product['id']}", headers=admin_headers
            ).status_code
            == 200
        )

        # Deleting a product releases its codes: the archived row no longer
        # holds them, so neither scan finds anything — with or without
        # include_archived (the values are free for a new article).
        assert self._lookup(client, admin_headers, "A-2").json()["found"] is False
        assert self._lookup(client, admin_headers, "A-1").json()["found"] is False
        assert (
            self._lookup(
                client, admin_headers, "A-2", include_archived="true"
            ).json()["found"]
            is False
        )
        assert (
            self._lookup(
                client, admin_headers, "A-1", include_archived="true"
            ).json()["found"]
            is False
        )

    def test_secondary_lookup_stays_correct_in_a_large_catalog(
        self, client, admin_headers
    ):
        # 200 products × (main + 2 secondaries). The scan must resolve by
        # exact index equality, not by scanning the catalog.
        target_id = None
        for i in range(200):
            product = _created(
                client,
                admin_headers,
                name=f"Bulk {i}",
                barcode=f"900000{i:04d}",
                barcodes=[f"800000{i:04d}", f"700000{i:04d}"],
            )
            if i == 137:
                target_id = product["id"]

        body = self._lookup(client, admin_headers, "7000000137").json()
        assert body["found"] is True
        assert body["product_id"] == target_id

    def test_variant_and_selling_unit_precedence_is_unchanged(
        self, client, admin_headers
    ):
        # A product-level secondary code does not exist for this product,
        # so a variant barcode keeps resolving to its variant as before.
        product = _created(client, admin_headers, barcode="A-1")
        resp = client.post(
            f"/api/v1/products/{product['id']}/variants",
            json={"name": "Small", "barcode": "VAR-1"},
            headers=admin_headers,
        )
        assert resp.status_code == 201, resp.text

        body = self._lookup(client, admin_headers, "VAR-1").json()
        assert body["found"] is True
        assert body["kind"] == "variant"
        assert body["variant_name"] == "Small"


# ----------------------------------------------------------------------
# Deletion releases barcodes
# ----------------------------------------------------------------------


class TestDeleteReleasesBarcodes:
    """DELETE is a soft archive and must free the product's barcodes.

    ``products.barcode`` and ``product_barcodes.barcode`` are globally
    unique, so codes kept on a deleted (archived) product could never be
    reused — the reported "Product with this barcode already exists" when
    re-creating a deleted product.
    """

    def _lookup(self, client, headers, code: str, **params):
        return client.get(
            "/api/v1/products/barcode-lookup",
            params={"barcode": code, **params},
            headers=headers,
        )

    def test_delete_removes_secondary_rows_and_frees_every_code(
        self, client, admin_headers, db
    ):
        product = _created(
            client,
            admin_headers,
            name="Deleted Cola",
            barcode="DEL-1",
            barcodes=["DEL-2", "DEL-3", "DEL-4"],
        )
        assert sorted(_db_codes(db, product["id"])) == [
            "DEL-2",
            "DEL-3",
            "DEL-4",
        ]

        resp = client.delete(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["is_archived"] is True

        # No orphaned rows; the main barcode is released as well.
        assert _db_codes(db, product["id"]) == []
        assert _codes(client, admin_headers, product["id"]) == []
        archived = client.get(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        ).json()
        assert archived["is_archived"] is True
        assert archived["barcode"] is None

        # The exact same main + secondary codes create a new product.
        recreated = _created(
            client,
            admin_headers,
            name="Recreated Cola",
            barcode="DEL-1",
            barcodes=["DEL-2", "DEL-3", "DEL-4"],
        )
        assert recreated["barcode"] == "DEL-1"
        assert sorted(_codes(client, admin_headers, recreated["id"])) == [
            "DEL-2",
            "DEL-3",
            "DEL-4",
        ]

        # POS resolves every code to the NEW product, never the archived one.
        for code in ("DEL-1", "DEL-2", "DEL-3", "DEL-4"):
            body = self._lookup(client, admin_headers, code).json()
            assert body["found"] is True, code
            assert body["kind"] == "product", code
            assert body["product_id"] == recreated["id"], code

    def test_delete_never_touches_another_products_barcodes(
        self, client, admin_headers, db
    ):
        kept = _created(
            client, admin_headers, name="Kept", barcode="KEEP-1",
            barcodes=["KEEP-2", "KEEP-3"],
        )
        doomed = _created(
            client, admin_headers, name="Doomed", barcode="DOOM-1",
            barcodes=["DOOM-2"],
        )

        resp = client.delete(
            f"/api/v1/products/{doomed['id']}", headers=admin_headers
        )
        assert resp.status_code == 200, resp.text

        # The other product keeps every code, and scans still find it.
        assert sorted(_db_codes(db, kept["id"])) == ["KEEP-2", "KEEP-3"]
        for code in ("KEEP-1", "KEEP-2", "KEEP-3"):
            body = self._lookup(client, admin_headers, code).json()
            assert body["found"] is True, code
            assert body["product_id"] == kept["id"], code
        assert _db_codes(db, doomed["id"]) == []

    def test_delete_frees_each_secondary_code_for_a_different_product(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, name="Old", barcode="FREE-M1",
            barcodes=["FREE-S1", "FREE-S2"],
        )
        assert (
            client.delete(
                f"/api/v1/products/{product['id']}", headers=admin_headers
            ).status_code
            == 200
        )

        # The main code and BOTH secondary codes are reusable, including as
        # another article's main barcode.
        first = _created(client, admin_headers, name="New A", barcode="FREE-M1")
        second = _created(client, admin_headers, name="New B", barcode="FREE-S1")
        third = _created(client, admin_headers, name="New C", barcode="FREE-S2")
        for product_row in (first, second, third):
            body = self._lookup(
                client, admin_headers, product_row["barcode"]
            ).json()
            assert body["found"] is True
            assert body["product_id"] == product_row["id"]

    def test_active_duplicates_are_still_rejected(self, client, admin_headers):
        active = _created(
            client, admin_headers, name="Active", barcode="ACT-1",
            barcodes=["ACT-2"],
        )

        # Another active product's MAIN barcode…
        assert _create_product(
            client, admin_headers, barcode="ACT-1"
        ).status_code == 409
        # …and its SECONDARY barcode are both refused.
        assert _create_product(
            client, admin_headers, barcode="ACT-2"
        ).status_code == 409
        assert _create_product(
            client, admin_headers, barcodes=["ACT-1"]
        ).status_code == 409

        other = _created(client, admin_headers, name="Other", barcode="OTH-1")
        resp = client.put(
            f"/api/v1/products/{other['id']}/barcodes",
            json={"barcodes": ["ACT-1"]},
            headers=admin_headers,
        )
        assert resp.status_code == 409, resp.text
        assert _codes(client, admin_headers, other["id"]) == []
        assert _codes(client, admin_headers, active["id"]) == ["ACT-2"]

    def test_archive_with_sales_keeps_history_and_releases_codes(
        self, client, admin_headers, db
    ):
        """The archive path (the app's delete) never had a reference block.

        Historical sales still keep their own snapshot rows after the
        product is archived; only the live barcode assignments are freed.
        """
        product = _created(
            client, admin_headers, name="Sold Item", barcode="SOLD-1",
            barcodes=["SOLD-2"], quantity="5.000",
        )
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
        line = SaleLine(
            sale_id=sale.id,
            product_id=uuid.UUID(product["id"]),
            product_name=product["name"],
            product_unit="piece",
            unit_price=10.0,
            unit_cost=6.0,
            quantity=1.0,
            line_discount=0.0,
            line_total=10.0,
        )
        db.add(line)
        db.commit()
        line_id = line.id

        resp = client.delete(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        )
        assert resp.status_code == 200, resp.text

        db.expire_all()
        assert db.get(SaleLine, line_id) is not None
        assert _db_codes(db, product["id"]) == []
        assert _created(
            client, admin_headers, name="Sold Again", barcode="SOLD-1",
            barcodes=["SOLD-2"],
        )["barcode"] == "SOLD-1"

    def test_delete_is_idempotent_and_keeps_other_codes_untouched(
        self, client, admin_headers
    ):
        product = _created(
            client, admin_headers, name="Twice", barcode="TWI-1",
            barcodes=["TWI-2"],
        )
        first = client.delete(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        )
        second = client.delete(
            f"/api/v1/products/{product['id']}", headers=admin_headers
        )
        assert first.status_code == 200
        assert second.status_code == 200
        assert second.json()["is_archived"] is True
        assert _created(
            client, admin_headers, name="Twice New", barcode="TWI-1"
        )["barcode"] == "TWI-1"
