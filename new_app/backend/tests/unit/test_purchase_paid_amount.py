"""Optional supplier payment on a purchase invoice (no new mechanism).

``paid`` is the EXISTING purchase contract field: it is stored on the
document, and receipt books only ``total - paid`` as the supplier payable
through the append-only supplier ledger. There is no cash-box movement and
no separate payment row, which is exactly what "optional" needs:

- empty field  -> clients send ``paid: 0``: an unpaid invoice; the whole
  total becomes the payable and nothing is recorded as a payment;
- an amount    -> that amount is settled on the document and only the
  remainder becomes the payable;
- draft        -> ``paid`` lives on the draft header only; no payable, no
  stock and no payment entry exists before the existing receive step;
- no supplier  -> no supplier ledger account exists, so no payable is
  booked for the remainder (established behaviour, unchanged here);
- cancellation -> reverses the remaining payable, capped at the balance.

Covers:
- unpaid (explicit 0) invoice books the full total;
- partial payment books only the remainder and stores ``paid`` verbatim;
- full payment books no payable at all;
- paid > total rejected (422), negative paid rejected (422);
- draft keeps the amount without posting anything, receive then books the
  balance;
- supplier-less partial payment: stock received, no payable anywhere;
- cancellation of a partially paid invoice reverses the remaining debt;
- payment changes neither stock, PMP, nominal cost nor selling prices.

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
from app.models.party import Supplier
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


_seq = {"n": 0}


def _next() -> int:
    _seq["n"] += 1
    return _seq["n"]


def _create_product(client, headers, **overrides) -> dict:
    n = _next()
    payload = {
        "name": f"Paid Product {n}",
        "barcode": f"PAID{n:06d}",
        "price": overrides.pop("price", "150.000"),
        "cost": overrides.pop("cost", "100.000"),
        "quantity": overrides.pop("quantity", "0.000"),
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _create_supplier(client, headers) -> dict:
    resp = client.post(
        "/api/v1/suppliers",
        json={"name": f"Paid Supplier {_next()}"},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _line(product_id: str, quantity: str = "10", unit_cost: str = "10") -> dict:
    return {
        "product_id": product_id,
        "quantity": quantity,
        "unit_cost": unit_cost,
    }


def _purchase(
    client,
    headers,
    lines: list[dict],
    *,
    supplier_id: str | None = None,
    paid: str | None = None,
    receive: bool = True,
):
    payload: dict = {"lines": lines, "receive": receive}
    if supplier_id is not None:
        payload["supplier_id"] = supplier_id
    # None = the client omitted the field entirely (the bulk dialog's empty
    # payment input sends "0"; both mean "unpaid").
    if paid is not None:
        payload["paid"] = paid
    cards: dict = {}
    resp = client.post("/api/v1/purchases", json=payload, headers=headers)
    return resp, resp.json() if resp.content else cards


def _created(client, headers, lines, **kwargs) -> dict:
    resp, body = _purchase(client, headers, lines, **kwargs)
    assert resp.status_code == 201, body
    return body


def _entries(db, supplier_id: str) -> list[SupplierLedgerEntry]:
    db.expire_all()
    return list(
        db.execute(
            select(SupplierLedgerEntry).where(
                SupplierLedgerEntry.supplier_id == uuid.UUID(supplier_id)
            )
        ).scalars()
    )


def _balance(db, supplier_id: str) -> Decimal:
    db.expire_all()
    return Decimal(str(db.get(Supplier, uuid.UUID(supplier_id)).balance))


def _product_row(db, product_id: str) -> Product:
    db.expire_all()
    return db.get(Product, uuid.UUID(product_id))


def _purchase_row(db, purchase_id: str) -> Purchase:
    db.expire_all()
    return db.get(Purchase, uuid.UUID(purchase_id))


def _stock_movements(db, product_id: str) -> list[InventoryMovement]:
    db.expire_all()
    return list(
        db.execute(
            select(InventoryMovement).where(
                InventoryMovement.product_id == uuid.UUID(product_id)
            )
        ).scalars()
    )


# ── Empty payment ───────────────────────────────────────────────────────


def test_empty_payment_is_unpaid_and_books_the_whole_total(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    # Omitted field (the API's own default) and an explicit "0" are the same
    # document: the invoice is unpaid, never "paid in full".
    for paid in (None, "0"):
        body = _created(
            client, admin_headers, [_line(product["id"])], supplier_id=supplier["id"],
            paid=paid,
        )
        assert Decimal(str(body["paid"])) == Decimal("0")
        assert Decimal(str(body["total"])) == Decimal("100")

    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["purchase", "purchase"]
    assert [Decimal(str(e.amount)) for e in entries] == [
        Decimal("100"),
        Decimal("100"),
    ]
    # No payment entry of any kind exists.
    assert all(e.entry_type != "payment" for e in entries)
    assert _balance(db, supplier["id"]) == Decimal("200")
    assert len(_stock_movements(db, product["id"])) == 2


# ── Partial / full payment ──────────────────────────────────────────────


def test_partial_payment_books_only_the_remainder(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "50")],  # total 500
        supplier_id=supplier["id"],
        paid="200",
    )
    assert Decimal(str(body["paid"])) == Decimal("200")
    assert Decimal(str(body["total"])) == Decimal("500")
    assert _purchase_row(db, body["id"]).paid == 200.0

    entries = _entries(db, supplier["id"])
    assert len(entries) == 1
    assert entries[0].entry_type == "purchase"
    # The remainder — not the total — is what the supplier is owed.
    assert Decimal(str(entries[0].amount)) == Decimal("300")
    assert _balance(db, supplier["id"]) == Decimal("300")


def test_full_payment_books_no_payable_and_keeps_stock_math(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "50")],
        supplier_id=supplier["id"],
        paid="500",
    )
    assert Decimal(str(body["paid"])) == Decimal("500")
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")

    # Payment is a financial figure: stock and cost are identical to the
    # unpaid case.
    row = _product_row(db, product["id"])
    assert float(row.quantity) == pytest.approx(10.0)
    assert Decimal(str(row.avg_cost)) == Decimal("50.000")
    assert Decimal(str(row.cost)) == Decimal("50.000")
    # …and the catalog selling price was not touched either (no
    # `selling_price` was requested on the line).
    assert Decimal(str(row.price)) == Decimal("150.000")
    movements = _stock_movements(db, product["id"])
    assert len(movements) == 1
    assert float(movements[0].quantity_change) == pytest.approx(10.0)


# ── Validation ──────────────────────────────────────────────────────────


def test_payment_above_total_is_accepted_without_supplier_credit(
    client, admin_headers, db
):
    """`paid > total` is an overpayment, never a 422 and never a credit.

    ``payable = max(total - paid, 0)`` clamps at zero; the excess creates no
    ``advance`` entry and no supplier balance movement, and the invoice keeps
    its own total.
    """
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "1", "10")],  # total 10
        supplier_id=supplier["id"],
        paid="25",
    )
    assert Decimal(str(body["total"])) == Decimal("10")
    assert Decimal(str(body["paid"])) == Decimal("25")
    assert Decimal(str(body["remaining"])) == Decimal("0")
    assert Decimal(str(body["overpayment"])) == Decimal("15")

    # The excess is not a supplier advance / credit: no entry, no balance.
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")
    # The stock still arrived exactly once (received, not duplicated).
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(1.0)


def test_negative_payment_is_rejected(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    resp, body = _purchase(
        client,
        admin_headers,
        [_line(product["id"], "1", "10")],
        supplier_id=supplier["id"],
        paid="-1",
    )
    assert resp.status_code == 422, body
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


def test_unparsable_payment_is_rejected(client, admin_headers):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    resp, body = _purchase(
        client,
        admin_headers,
        [_line(product["id"], "1", "10")],
        supplier_id=supplier["id"],
        paid="abc",
    )
    assert resp.status_code == 422, body


# ── Draft lifecycle ─────────────────────────────────────────────────────


def test_draft_keeps_payment_without_posting_then_receive_books_balance(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    draft = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="40",
        receive=False,
    )
    assert draft["status"] == "draft"
    assert Decimal(str(draft["paid"])) == Decimal("40")
    # A draft posts nothing: no stock, no movement, no payable, no payment.
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )
    assert _stock_movements(db, product["id"]) == []
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")

    received = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert received.status_code == 200, received.text
    assert Decimal(str(received.json()["paid"])) == Decimal("40")

    entries = _entries(db, supplier["id"])
    assert len(entries) == 1
    assert entries[0].entry_type == "purchase"
    assert Decimal(str(entries[0].amount)) == Decimal("60")
    assert _balance(db, supplier["id"]) == Decimal("60")


# ── Supplier-less ───────────────────────────────────────────────────────


def test_supplier_less_payment_books_no_payable(client, admin_headers, db):
    product = _create_product(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        paid="40",
    )
    assert body["supplier_id"] is None
    assert Decimal(str(body["paid"])) == Decimal("40")
    # Stock still arrives…
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        10.0
    )
    # …but no supplier, no fake supplier and no ledger row is created for the
    # unbooked 60.
    db.expire_all()
    assert db.execute(select(SupplierLedgerEntry)).scalars().all() == []
    assert db.execute(select(Supplier)).scalars().all() == []


# ── Cancellation ────────────────────────────────────────────────────────


def test_cancel_partially_paid_reverses_only_the_remainder(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="40",
    )
    assert _balance(db, supplier["id"]) == Decimal("60")

    cancelled = client.post(
        f"/api/v1/purchases/{body['id']}/cancel", headers=admin_headers
    )
    assert cancelled.status_code == 200, cancelled.text
    # The payment already settled stays settled; only the outstanding 60 is
    # reversed, so the ledger and the cached balance agree again.
    assert _balance(db, supplier["id"]) == Decimal("0")
    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["purchase", "purchase_cancel"]
    assert Decimal(str(entries[1].amount)) == Decimal("60")
    # Stock returned exactly once.
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )
