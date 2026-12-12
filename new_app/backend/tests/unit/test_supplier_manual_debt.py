"""Manual supplier debt (payable adjustment) — API + ledger contract.

A manual debt raises a supplier payable WITHOUT a purchase. These tests
pin the behaviour required by the feature request:

1. 4 500 payable + 2 000 manual debt -> 6 500
2. the entry appears in the supplier debt register (`manual_debt`)
3. paying 6 500 settles the payable to exactly 0
4. a partial payment reduces the outstanding balance correctly
5. several manual debts accumulate with correct running balances
6. invalid amounts / missing description are rejected
7. no purchase invoice, stock quantity or inventory movement is created
8. the balance is persisted (re-read from a fresh session)
9. history + running balances stay correctly ordered (incl. back-dating)
10. the existing purchase/payment behaviour is unchanged
plus: authorization (supplier_manage), idempotency, audit trail,
archive guard and ledger-projection reconciliation.
"""

from __future__ import annotations

import time
import uuid
from datetime import datetime, timedelta, timezone
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, func, select
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.audit import AuditLog
from app.models.catalog import Product
from app.models.enums import AuditAction
from app.models.inventory import InventoryMovement
from app.models.party import Supplier
from app.models.purchase import Purchase
from app.models.supplier_ledger import SupplierLedgerEntry
from app.repositories.purchase import SupplierLedgerEntryRepository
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
def session_factory(engine):
    return sessionmaker(bind=engine, autoflush=False)


@pytest.fixture()
def db(engine, session_factory):
    session = session_factory()
    from app.core.seed import seed_roles_and_permissions

    seed_roles_and_permissions(session)
    service = AuthService(session)
    service.setup_first_admin(name="Admin", pin="1234", pin_confirm="1234")
    service.create_user(name="Cashier Ali", pin="3333", role_names=["cashier"])
    session.commit()
    yield session
    session.close()


@pytest.fixture()
def client(engine, session_factory, db):
    def override_get_db():
        session = session_factory()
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


def _create_supplier(client, headers, **overrides) -> dict:
    payload = {"name": "Acme Supplies"}
    payload.update(overrides)
    resp = client.post("/api/v1/suppliers", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _seed_balance(db, supplier_id: str, amount: Decimal) -> None:
    """Seed an authoritative purchase ledger entry + cached balance."""
    supplier = db.get(Supplier, uuid.UUID(supplier_id))
    supplier.balance = float(amount)
    db.add(
        SupplierLedgerEntry(
            supplier_id=supplier.id,
            entry_type="purchase",
            amount=amount,
            note="seed",
        )
    )
    db.commit()


def _add_debt(
    client, headers, supplier_id: str, amount: str, **extra
) -> dict:
    payload = {"amount": amount, "note": "Previous unpaid balance"}
    payload.update(extra)
    resp = client.post(
        f"/api/v1/suppliers/{supplier_id}/manual-debt",
        json=payload,
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _pay(client, headers, supplier_id: str, amount: str, **extra) -> dict:
    payload = {"amount": amount}
    payload.update(extra)
    resp = client.post(
        f"/api/v1/suppliers/{supplier_id}/payments",
        json=payload,
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _balance(client, headers, supplier_id: str) -> Decimal:
    body = client.get(
        f"/api/v1/suppliers/{supplier_id}", headers=headers
    ).json()
    return Decimal(str(body["balance"]))


def _ledger(client, headers, supplier_id: str) -> list[dict]:
    body = client.get(
        f"/api/v1/suppliers/{supplier_id}/ledger", headers=headers
    ).json()
    return body["items"]


# ── 1 + 2: payable increase and register entry ─────────────────────────


def test_manual_debt_raises_4500_payable_to_6500(client, admin_headers, db):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    assert _balance(client, admin_headers, supplier["id"]) == Decimal("4500")

    result = _add_debt(
        client,
        admin_headers,
        supplier["id"],
        "2000",
        note="Previous unpaid balance",
    )
    assert result["entry_type"] == "manual_debt"
    assert Decimal(str(result["amount"])) == Decimal("2000")
    assert Decimal(str(result["balance"])) == Decimal("6500")
    assert result["idempotent_replay"] is False
    assert result["entry_date"] is not None

    assert _balance(client, admin_headers, supplier["id"]) == Decimal("6500")


def test_manual_debt_appears_in_debt_register(client, admin_headers, db):
    supplier = _create_supplier(client, admin_headers, name="Register Co")
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    time.sleep(1.05)
    _add_debt(client, admin_headers, supplier["id"], "2000", note="Transport")

    items = _ledger(client, admin_headers, supplier["id"])
    assert len(items) == 2
    top = items[0]
    assert top["entry_type"] == "manual_debt"
    assert Decimal(str(top["amount"])) == Decimal("2000")
    assert Decimal(str(top["balance_after"])) == Decimal("6500")
    assert top["note"] == "Transport"
    assert top["invoice_number"] is None
    assert top["reference_purchase_id"] is None
    # Authenticated user is recorded on the entry.
    assert top["user_name"] == "Admin"

    # Audit trail rides the same transaction.
    rows = db.execute(
        select(AuditLog).where(
            AuditLog.entity_id == uuid.UUID(supplier["id"]),
            AuditLog.action == AuditAction.ADJUSTMENT.value,
        )
    ).scalars().all()
    assert len(rows) == 1
    assert "manual supplier debt" in rows[0].details


# ── 3 + 4: existing payment workflow settles it ────────────────────────


def test_paying_6500_after_manual_debt_reaches_zero(client, admin_headers, db):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    _add_debt(client, admin_headers, supplier["id"], "2000")
    # SQLite CURRENT_TIMESTAMP is second-precision: separate the entries
    # so newest-first ordering is the contract under test, not uuid luck.
    time.sleep(1.05)

    paid = _pay(client, admin_headers, supplier["id"], "6500")
    assert Decimal(str(paid["balance"])) == Decimal("0")
    assert _balance(client, admin_headers, supplier["id"]) == Decimal("0")

    items = _ledger(client, admin_headers, supplier["id"])
    assert items[0]["entry_type"] == "payment"
    assert Decimal(str(items[0]["balance_after"])) == Decimal("0")
    assert items[1]["entry_type"] == "manual_debt"
    assert Decimal(str(items[1]["balance_after"])) == Decimal("6500")


def test_partial_payments_reduce_the_manual_debt(client, admin_headers, db):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    _add_debt(client, admin_headers, supplier["id"], "2000")

    first = _pay(client, admin_headers, supplier["id"], "1500")
    assert Decimal(str(first["balance"])) == Decimal("5000")
    second = _pay(client, admin_headers, supplier["id"], "5000")
    assert Decimal(str(second["balance"])) == Decimal("0")

    # Overpayment is still rejected (unchanged rule).
    resp = client.post(
        f"/api/v1/suppliers/{supplier['id']}/payments",
        json={"amount": "1"},
        headers=admin_headers,
    )
    assert resp.status_code == 422


# ── 5: accumulation + ordering ─────────────────────────────────────────


def test_multiple_manual_debts_accumulate_with_running_balances(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    time.sleep(1.05)
    _add_debt(client, admin_headers, supplier["id"], "2000", note="A")
    time.sleep(1.05)
    _add_debt(client, admin_headers, supplier["id"], "500", note="B")
    time.sleep(1.05)
    _add_debt(client, admin_headers, supplier["id"], "250.500", note="C")

    assert _balance(client, admin_headers, supplier["id"]) == Decimal(
        "7250.500"
    )
    items = _ledger(client, admin_headers, supplier["id"])
    # Newest first: C (7250.5), B (7000.5), A (6500), seed purchase (4500).
    assert [i["entry_type"] for i in items] == [
        "manual_debt",
        "manual_debt",
        "manual_debt",
        "purchase",
    ]
    assert [Decimal(str(i["balance_after"])) for i in items] == [
        Decimal("7250.500"),
        Decimal("7000.000"),
        Decimal("6500.000"),
        Decimal("4500.000"),
    ]


def test_backdated_manual_debt_recomputes_running_balance_order(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    backdated = (datetime.now(timezone.utc) - timedelta(days=3)).isoformat()
    _add_debt(
        client,
        admin_headers,
        supplier["id"],
        "2000",
        entry_date=backdated,
        note="Opening balance",
    )

    items = _ledger(client, admin_headers, supplier["id"])
    # Chronological order: the back-dated debt is older than the purchase.
    assert items[-1]["entry_type"] == "manual_debt"
    assert Decimal(str(items[-1]["balance_after"])) == Decimal("2000")
    assert items[0]["entry_type"] == "purchase"
    assert Decimal(str(items[0]["balance_after"])) == Decimal("6500")
    assert _balance(client, admin_headers, supplier["id"]) == Decimal("6500")


def test_tied_entry_timestamps_use_a_stable_id_tie_break(
    client, admin_headers, db
):
    """Two entries with the SAME entry_date never reorder between reads.

    Regression for the tie that made ``test_paying_6500_after_manual_debt_
    reaches_zero`` fail on fast runs: the ledger's newest-first order used
    the random UUID as its only secondary key. Time is the primary key and
    ``id`` is the documented tie-break; this test pins both, with a tied
    timestamp and fixed ids, so the order is fully determined.
    """
    supplier = _create_supplier(client, admin_headers)
    row = db.get(Supplier, uuid.UUID(supplier["id"]))
    row.balance = 1500.0
    stamp = datetime(2026, 12, 11, 9, 0, 0, tzinfo=timezone.utc)
    first_id = uuid.UUID("00000000-0000-0000-0000-000000000001")
    second_id = uuid.UUID("00000000-0000-0000-0000-000000000002")
    db.add_all(
        [
            SupplierLedgerEntry(
                id=first_id,
                supplier_id=row.id,
                entry_type="manual_debt",
                amount=1000,
                note="tie A",
                entry_date=stamp,
            ),
            SupplierLedgerEntry(
                id=second_id,
                supplier_id=row.id,
                entry_type="manual_debt",
                amount=500,
                note="tie B",
                entry_date=stamp,
            ),
        ]
    )
    db.commit()

    first = _ledger(client, admin_headers, supplier["id"])
    second = _ledger(client, admin_headers, supplier["id"])
    # Newest first; ids as the stable tie-break, never insertion luck.
    assert [item["id"] for item in first] == [str(second_id), str(first_id)]
    assert [item["id"] for item in first] == [item["id"] for item in second]
    # The running balance follows the SAME total order (id ascending inside
    # the tie), so the newest row reconciles with the cached balance.
    assert [Decimal(str(item["balance_after"])) for item in first] == [
        Decimal("1500"),
        Decimal("1000"),
    ]
    assert Decimal(str(first[0]["balance_after"])) == _balance(
        client, admin_headers, supplier["id"]
    )


# ── 6: validation ──────────────────────────────────────────────────────


@pytest.mark.parametrize(
    "payload",
    [
        {"amount": "0", "note": "zero"},
        {"amount": "-2000", "note": "negative"},
        {"note": "missing amount"},
        {"amount": "2000"},
        {"amount": "2000", "note": "   "},
        {"amount": "not-a-number", "note": "text"},
        {"amount": "1000000000000", "note": "above NUMERIC(18,3)"},
    ],
)
def test_invalid_manual_debt_is_rejected(
    client, admin_headers, db, payload
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))

    resp = client.post(
        f"/api/v1/suppliers/{supplier['id']}/manual-debt",
        json=payload,
        headers=admin_headers,
    )
    assert resp.status_code == 422, resp.text
    # Nothing was posted.
    assert _balance(client, admin_headers, supplier["id"]) == Decimal("4500")
    entries = db.execute(
        select(SupplierLedgerEntry).where(
            SupplierLedgerEntry.supplier_id == uuid.UUID(supplier["id"]),
            SupplierLedgerEntry.entry_type == "manual_debt",
        )
    ).scalars().all()
    assert entries == []


# ── 7: no purchase / stock / movement side effects ─────────────────────


def test_manual_debt_creates_no_purchase_or_inventory_side_effects(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    before = {
        "purchases": db.scalar(select(func.count()).select_from(Purchase)),
        "movements": db.scalar(
            select(func.count()).select_from(InventoryMovement)
        ),
        "products": db.scalar(select(func.count()).select_from(Product)),
    }

    _add_debt(client, admin_headers, supplier["id"], "2000")

    db.expire_all()
    after = {
        "purchases": db.scalar(select(func.count()).select_from(Purchase)),
        "movements": db.scalar(
            select(func.count()).select_from(InventoryMovement)
        ),
        "products": db.scalar(select(func.count()).select_from(Product)),
    }
    assert after == before


# ── 8: persistence + projection reconciliation ─────────────────────────


def test_manual_debt_balance_is_persisted_and_matches_ledger(
    client, admin_headers, db, session_factory
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))
    _add_debt(client, admin_headers, supplier["id"], "2000")

    db.expire_all()
    projection = SupplierLedgerEntryRepository(db).ledger_sum_for_supplier(
        uuid.UUID(supplier["id"])
    )
    assert projection == Decimal("6500")
    assert Decimal(str(db.get(Supplier, uuid.UUID(supplier["id"])).balance)) == (
        Decimal("6500")
    )

    # A brand-new session (simulated restart) reads the same value.
    other = session_factory()
    try:
        row = other.get(Supplier, uuid.UUID(supplier["id"]))
        assert Decimal(str(row.balance)) == Decimal("6500")
        count = other.scalar(
            select(func.count())
            .select_from(SupplierLedgerEntry)
            .where(
                SupplierLedgerEntry.supplier_id == uuid.UUID(supplier["id"]),
                SupplierLedgerEntry.entry_type == "manual_debt",
            )
        )
        assert count == 1
    finally:
        other.close()


# ── Idempotency + guards + RBAC ────────────────────────────────────────


def test_manual_debt_is_idempotent_per_client_request_id(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("4500.000"))

    first = _add_debt(
        client,
        admin_headers,
        supplier["id"],
        "2000",
        client_request_id="manual-001",
    )
    second = _add_debt(
        client,
        admin_headers,
        supplier["id"],
        "2000",
        client_request_id="manual-001",
    )
    assert second["id"] == first["id"]
    assert second["idempotent_replay"] is True
    assert _balance(client, admin_headers, supplier["id"]) == Decimal("6500")

    count = db.scalar(
        select(func.count())
        .select_from(SupplierLedgerEntry)
        .where(
            SupplierLedgerEntry.supplier_id == uuid.UUID(supplier["id"]),
            SupplierLedgerEntry.entry_type == "manual_debt",
        )
    )
    assert count == 1


def test_manual_debt_on_archived_supplier_is_rejected(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    archived = client.delete(
        f"/api/v1/suppliers/{supplier['id']}", headers=admin_headers
    )
    assert archived.status_code == 200

    resp = client.post(
        f"/api/v1/suppliers/{supplier['id']}/manual-debt",
        json={"amount": "2000", "note": "late"},
        headers=admin_headers,
    )
    assert resp.status_code == 422, resp.text
    assert resp.json()["error"]["code"] == "SUPPLIER_ARCHIVED"


def test_manual_debt_unknown_supplier_404(client, admin_headers):
    resp = client.post(
        f"/api/v1/suppliers/{uuid.uuid4()}/manual-debt",
        json={"amount": "2000", "note": "ghost"},
        headers=admin_headers,
    )
    assert resp.status_code == 404
    assert resp.json()["error"]["code"] == "NOT_FOUND"


def test_manual_debt_requires_supplier_manage(client, cashier_headers, db):
    supplier = _create_supplier(client, _login(client, "Admin", "1234"))
    _seed_balance(db, supplier["id"], Decimal("4500.000"))

    resp = client.post(
        f"/api/v1/suppliers/{supplier['id']}/manual-debt",
        json={"amount": "2000", "note": "nope"},
        headers=cashier_headers,
    )
    assert resp.status_code == 403


# ── 10: existing behaviour unchanged ───────────────────────────────────


def test_purchase_then_payment_without_manual_debt_is_unchanged(
    client, admin_headers, db
):
    supplier = _create_supplier(client, admin_headers)
    _seed_balance(db, supplier["id"], Decimal("1000.000"))
    time.sleep(1.05)

    paid = _pay(client, admin_headers, supplier["id"], "400")
    assert Decimal(str(paid["balance"])) == Decimal("600")

    items = _ledger(client, admin_headers, supplier["id"])
    assert [i["entry_type"] for i in items] == ["payment", "purchase"]
    assert Decimal(str(items[1]["balance_after"])) == Decimal("1000")
