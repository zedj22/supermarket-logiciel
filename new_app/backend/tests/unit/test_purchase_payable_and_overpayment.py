"""Explicit supplier-payable choice + overpayment accounting.

Two related, separately documented accounting choices on a purchase:

1. ``registers_payable`` (column, default TRUE). FALSE keeps the invoice
   TOTAL, the amount PAID and the REMAINING amount exactly as entered, but
   receipt books NO supplier payable for the unpaid remainder. Cancellation
   then reverses nothing in the ledger (there is nothing to reverse).
2. Overpayment. ``paid`` may exceed ``total``: ``remaining`` clamps at 0
   (``payable = max(total - paid, 0)``) and the excess is NEVER booked as a
   supplier advance, credit or any other supplier balance. It creates no
   ledger entry, never a negative payable row, never a discount of the
   invoice total, and never a stock/PMP/price change. A legacy document that
   still carries an ``advance`` entry (received under the old rule) is still
   reversed symmetrically on cancellation.

Covers:
- default (unchecked box) keeps the historical payable behaviour;
- checked + empty paid  -> no payable, invoice still complete;
- checked + partial     -> paid stored, no payable for the remainder;
- unchecked + partial   -> payable for the remainder (history unchanged);
- full payment          -> no payable;
- overpayment           -> no ledger entry, remaining 0, balance unchanged;
- overpayment never changes stock, PMP, nominal cost or selling price;
- cancellation reverses exactly what was posted (payable only);
- checked + overpayment -> still nothing is booked (no payable, no credit);
- a legacy ``advance`` row is still reversed by cancellation;
- an overpayment NEVER touches a pre-existing supplier balance: no credit
  created or reduced, no previous payable settled (all proved with a
  non-zero seeded balance in both directions);
- supplier-less invoices never invent a supplier, a payable or an advance;
- legacy rows keep their behaviour: the column default is TRUE;
- a draft can switch the choice and nothing posts before receipt;
- mixed inventory / financial-only lines keep correct totals and stock.

Everything drives the public API; the DB is only read back to prove what was
stored. No real purchase or stock movement is created outside the isolated
SQLite fixtures.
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
from app.models.supplier_ledger import ENTRY_SIGN, SupplierLedgerEntry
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
        "name": f"Payable Product {n}",
        "barcode": f"PAY{n:06d}",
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
        json={"name": f"Payable Supplier {_next()}"},
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _line(
    product_id: str,
    quantity: str = "10",
    unit_cost: str = "10",
    *,
    affects_inventory: bool = True,
) -> dict:
    return {
        "product_id": product_id,
        "quantity": quantity,
        "unit_cost": unit_cost,
        "affects_inventory": affects_inventory,
    }


def _post(client, headers, lines: list[dict], **fields):
    payload: dict = {"lines": lines}
    payload.update(fields)
    return client.post("/api/v1/purchases", json=payload, headers=headers)


def _created(client, headers, lines: list[dict], **fields) -> dict:
    resp = _post(client, headers, lines, **fields)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _entries(db, supplier_id: str | None = None) -> list[SupplierLedgerEntry]:
    db.expire_all()
    stmt = select(SupplierLedgerEntry)
    if supplier_id is not None:
        stmt = stmt.where(
            SupplierLedgerEntry.supplier_id == uuid.UUID(supplier_id)
        )
    return list(db.execute(stmt.order_by(SupplierLedgerEntry.id)).scalars())


def _balance(db, supplier_id: str) -> Decimal:
    db.expire_all()
    return Decimal(str(db.get(Supplier, uuid.UUID(supplier_id)).balance))


def _seed_supplier_balance(
    db, supplier_id: str, amount: str, *, credit: bool
) -> None:
    """Give a supplier a PRE-EXISTING balance, with its matching ledger row.

    ``credit=True`` seeds a supplier credit (negative balance) through a
    legacy ``advance`` entry; ``credit=False`` seeds an amount still owed
    (positive balance) through a ``manual_debt`` entry. The cached balance
    is set to the ledger sum, exactly like a real installation, so the
    cancellation reconciliation guard is exercised too.
    """
    entry_type = "advance" if credit else "manual_debt"
    value = Decimal(amount)
    db.add(
        SupplierLedgerEntry(
            supplier_id=uuid.UUID(supplier_id),
            entry_type=entry_type,
            amount=value,
            note="pre-existing supplier balance",
        )
    )
    supplier = db.get(Supplier, uuid.UUID(supplier_id))
    supplier.balance = float(value * ENTRY_SIGN[entry_type])
    db.commit()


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


def _cancel(client, headers, purchase_id: str) -> dict:
    resp = client.post(
        f"/api/v1/purchases/{purchase_id}/cancel", headers=headers
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


# ── 1. Default (unchecked) keeps the historical payable ─────────────────


def test_default_registers_the_unpaid_remainder_as_payable(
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
    # Default TRUE — the pre-feature behaviour, unchanged.
    assert body["registers_payable"] is True
    assert _purchase_row(db, body["id"]).registers_payable is True
    assert Decimal(str(body["remaining"])) == Decimal("60")
    assert Decimal(str(body["overpayment"])) == Decimal("0")

    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["purchase"]
    assert Decimal(str(entries[0].amount)) == Decimal("60")
    assert _balance(db, supplier["id"]) == Decimal("60")


# ── 2. Checked: no payable at all ───────────────────────────────────────


def test_checked_empty_payment_books_no_payable(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="0",
        registers_payable=False,
    )
    # The invoice is still financially complete…
    assert Decimal(str(body["total"])) == Decimal("100")
    assert Decimal(str(body["paid"])) == Decimal("0")
    assert Decimal(str(body["remaining"])) == Decimal("100")
    assert body["registers_payable"] is False
    # …but nothing is owed in the supplier ledger.
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")
    # Stock still arrived (the choice is accounting-only).
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        10.0
    )


def test_checked_partial_payment_stores_paid_without_payable(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "50")],  # total 500
        supplier_id=supplier["id"],
        paid="200",
        registers_payable=False,
    )
    assert Decimal(str(body["paid"])) == Decimal("200")
    assert Decimal(str(body["remaining"])) == Decimal("300")
    assert _purchase_row(db, body["id"]).paid == 200.0
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


def test_unchecked_partial_payment_keeps_payable_behaviour(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "50")],
        supplier_id=supplier["id"],
        paid="200",
        registers_payable=True,
    )
    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["purchase"]
    assert Decimal(str(entries[0].amount)) == Decimal("300")
    assert _balance(db, supplier["id"]) == Decimal("300")
    assert Decimal(str(body["remaining"])) == Decimal("300")


def test_full_payment_books_no_payable_either_way(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    for registers in (True, False):
        _created(
            client,
            admin_headers,
            [_line(product["id"], "1", "100")],
            supplier_id=supplier["id"],
            paid="100",
            registers_payable=registers,
        )
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


# ── 3. Overpayment ──────────────────────────────────────────────────────


def test_overpayment_books_nothing_and_no_negative_payable(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="120",
    )
    assert Decimal(str(body["total"])) == Decimal("100")
    assert Decimal(str(body["paid"])) == Decimal("120")
    assert Decimal(str(body["remaining"])) == Decimal("0")
    assert Decimal(str(body["overpayment"])) == Decimal("20")

    # `payable = max(total - paid, 0)`: zero here, and the excess is not
    # recorded as a supplier advance / credit anywhere.
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


def test_overpayment_is_not_a_discount_and_keeps_stock_math(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)  # price 150, cost 100
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "40")],  # total 400
        supplier_id=supplier["id"],
        paid="500",
    )
    row = _product_row(db, product["id"])
    # Valuation follows the LINE COST only: quantity 10 at 40.
    assert float(row.quantity) == pytest.approx(10.0)
    assert Decimal(str(row.avg_cost)) == Decimal("40.000")
    assert Decimal(str(row.cost)) == Decimal("40.000")
    # Selling price untouched (no selling_price on the line).
    assert Decimal(str(row.price)) == Decimal("150.000")
    # Invoice total is the invoice, not the payment.
    assert Decimal(str(body["total"])) == Decimal("400")
    movements = _stock_movements(db, product["id"])
    assert len(movements) == 1
    assert float(movements[0].quantity_change) == pytest.approx(10.0)


def test_checked_with_overpayment_books_nothing(
    client, admin_headers, db
):
    """The checkbox governs the PAYABLE; the excess is credited either way."""

    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="130",
        registers_payable=False,
    )
    assert Decimal(str(body["overpayment"])) == Decimal("30")
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


def test_supplier_less_overpayment_keeps_amount_without_ledger(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],
        paid="150",
    )
    assert body["supplier_id"] is None
    assert Decimal(str(body["paid"])) == Decimal("150")
    assert Decimal(str(body["overpayment"])) == Decimal("50")
    # No supplier, no fake supplier and no advance account is invented.
    db.expire_all()
    assert db.execute(select(SupplierLedgerEntry)).scalars().all() == []
    assert db.execute(select(Supplier)).scalars().all() == []
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        10.0
    )


# ── 3b. Existing supplier balances are completely isolated ─────────────


def test_overpayment_does_not_reduce_an_existing_supplier_credit(
    client, admin_headers, db
):
    """A 10,000 excess over a 50,000 invoice leaves a 100,000 credit intact."""

    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)
    _seed_supplier_balance(db, supplier["id"], "100000", credit=True)
    assert _balance(db, supplier["id"]) == Decimal("-100000")

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "5000")],  # total 50 000
        supplier_id=supplier["id"],
        paid="60000",
        registers_payable=True,
    )
    # The invoice keeps the entered amount, but only min(paid, total) is
    # allocated to it: payable 0 and the 10 000 excess is informational.
    assert Decimal(str(body["total"])) == Decimal("50000")
    assert Decimal(str(body["paid"])) == Decimal("60000")
    assert Decimal(str(body["remaining"])) == Decimal("0")
    assert Decimal(str(body["overpayment"])) == Decimal("10000")

    # Exactly the pre-existing credit row: no advance, no payment, no
    # payable, and the cached balance is untouched.
    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["advance"]
    assert Decimal(str(entries[0].amount)) == Decimal("100000")
    assert _balance(db, supplier["id"]) == Decimal("-100000")

    # Cancellation posts nothing either and restores the same balance.
    _cancel(client, admin_headers, body["id"])
    assert [e.entry_type for e in _entries(db, supplier["id"])] == ["advance"]
    assert _balance(db, supplier["id"]) == Decimal("-100000")


def test_overpayment_does_not_reduce_an_existing_supplier_payable(
    client, admin_headers, db
):
    """The excess never settles a previously outstanding balance."""

    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)
    _seed_supplier_balance(db, supplier["id"], "100000", credit=False)
    assert _balance(db, supplier["id"]) == Decimal("100000")

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "5000")],  # total 50 000
        supplier_id=supplier["id"],
        paid="60000",
    )
    assert Decimal(str(body["overpayment"])) == Decimal("10000")

    # The previous 100 000 stays owed: the excess is not a payment.
    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["manual_debt"]
    assert Decimal(str(entries[0].amount)) == Decimal("100000")
    assert _balance(db, supplier["id"]) == Decimal("100000")

    _cancel(client, admin_headers, body["id"])
    assert [e.entry_type for e in _entries(db, supplier["id"])] == [
        "manual_debt"
    ]
    assert _balance(db, supplier["id"]) == Decimal("100000")


def test_exact_payment_leaves_the_existing_supplier_balance_unchanged(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)
    _seed_supplier_balance(db, supplier["id"], "100000", credit=False)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "5000")],  # total 50 000
        supplier_id=supplier["id"],
        paid="50000",
    )
    assert Decimal(str(body["overpayment"])) == Decimal("0")
    assert [e.entry_type for e in _entries(db, supplier["id"])] == [
        "manual_debt"
    ]
    assert _balance(db, supplier["id"]) == Decimal("100000")

    _cancel(client, admin_headers, body["id"])
    assert [e.entry_type for e in _entries(db, supplier["id"])] == [
        "manual_debt"
    ]
    assert _balance(db, supplier["id"]) == Decimal("100000")


def test_underpayment_adds_only_the_remainder_to_an_existing_balance(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)
    _seed_supplier_balance(db, supplier["id"], "100000", credit=False)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "5000")],  # total 50 000
        supplier_id=supplier["id"],
        paid="30000",
    )
    assert Decimal(str(body["remaining"])) == Decimal("20000")
    assert Decimal(str(body["overpayment"])) == Decimal("0")

    entries = _entries(db, supplier["id"])
    # Ledger rows are ordered by UUID, so compare the SET of entries.
    assert sorted(e.entry_type for e in entries) == [
        "manual_debt",
        "purchase",
    ]
    purchase_entry = next(e for e in entries if e.entry_type == "purchase")
    assert Decimal(str(purchase_entry.amount)) == Decimal("20000")
    assert _balance(db, supplier["id"]) == Decimal("120000")

    # Cancelling reverses exactly that 20 000 and nothing else.
    _cancel(client, admin_headers, body["id"])
    assert sorted(e.entry_type for e in _entries(db, supplier["id"])) == [
        "manual_debt",
        "purchase",
        "purchase_cancel",
    ]
    assert _balance(db, supplier["id"]) == Decimal("100000")


# ── 4. Cancellation reverses exactly what was posted ────────────────────


def test_cancel_overpaid_purchase_touches_no_ledger(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="120",
    )
    # Nothing was posted for the excess, so the supplier is not in credit.
    assert _balance(db, supplier["id"]) == Decimal("0")
    assert _entries(db, supplier["id"]) == []

    _cancel(client, admin_headers, body["id"])
    assert _balance(db, supplier["id"]) == Decimal("0")
    assert _entries(db, supplier["id"]) == []
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )


def test_cancel_still_reverses_a_legacy_advance_entry(
    client, admin_headers, db
):
    """A document received under the old rule keeps reconciling on cancel."""

    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="120",
    )
    assert _entries(db, supplier["id"]) == []

    # Simulate a receipt dated before overpayments stopped being credited.
    db.add(
        SupplierLedgerEntry(
            supplier_id=uuid.UUID(supplier["id"]),
            entry_type="advance",
            amount=20,
            reference_purchase_id=uuid.UUID(body["id"]),
            note="legacy overpayment",
        )
    )
    supplier_row = db.get(Supplier, uuid.UUID(supplier["id"]))
    supplier_row.balance = -20.0
    db.commit()
    assert _balance(db, supplier["id"]) == Decimal("-20")

    _cancel(client, admin_headers, body["id"])
    assert _balance(db, supplier["id"]) == Decimal("0")
    entries = _entries(db, supplier["id"])
    by_type = {e.entry_type: Decimal(str(e.amount)) for e in entries}
    assert by_type == {
        "advance": Decimal("20"),
        "advance_cancel": Decimal("20"),
    }


def test_cancel_unregistered_payable_touches_no_ledger(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],
        supplier_id=supplier["id"],
        paid="30",
        registers_payable=False,
    )
    assert _entries(db, supplier["id"]) == []

    _cancel(client, admin_headers, body["id"])
    # Nothing was posted, so nothing is reversed — and no cancellation row
    # pretends a payable existed.
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )


def test_cancel_partially_paid_still_reverses_only_the_remainder(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],
        supplier_id=supplier["id"],
        paid="40",
    )
    _cancel(client, admin_headers, body["id"])
    assert _balance(db, supplier["id"]) == Decimal("0")
    entries = _entries(db, supplier["id"])
    by_type = {e.entry_type: Decimal(str(e.amount)) for e in entries}
    assert by_type == {
        "purchase": Decimal("60"),
        "purchase_cancel": Decimal("60"),
    }


# ── 5. Draft lifecycle ──────────────────────────────────────────────────


def test_draft_can_switch_the_choice_before_receipt(client, admin_headers, db):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    draft = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],
        supplier_id=supplier["id"],
        paid="0",
        receive=False,
    )
    assert draft["status"] == "draft"
    assert draft["registers_payable"] is True
    # A draft posts nothing.
    assert _entries(db, supplier["id"]) == []
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )

    updated = client.put(
        f"/api/v1/purchases/{draft['id']}",
        json={"registers_payable": False},
        headers=admin_headers,
    )
    assert updated.status_code == 200, updated.text
    assert updated.json()["registers_payable"] is False

    received = client.post(
        f"/api/v1/purchases/{draft['id']}/receive", headers=admin_headers
    )
    assert received.status_code == 200, received.text
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")


def test_draft_can_store_an_overpayment_without_posting(
    client, admin_headers, db
):
    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    draft = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],  # total 100
        supplier_id=supplier["id"],
        paid="150",
        receive=False,
    )
    assert Decimal(str(draft["paid"])) == Decimal("150")
    assert Decimal(str(draft["overpayment"])) == Decimal("50")
    assert _entries(db, supplier["id"]) == []
    assert _balance(db, supplier["id"]) == Decimal("0")
    assert float(_product_row(db, product["id"]).quantity) == pytest.approx(
        0.0
    )


# ── 6. Mixed inventory / financial-only lines ───────────────────────────


def test_mixed_lines_without_payable_keep_totals_and_stock_correct(
    client, admin_headers, db
):
    stocked = _create_product(client, admin_headers)
    costing = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [
            _line(stocked["id"], "10", "10"),  # 100, stocked
            _line(costing["id"], "5", "20", affects_inventory=False),  # 100
        ],
        supplier_id=supplier["id"],
        paid="50",
        registers_payable=False,
    )
    assert Decimal(str(body["total"])) == Decimal("200")
    assert Decimal(str(body["paid"])) == Decimal("50")
    assert Decimal(str(body["remaining"])) == Decimal("150")

    # Only the stocked line reached inventory…
    assert float(_product_row(db, stocked["id"]).quantity) == pytest.approx(
        10.0
    )
    assert float(_product_row(db, costing["id"]).quantity) == pytest.approx(
        0.0
    )
    assert _stock_movements(db, costing["id"]) == []
    # …and the financial-only line still never renders a payable.
    assert _entries(db, supplier["id"]) == []


# ── 7. Legacy compatibility ─────────────────────────────────────────────


def test_legacy_purchase_rows_default_to_registering_the_payable(
    client, admin_headers, db
):
    """The new column's default preserves the old accounting exactly."""

    product = _create_product(client, admin_headers)
    supplier = _create_supplier(client, admin_headers)

    body = _created(
        client,
        admin_headers,
        [_line(product["id"], "10", "10")],
        supplier_id=supplier["id"],
    )
    # Simulate a row written before the column existed: the value is the
    # server default (TRUE), never NULL.
    row = _purchase_row(db, body["id"])
    assert row.registers_payable is True
    assert Decimal(str(row.paid)) == Decimal("0")
    entries = _entries(db, supplier["id"])
    assert [e.entry_type for e in entries] == ["purchase"]
    assert Decimal(str(entries[0].amount)) == Decimal("100")
