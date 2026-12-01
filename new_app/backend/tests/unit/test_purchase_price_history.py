"""Purchase line intelligence — history, cost suggestion, catalog price.

Covers (Phase 21):
- GET /purchases/history: empty history, one purchase, many purchases,
  newest-first ordering, latest selection, drafts and cancelled documents
  excluded, archived supplier still visible with its historical name;
- the receive-time catalog selling-price update: applied on receipt only,
  atomic with posting, no-op when unchanged, never touching selling units /
  multipliers / wholesale / PMP, never applied by a draft or a failed save,
  and never part of the purchase totals;
- validation of the supplied selling price.

Everything drives the public API (the server stays authoritative); the DB
is only read back to prove what was stored.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta, timezone
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, select
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.audit import AuditLog
from app.models.catalog import Product, ProductSellingUnit
from app.models.purchase import Purchase, PurchaseLine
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
        "name": f"Intel Product {n}",
        "barcode": f"INTL{n:06d}",
        "price": overrides.pop("price", "150.000"),
        "cost": overrides.pop("cost", "100.000"),
        "quantity": "0.000",
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_supplier(client, headers, **overrides) -> dict:
    payload = {"name": overrides.pop("name", f"Intel Supplier {_next()}")}
    payload.update(overrides)
    resp = client.post("/api/v1/suppliers", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_selling_unit(client, headers, product_id, **overrides) -> dict:
    payload = {"name": "Box", "multiplier": "12", "selling_price": "2000"}
    payload.update(overrides)
    resp = client.post(
        f"/api/v1/products/{product_id}/selling-units",
        json=payload,
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _purchase(
    client,
    headers,
    product_id: str,
    *,
    quantity="10",
    unit_cost="80",
    selling_price=None,
    supplier_id=None,
    receive=True,
    paid=None,
    discount=None,
    client_request_id=None,
):
    line = {
        "product_id": product_id,
        "quantity": quantity,
        "unit_cost": unit_cost,
    }
    if selling_price is not None:
        line["selling_price"] = selling_price
    payload = {
        "lines": [line],
        "paid": paid if paid is not None else unit_cost,
        "receive": receive,
    }
    if supplier_id is not None:
        payload["supplier_id"] = supplier_id
    if discount is not None:
        payload["discount"] = discount
    if client_request_id is not None:
        payload["client_request_id"] = client_request_id
    resp = client.post("/api/v1/purchases", json=payload, headers=headers)
    return resp


def _received(client, headers, *args, **kwargs) -> dict:
    resp = _purchase(client, headers, *args, **kwargs)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _history(client, headers, product_id: str, **params):
    resp = client.get(
        "/api/v1/purchases/history",
        params={"product_id": product_id, **params},
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _price(db, product_id: str) -> Decimal:
    db.expire_all()
    product = db.get(Product, uuid.UUID(product_id))
    return Decimal(str(product.price))


def _set_purchase_dates(db, docs: list[dict], days: list[int]) -> None:
    """Backdate specific purchases, in the order the API returned them.

    The test client creates several documents inside the same second, so
    creation timestamps cannot express the order — the ids can.
    """
    assert len(docs) == len(days)
    base = datetime(2026, 11, 1, tzinfo=timezone.utc)
    for doc, offset in zip(docs, days):
        purchase = db.get(Purchase, uuid.UUID(doc["id"]))
        purchase.purchase_date = base + timedelta(days=offset)
    db.commit()


# ── History reads ────────────────────────────────────────────────────────


def test_history_empty_when_never_purchased(client, admin_headers):
    product = _create_product(client, admin_headers, price="250.000")
    body = _history(client, admin_headers, product["id"])
    assert body["items"] == []
    assert body["total"] == 0
    assert body["latest"] is None
    # The current catalog price is still reported (the dialog needs it to
    # prefill the selling price of a first-time purchase).
    assert Decimal(str(body["current_selling_price"])) == Decimal("250.000")


def test_history_single_purchase_is_also_latest(client, admin_headers):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers, name="Alpha SARL")
    doc = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="77.5",
        supplier_id=supplier["id"],
    )

    body = _history(client, admin_headers, product["id"])
    assert body["total"] == 1
    item = body["items"][0]
    assert body["latest"]["line_id"] == item["line_id"]
    assert item["invoice_number"] == doc["invoice_number"]
    assert item["supplier_name"] == "Alpha SARL"
    assert Decimal(str(item["unit_cost"])) == Decimal("77.500")
    assert Decimal(str(item["quantity"])) == Decimal("10.000")
    assert Decimal(str(item["line_total"])) == Decimal("775.000")
    assert item["purchase_date"] is not None
    assert item["status"] == "received"


def test_history_is_newest_first_and_latest_wins(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    docs = [
        _received(client, admin_headers, product["id"], unit_cost="80"),
        _received(client, admin_headers, product["id"], unit_cost="90"),
        _received(client, admin_headers, product["id"], unit_cost="95"),
    ]
    # Newest purchase = the 95-cost document (the third one created).
    _set_purchase_dates(db, docs, [0, 5, 10])

    body = _history(client, admin_headers, product["id"])
    costs = [Decimal(str(i["unit_cost"])) for i in body["items"]]
    assert costs == [Decimal("95.000"), Decimal("90.000"), Decimal("80.000")]
    assert Decimal(str(body["latest"]["unit_cost"])) == Decimal("95.000")
    assert body["total"] == 3


def test_history_paginates_without_repeating(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    docs = [
        _received(client, admin_headers, product["id"], unit_cost=cost)
        for cost in ("10", "20", "30", "40", "50")
    ]
    _set_purchase_dates(db, docs, [0, 1, 2, 3, 4])

    page1 = _history(client, admin_headers, product["id"], page=1, page_size=2)
    page2 = _history(client, admin_headers, product["id"], page=2, page_size=2)
    assert [Decimal(str(i["unit_cost"])) for i in page1["items"]] == [
        Decimal("50.000"),
        Decimal("40.000"),
    ]
    assert [Decimal(str(i["unit_cost"])) for i in page2["items"]] == [
        Decimal("30.000"),
        Decimal("20.000"),
    ]
    assert page1["pages"] == 3
    assert page1["latest"]["line_id"] == page1["items"][0]["line_id"]


def test_history_excludes_drafts_and_cancelled(client, admin_headers):
    product = _create_product(client, admin_headers)
    received = _received(client, admin_headers, product["id"], unit_cost="60")
    # A draft posted nothing: it must never become the cost suggestion.
    draft = _received(
        client, admin_headers, product["id"], unit_cost="999", receive=False
    )
    assert draft["status"] == "draft"
    # A received-then-cancelled document was reversed: excluded too.
    cancelled = _received(client, admin_headers, product["id"], unit_cost="150")
    resp = client.post(
        f"/api/v1/purchases/{cancelled['id']}/cancel", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text

    body = _history(client, admin_headers, product["id"])
    assert body["total"] == 1
    assert body["items"][0]["purchase_id"] == received["id"]
    assert Decimal(str(body["latest"]["unit_cost"])) == Decimal("60.000")


def test_history_keeps_archived_supplier_identity(client, admin_headers):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers, name="Old Depot")
    # Fully paid, otherwise the supplier still carries a payable and the
    # archive is (correctly) refused by the existing rule.
    _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="80",
        paid="800",
        supplier_id=supplier["id"],
    )
    resp = client.delete(
        f"/api/v1/suppliers/{supplier['id']}", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text

    body = _history(client, admin_headers, product["id"])
    assert body["total"] == 1
    assert body["items"][0]["supplier_name"] == "Old Depot"
    assert body["items"][0]["supplier_archived"] is True


def test_history_unknown_product_404(client, admin_headers):
    resp = client.get(
        "/api/v1/purchases/history",
        params={"product_id": str(uuid.uuid4())},
        headers=admin_headers,
    )
    assert resp.status_code == 404, resp.text


def test_history_requires_purchase_view(client, cashier_headers):
    resp = client.get(
        "/api/v1/purchases/history",
        params={"product_id": str(uuid.uuid4())},
        headers=cashier_headers,
    )
    assert resp.status_code == 403, resp.text


# ── Catalog selling price ────────────────────────────────────────────────


def test_receive_updates_base_catalog_price_only(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    unit = _create_selling_unit(
        client, admin_headers, product["id"], selling_price="2000"
    )
    body = _received(
        client,
        admin_headers,
        product["id"],
        quantity="10",
        unit_cost="80",
        selling_price="185.5",
    )

    # Base catalog price moved to the requested value …
    assert _price(db, product["id"]) == Decimal("185.500")
    # … the purchase valuation did not (selling price is not a cost).
    assert Decimal(str(body["subtotal"])) == Decimal("800.000")
    assert Decimal(str(body["total"])) == Decimal("800.000")
    assert Decimal(str(body["lines"][0]["unit_cost"])) == Decimal("80.000")
    # … the line recorded the requested price …
    assert Decimal(str(body["lines"][0]["selling_price"])) == Decimal("185.500")
    # … and the selling unit kept its own price and multiplier.
    db.expire_all()
    row = db.get(ProductSellingUnit, uuid.UUID(unit["id"]))
    assert Decimal(str(row.selling_price)) == Decimal("2000.000")
    assert Decimal(str(row.multiplier)) == Decimal("12.000")
    # PMP / nominal cost follow the PURCHASE cost, not the selling price.
    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    assert Decimal(str(stored.avg_cost)) == Decimal("80.000")
    assert Decimal(str(stored.cost)) == Decimal("80.000")

    # The change is audited against the PRODUCT.
    audits = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(product["id"]),
            AuditLog.entity_type == "product",
        )
    ).scalars().all()
    assert any("catalog selling price" in (a.details or "") for a in audits)


def test_draft_never_updates_catalog_then_receive_does(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers, price="150.000")
    draft = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="70",
        selling_price="175",
        receive=False,
    )
    assert draft["status"] == "draft"
    assert _price(db, product["id"]) == Decimal("150.000")
    # The intent survives the draft round trip.
    assert Decimal(str(draft["lines"][0]["selling_price"])) == Decimal("175.000")

    resp = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert _price(db, product["id"]) == Decimal("175.000")


def test_unchanged_price_is_a_noop(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    _received(
        client,
        admin_headers,
        product["id"],
        selling_price="150",
    )
    assert _price(db, product["id"]) == Decimal("150.000")
    audits = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(product["id"]),
            AuditLog.entity_type == "product",
        )
    ).scalars().all()
    assert audits == []


def test_no_selling_price_leaves_catalog_untouched(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    _received(client, admin_headers, product["id"], unit_cost="90")
    assert _price(db, product["id"]) == Decimal("150.000")


def test_cancelled_purchase_does_not_change_catalog(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    other = _create_product(client, admin_headers, price="90.000")
    # Cancel a receipt that carries a price request: the cancel itself must
    # not write the catalog (price stays where the receipt left it).
    doc = _received(
        client, admin_headers, other["id"], selling_price="101"
    )
    assert _price(db, other["id"]) == Decimal("101.000")
    resp = client.post(
        f"/api/v1/purchases/{doc['id']}/cancel", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert _price(db, other["id"]) == Decimal("101.000")
    assert _price(db, product["id"]) == Decimal("150.000")


def test_failed_save_does_not_change_catalog(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    # A discount above the subtotal is still rejected before anything is
    # written (an overpayment is NOT a rejection any more — it is a supplier
    # advance booked at receipt).
    resp = _purchase(
        client,
        admin_headers,
        product["id"],
        quantity="1",
        unit_cost="10",
        selling_price="300",
        discount="999",
    )
    assert resp.status_code in (400, 422), resp.text
    assert _price(db, product["id"]) == Decimal("150.000")


def test_failed_receive_does_not_change_catalog(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    draft = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="70",
        selling_price="180",
        receive=False,
    )
    assert _price(db, product["id"]) == Decimal("150.000")
    # Archiving the product makes the pending receipt fail (archived
    # products cannot be purchased): the rejected transaction must leave
    # the catalog price exactly where it was.
    resp = client.delete(
        f"/api/v1/products/{product['id']}", headers=admin_headers
    )
    assert resp.status_code in (200, 204), resp.text
    resp = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert resp.status_code == 422, resp.text
    assert _price(db, product["id"]) == Decimal("150.000")


def test_replay_applies_price_once(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    crid = f"intel-{uuid.uuid4().hex[:8]}"
    first = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="70",
        selling_price="190",
        client_request_id=crid,
    )
    replay = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="70",
        selling_price="190",
        client_request_id=crid,
    )
    assert replay["id"] == first["id"]
    assert replay["idempotent_replay"] is True
    assert _price(db, product["id"]) == Decimal("190.000")
    audits = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(product["id"]),
            AuditLog.entity_type == "product",
        )
    ).scalars().all()
    assert len(audits) == 1


def test_negative_selling_price_rejected(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    resp = _purchase(
        client,
        admin_headers,
        product["id"],
        unit_cost="10",
        paid="10",
        selling_price="-1",
    )
    assert resp.status_code == 422, resp.text
    assert _price(db, product["id"]) == Decimal("150.000")


def test_history_reports_recorded_selling_price(client, admin_headers, db):
    product = _create_product(client, admin_headers, price="150.000")
    first = _received(
        client, admin_headers, product["id"], selling_price="165"
    )
    second = _received(client, admin_headers, product["id"], unit_cost="88")
    _set_purchase_dates(db, [first, second], [0, 5])

    body = _history(client, admin_headers, product["id"])
    newest = body["items"][0]
    oldest = body["items"][1]
    # Newest line carried no price request → NULL, never invented.
    assert newest["selling_price"] is None
    assert Decimal(str(oldest["selling_price"])) == Decimal("165.000")


def test_wholesale_and_avg_cost_untouched(client, admin_headers, db):
    product = _create_product(
        client,
        admin_headers,
        price="150.000",
        wholesale_price="140.000",
        wholesale_min_qty="12",
    )
    _received(client, admin_headers, product["id"], selling_price="170")
    db.expire_all()
    stored = db.get(Product, uuid.UUID(product["id"]))
    assert Decimal(str(stored.price)) == Decimal("170.000")
    assert Decimal(str(stored.wholesale_price)) == Decimal("140.000")
    assert Decimal(str(stored.wholesale_min_qty)) == Decimal("12.000")


# ── Unit conversion ──────────────────────────────────────────────────────
#
# A purchase line's unit_cost is per DOCUMENT unit (per Box when a purchase
# unit is selected). The history therefore reports base_unit_cost — the
# only figure comparable with a purchase entered in a different package.


def _create_purchase_unit(
    client, headers, product_id: str, *, name="Box", multiplier="12"
) -> dict:
    resp = client.post(
        f"/api/v1/products/{product_id}/purchase-units",
        json={"name": name, "multiplier": multiplier},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_variant(
    client, headers, product_id: str, *, name="Rouge", price=None
) -> dict:
    payload: dict = {"name": name}
    if price is not None:
        payload["price"] = price
    resp = client.post(
        f"/api/v1/products/{product_id}/variants",
        json=payload,
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _post_lines(
    client, headers, lines: list[dict], *, receive=True, paid=None
):
    total = sum(
        (
            Decimal(str(line["quantity"])) * Decimal(str(line["unit_cost"]))
            for line in lines
        ),
        Decimal("0"),
    )
    return client.post(
        "/api/v1/purchases",
        json={
            "lines": lines,
            "paid": str(paid if paid is not None else total),
            "receive": receive,
        },
        headers=headers,
    )


def test_package_purchase_reports_base_unit_cost(client, admin_headers):
    product = _create_product(client, admin_headers, price="150.000")
    unit = _create_purchase_unit(client, admin_headers, product["id"])
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "purchase_unit_id": unit["id"],
                "quantity": "2",
                "unit_cost": "2400",
            }
        ],
    )
    assert resp.status_code == 201, resp.text

    item = _history(client, admin_headers, product["id"])["latest"]
    # The document cost stays the box price …
    assert Decimal(str(item["unit_cost"])) == Decimal("2400.000")
    assert item["purchase_unit_name"] == "Box"
    # … and the comparable base cost is one box divided by its multiplier.
    assert Decimal(str(item["unit_multiplier"])) == Decimal("12.000")
    assert Decimal(str(item["base_unit_cost"])) == Decimal("200.000")


def test_base_purchase_base_unit_cost_equals_unit_cost(client, admin_headers):
    product = _create_product(client, admin_headers)
    _received(client, admin_headers, product["id"], unit_cost="80")
    item = _history(client, admin_headers, product["id"])["latest"]
    assert Decimal(str(item["base_unit_cost"])) == Decimal("80.000")
    assert item["unit_multiplier"] is None


# ── Variants ─────────────────────────────────────────────────────────────


def test_variant_history_is_scoped_to_its_own_lines(client, admin_headers):
    product = _create_product(client, admin_headers)
    red = _create_variant(client, admin_headers, product["id"], name="Rouge")
    blue = _create_variant(client, admin_headers, product["id"], name="Bleu")
    for variant, cost in ((red, "100"), (blue, "260")):
        resp = _post_lines(
            client,
            admin_headers,
            [
                {
                    "product_id": product["id"],
                    "variant_id": variant["id"],
                    "quantity": "1",
                    "unit_cost": cost,
                }
            ],
        )
        assert resp.status_code == 201, resp.text

    red_history = _history(
        client, admin_headers, product["id"], variant_id=red["id"]
    )
    blue_history = _history(
        client, admin_headers, product["id"], variant_id=blue["id"]
    )
    assert Decimal(str(red_history["latest"]["unit_cost"])) == Decimal("100.000")
    assert Decimal(str(blue_history["latest"]["unit_cost"])) == Decimal("260.000")
    # Each scope only sees its own lines.
    assert red_history["total"] == 1
    assert blue_history["total"] == 1
    # The base-product view excludes both variant lines.
    base = _history(client, admin_headers, product["id"], base_only=True)
    assert base["total"] == 0
    assert base["latest"] is None
    # The unscoped product view still returns every line (history dialog).
    assert _history(client, admin_headers, product["id"])["total"] == 2


def test_history_rejects_variant_of_another_product(client, admin_headers):
    product = _create_product(client, admin_headers)
    other = _create_product(client, admin_headers)
    variant = _create_variant(client, admin_headers, other["id"])
    resp = client.get(
        "/api/v1/purchases/history",
        params={"product_id": product["id"], "variant_id": variant["id"]},
        headers=admin_headers,
    )
    assert resp.status_code == 404, resp.text


def test_variant_line_updates_the_variant_price_not_the_product(
    client, admin_headers, db
):
    from app.models.catalog import ProductVariant

    product = _create_product(client, admin_headers, price="150.000")
    red = _create_variant(client, admin_headers, product["id"], name="Rouge")
    blue = _create_variant(
        client, admin_headers, product["id"], name="Bleu", price="300"
    )
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "variant_id": red["id"],
                "quantity": "1",
                "unit_cost": "80",
                "selling_price": "180",
            }
        ],
    )
    assert resp.status_code == 201, resp.text

    # The base product and the sibling variant keep their prices …
    assert _price(db, product["id"]) == Decimal("150.000")
    db.expire_all()
    stored = db.get(ProductVariant, uuid.UUID(red["id"]))
    assert Decimal(str(stored.price)) == Decimal("180.000")
    sibling = db.get(ProductVariant, uuid.UUID(blue["id"]))
    assert Decimal(str(sibling.price)) == Decimal("300.000")

    # … and the audit points at the VARIANT, not the product.
    audits = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(red["id"]),
            AuditLog.entity_type == "product_variant",
        )
    ).scalars().all()
    assert len(audits) == 1
    assert "catalog" not in (audits[0].details or "")


# ── Duplicate product lines ──────────────────────────────────────────────


def test_conflicting_selling_prices_on_one_purchase_are_rejected(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers, price="150.000")
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "1",
                "unit_cost": "80",
                "selling_price": "180",
            },
            {
                "product_id": product["id"],
                "quantity": "1",
                "unit_cost": "82",
                "selling_price": "195",
            },
        ],
    )
    assert resp.status_code in (400, 422), resp.text
    assert _price(db, product["id"]) == Decimal("150.000")



def test_identical_selling_prices_on_repeated_lines_are_allowed(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers, price="150.000")
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "quantity": "1",
                "unit_cost": "80",
                "selling_price": "180",
            },
            {
                "product_id": product["id"],
                "quantity": "2",
                "unit_cost": "82",
                "selling_price": "180.000",
            },
        ],
    )
    assert resp.status_code == 201, resp.text
    assert _price(db, product["id"]) == Decimal("180.000")
    audits = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(product["id"]),
            AuditLog.entity_type == "product",
        )
    ).scalars().all()
    # Applied exactly once, whatever the row order.
    assert len(audits) == 1


def test_conflicting_prices_across_variants_are_not_a_conflict(
    client, admin_headers
):
    product = _create_product(client, admin_headers)
    red = _create_variant(client, admin_headers, product["id"], name="Rouge")
    blue = _create_variant(client, admin_headers, product["id"], name="Bleu")
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "variant_id": red["id"],
                "quantity": "1",
                "unit_cost": "80",
                "selling_price": "180",
            },
            {
                "product_id": product["id"],
                "variant_id": blue["id"],
                "quantity": "1",
                "unit_cost": "90",
                "selling_price": "210",
            },
        ],
    )
    assert resp.status_code == 201, resp.text


# ── Posting order policy ─────────────────────────────────────────────────


def test_last_successful_posting_wins(client, admin_headers, db):
    """Documented policy: the invoice that posts LAST sets the price.

    An older draft received after a newer invoice therefore wins — posting
    is the operator's current intent, and no receipt is order-independent
    across documents.
    """
    product = _create_product(client, admin_headers, price="150.000")
    newer = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="80",
        selling_price="200",
    )
    older = _received(
        client,
        admin_headers,
        product["id"],
        unit_cost="80",
        selling_price="120",
        receive=False,
    )
    # The older document is dated BEFORE the newer one.
    _set_purchase_dates(db, [newer, older], [5, 0])
    assert _price(db, product["id"]) == Decimal("200.000")

    resp = client.post(
        f"/api/v1/purchases/{older['id']}/receive", headers=admin_headers
    )
    assert resp.status_code == 200, resp.text
    assert _price(db, product["id"]) == Decimal("120.000")


def test_fractional_multiplier_converts_to_base_unit(client, admin_headers):
    """KG/GRAM and M/CM: the multiplier is the conversion, so a sub-1
    package (a gram bought while stock is in kg) still reports a comparable
    base cost."""
    product = _create_product(client, admin_headers, unit="kg")
    gram = _create_purchase_unit(
        client,
        admin_headers,
        product["id"],
        name="Gramme",
        multiplier="0.001",
    )
    resp = _post_lines(
        client,
        admin_headers,
        [
            {
                "product_id": product["id"],
                "purchase_unit_id": gram["id"],
                "quantity": "500",
                "unit_cost": "0.05",
            }
        ],
    )
    assert resp.status_code == 201, resp.text
    item = _history(client, admin_headers, product["id"])["latest"]
    assert Decimal(str(item["unit_cost"])) == Decimal("0.050")
    # 0,05 per gram × 1 000 grams = 50 per kg.
    assert Decimal(str(item["base_unit_cost"])) == Decimal("50.000")
    assert item["product_unit"] == "kg"


def test_price_targets_are_locked_in_a_deterministic_order(
    client, admin_headers, monkeypatch
):
    """Deadlock avoidance: one posting locks its products by ascending id.

    Two concurrent invoices touching the same products therefore request
    the same locks in the same order, so neither can hold what the other
    waits for. The order is asserted directly because SQLite (used by the
    unit suite) ignores ``SELECT … FOR UPDATE``.
    """
    from app.repositories.catalog import ProductRepository

    products = [_create_product(client, admin_headers) for _ in range(3)]
    calls: list[str] = []
    original = ProductRepository.get_for_update

    def recording(inner_self, product_id):
        calls.append(str(product_id))
        return original(inner_self, product_id)

    monkeypatch.setattr(ProductRepository, "get_for_update", recording)

    lines = [
        {
            "product_id": product["id"],
            "quantity": "1",
            "unit_cost": "10",
            "selling_price": price,
        }
        for product, price in zip(reversed(products), ("11", "12", "13"))
    ]
    resp = _post_lines(client, admin_headers, lines)
    assert resp.status_code == 201, resp.text
    assert calls, "the price pass must take row locks"
    assert calls == sorted(calls)


# ── Route / listing regressions ──────────────────────────────────────────


def test_history_literal_route_is_not_captured_by_the_uuid_route(
    client, admin_headers
):
    """GET /purchases/history must reach the history handler.

    FastAPI matches routes in declaration order. When ``/{purchase_id}``
    is declared first, the literal ``history`` segment is parsed as a UUID
    and the request dies with a PATH validation error (422) — the reported
    ``/purchases/history`` failure. With the static route declared first,
    the missing required ``product_id`` is a QUERY error instead.
    """
    resp = client.get("/api/v1/purchases/history", headers=admin_headers)
    assert resp.status_code == 422, resp.text
    error = resp.json()["error"]
    assert error["code"] == "VALIDATION_ERROR"
    details = error["details"]
    assert any(key.startswith("query.") for key in details), details
    assert not any("purchase_id" in key for key in details), details
    assert "product_id" in error["message"]


def test_purchase_list_returns_existing_rows_with_lines(client, admin_headers):
    """GET /purchases serialises real rows, including their lines.

    Regression: the ORM entity loads EVERY ``purchase_lines`` column, so a
    database that had not been migrated to 0042 answered 500
    (``column purchase_lines.selling_price does not exist``). The list must
    stay a 200 read of existing data, with the nullable selling price
    surfaced as null for rows that predate the column.
    """
    resp = client.get(
        "/api/v1/purchases",
        params={"page": 1, "page_size": 5},
        headers=admin_headers,
    )
    assert resp.status_code == 200, resp.text
    body = resp.json()
    assert isinstance(body["items"], list)
    assert body["page"] == 1
    for item in body["items"]:
        assert isinstance(item["lines"], list)
        for line in item["lines"]:
            assert "selling_price" in line
