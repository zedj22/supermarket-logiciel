"""Net sales after returns: dashboard + every report surface agree.

Business rule (``docs/PHASE_14_REPORTS_DASHBOARD_ANALYSIS.md`` §5.1):

    Net sales = gross sales after discounts − confirmed sales returns

A return is a posted document (``services/returns.py``: no draft/cancel
state), so every persisted ``returns`` row is a confirmed return and reduces
net sales in the window its ``return_date`` falls in. Gross sales stay
visible untouched, and no payment / debt / supplier / purchase metric is
touched by this rule.

The dashboard's sales card is the net figure (it is the card an operator
reads as "what did we sell"); the gross and the returns sit beside it.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timedelta, timezone
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.core.seed import seed_roles_and_permissions
from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.return_doc import Return
from app.models.sale import Sale
from app.services.auth import AuthService

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------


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


# ---------------------------------------------------------------------------
# Helpers — 10 units at 100 DZD = a 1 000 DZD sale
# ---------------------------------------------------------------------------

_seq = {"n": 0}


def _today():
    return datetime.now(timezone.utc).date()


def _product(client, headers, **overrides) -> dict:
    _seq["n"] += 1
    payload = {
        "name": overrides.pop("name", f"Net Sales Product {_seq['n']}"),
        "barcode": f"NET{_seq['n']:06d}",
        "price": "100.000",
        "cost": "60.000",
        "quantity": "100.000",
        "unit": "piece",
    }
    payload.update(overrides)
    resp = client.post("/api/v1/products", json=payload, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _sale_1000(client, headers, product, quantity="10.000") -> dict:
    resp = client.post(
        "/api/v1/sales",
        json={
            "client_request_id": str(uuid.uuid4()),
            "items": [
                {
                    "product_id": product["id"],
                    "quantity": quantity,
                    "unit_price": "100.000",
                    "line_discount": "0.000",
                }
            ],
            "invoice_discount": "0.000",
            "payment_method": "cash",
            "paid": "1000.000",
            "device_id": "POS-1",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _return(client, headers, sale: dict, quantity: str) -> dict:
    line = next(ln for ln in sale["lines"] if ln["product_id"] is not None)
    resp = client.post(
        "/api/v1/returns",
        json={
            "client_request_id": str(uuid.uuid4()),
            "sale_id": sale["id"],
            "reason": "defective",
            "lines": [{"sale_line_id": line["id"], "quantity": quantity}],
            "device_id": "POS-1",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _financial(client, headers, date_from=None, date_to=None) -> dict:
    day = _today()
    resp = client.get(
        "/api/v1/reports/financial",
        params={
            "date_from": (date_from or day).isoformat(),
            "date_to": (date_to or day).isoformat(),
        },
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _dashboard(client, headers) -> dict:
    resp = client.get("/api/v1/dashboard", headers=headers)
    assert resp.status_code == 200, resp.text
    return resp.json()


def _daily(client, headers, date_from=None, date_to=None) -> dict:
    day = _today()
    resp = client.get(
        "/api/v1/reports/daily",
        params={
            "date_from": (date_from or day).isoformat(),
            "date_to": (date_to or day).isoformat(),
        },
        headers=headers,
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _money(value) -> Decimal:
    return Decimal(str(value))


# ---------------------------------------------------------------------------
# 1–3. The three headline cases
# ---------------------------------------------------------------------------


def test_sale_without_returns_keeps_its_net_value(client, admin_headers):
    product = _product(client, admin_headers)
    _sale_1000(client, admin_headers, product)

    dash = _dashboard(client, admin_headers)
    assert _money(dash["today_sales"]) == Decimal("1000.000")
    assert _money(dash["today_gross_sales"]) == Decimal("1000.000")
    assert _money(dash["today_returns_total"]) == Decimal("0.000")
    assert dash["today_returns_count"] == 0

    fin = _financial(client, admin_headers)
    assert _money(fin["net_sales"]) == Decimal("1000.000")
    assert _money(fin["returns_total"]) == Decimal("0.000")


def test_partial_return_reduces_net_sales(client, admin_headers):
    """1 000 DZD sold, 400 DZD returned → net 600 DZD."""
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "4.000")

    dash = _dashboard(client, admin_headers)
    assert _money(dash["today_sales"]) == Decimal("600.000")
    assert _money(dash["today_gross_sales"]) == Decimal("1000.000")
    assert _money(dash["today_returns_total"]) == Decimal("400.000")
    assert dash["today_returns_count"] == 1

    fin = _financial(client, admin_headers)
    assert _money(fin["net_sales"]) == Decimal("600.000")
    assert _money(fin["sales_after_discounts"]) == Decimal("1000.000")
    assert _money(fin["returns_total"]) == Decimal("400.000")


def test_full_return_reduces_net_sales_to_zero(client, admin_headers):
    """1 000 DZD sold and fully returned → net 0 DZD, not 1 000."""
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "10.000")

    dash = _dashboard(client, admin_headers)
    assert _money(dash["today_sales"]) == Decimal("0.000")
    assert _money(dash["today_gross_sales"]) == Decimal("1000.000")
    assert _money(dash["today_returns_total"]) == Decimal("1000.000")

    fin = _financial(client, admin_headers)
    assert _money(fin["net_sales"]) == Decimal("0.000")


# ---------------------------------------------------------------------------
# 4–6. Accumulation, effectiveness and double counting
# ---------------------------------------------------------------------------


def test_multiple_partial_returns_accumulate(client, admin_headers):
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "3.000")  # 300
    _return(client, admin_headers, sale, "2.000")  # 200

    fin = _financial(client, admin_headers)
    assert _money(fin["returns_total"]) == Decimal("500.000")
    assert fin["returns_count"] == 2
    assert _money(fin["net_sales"]) == Decimal("500.000")

    dash = _dashboard(client, admin_headers)
    assert _money(dash["today_sales"]) == Decimal("500.000")
    assert dash["today_returns_count"] == 2


def test_returns_have_no_draft_or_cancelled_state(client, admin_headers):
    """Only posted returns exist, so a return row is always effective.

    ``services/returns.py`` documents the lifecycle: a return is posted
    immediately (no draft, no cancel, no edit). This guard fails if that
    invariant ever changes, because a soft state would then have to be
    filtered out of the net-sales query too.
    """
    assert not hasattr(Return, "status")
    assert not hasattr(Return, "voided_at")

    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "1.000")
    # A voided sale can never be returned (void/return mutual exclusion).
    voided = client.post(
        f"/api/v1/sales/{sale['id']}/void",
        json={"reason": "wrong item"},
        headers=admin_headers,
    )
    assert voided.status_code == 409, voided.text


def test_a_return_is_counted_exactly_once(client, admin_headers):
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "4.000")

    first = _financial(client, admin_headers)
    second = _financial(client, admin_headers)
    assert _money(first["returns_total"]) == Decimal("400.000")
    assert _money(second["returns_total"]) == Decimal("400.000")
    assert second["returns_count"] == 1
    assert _money(second["net_sales"]) == Decimal("600.000")
    # Both perspectives describe the same single document: the performance
    # figure is not added to the activity figure anywhere.
    assert _money(second["return_activity_total"]) == Decimal("400.000")
    assert second["return_activity_count"] == 1
    assert _money(second["net_sales"]) == _money(
        second["sales_after_discounts"]
    ) - _money(second["returns_total"])


# ---------------------------------------------------------------------------
# 7. Dashboard and reports expose the same gross / returns / net
# ---------------------------------------------------------------------------


def test_dashboard_and_reports_report_the_same_gross_returns_net(
    client, admin_headers
):
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "3.000")

    dash = _dashboard(client, admin_headers)
    fin = _financial(client, admin_headers)
    daily = _daily(client, admin_headers)
    products = client.get(
        "/api/v1/reports/products",
        params={
            "date_from": _today().isoformat(),
            "date_to": _today().isoformat(),
        },
        headers=admin_headers,
    ).json()

    assert _money(dash["today_sales"]) == _money(fin["net_sales"])
    assert _money(dash["today_gross_sales"]) == _money(fin["sales_after_discounts"])
    assert _money(dash["today_returns_total"]) == _money(fin["returns_total"])
    assert _money(dash["today_returns_total"]) == Decimal("300.000")
    assert _money(dash["today_sales"]) == Decimal("700.000")

    # Every report surface restates the same relationship.
    assert _money(daily["totals"]["net_sales"]) == Decimal("700.000")
    assert _money(daily["totals"]["returns_total"]) == Decimal("300.000")
    assert _money(daily["items"][0]["net_sales"]) == Decimal("700.000")
    assert _money(products["totals"]["net_sales"]) == Decimal("700.000")
    assert _money(products["totals"]["gross_sales"]) == Decimal("1000.000")

    # The relationship is arithmetically consistent everywhere.
    for net, gross, returns in (
        (dash["today_sales"], dash["today_gross_sales"], dash["today_returns_total"]),
        (fin["net_sales"], fin["sales_after_discounts"], fin["returns_total"]),
    ):
        assert _money(net) == _money(gross) - _money(returns)


def test_product_row_carries_the_return_of_its_sale(client, admin_headers):
    product = _product(client, admin_headers, name="Returned Widget")
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "4.000")

    body = client.get(
        "/api/v1/reports/products",
        params={
            "date_from": _today().isoformat(),
            "date_to": _today().isoformat(),
        },
        headers=admin_headers,
    ).json()
    row = next(r for r in body["items"] if r["name"] == "Returned Widget")
    assert _money(row["gross"]) == Decimal("1000.000")
    assert _money(row["return_qty"]) == Decimal("4.000")
    assert _money(row["return_amount"]) == Decimal("400.000")
    assert _money(row["net_revenue"]) == Decimal("1000.000")
    # Net of the return: revenue − return, exactly the dashboard's rule.
    assert _money(row["net_revenue"]) - _money(row["return_amount"]) == Decimal(
        "600.000"
    )


# ---------------------------------------------------------------------------
# 8. Date filters — a return keeps its own period
# ---------------------------------------------------------------------------


def _year_returned_sale(client, admin_headers, db, quantity: str):
    """A 1 000 sale dated yesterday, refunded today.

    The December/January shape: the sale owns the earlier period, the refund
    is paid in the later one. Returns ``(sale_day, return_day)``.
    """
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, quantity)
    row = db.get(Sale, uuid.UUID(sale["id"]))
    row.sale_date = row.sale_date - timedelta(days=1)
    db.commit()
    return sale, _today() - timedelta(days=1), _today()


def test_later_return_nets_the_original_sale_and_shows_return_activity(
    client, admin_headers, db
):
    """Perspective A (the sale) and perspective B (the refund) differ.

    1 000 DZD sold yesterday and 400 DZD refunded today:

    * the SALE's period reports 1 000 gross, 400 returned, 600 net — the
      refund belongs to that sale even though it was paid later;
    * the RETURN's period reports 0 gross, 0 returned-on-sales, **400 of
      return activity** — the refund is visible there, once;
    * a window covering both reports 400 once and 600 net.
    """
    _sale, sale_day, return_day = _year_returned_sale(
        client, admin_headers, db, "4.000"
    )

    sale_period = _financial(client, admin_headers, sale_day, sale_day)
    assert _money(sale_period["sales_after_discounts"]) == Decimal("1000.000")
    assert _money(sale_period["returns_total"]) == Decimal("400.000")
    assert sale_period["returns_count"] == 1
    assert _money(sale_period["return_activity_total"]) == Decimal("0.000")
    assert sale_period["return_activity_count"] == 0
    assert _money(sale_period["net_sales"]) == Decimal("600.000")
    assert _money(sale_period["returns_cost"]) == Decimal("240.000")
    assert _money(sale_period["cogs_net"]) == Decimal("360.000")

    return_period = _financial(client, admin_headers, return_day, return_day)
    assert _money(return_period["sales_after_discounts"]) == Decimal("0.000")
    assert _money(return_period["returns_total"]) == Decimal("0.000")
    assert return_period["returns_count"] == 0
    assert _money(return_period["return_activity_total"]) == Decimal("400.000")
    assert return_period["return_activity_count"] == 1
    assert _money(return_period["net_sales"]) == Decimal("0.000")
    assert _money(return_period["returns_cost"]) == Decimal("0.000")

    both = _financial(client, admin_headers, sale_day, return_day)
    assert _money(both["sales_after_discounts"]) == Decimal("1000.000")
    assert _money(both["returns_total"]) == Decimal("400.000")
    assert _money(both["return_activity_total"]) == Decimal("400.000")
    assert _money(both["net_sales"]) == Decimal("600.000")

    # The dashboard's "today" cards are the return period here.
    dash = _dashboard(client, admin_headers)
    assert _money(dash["today_sales"]) == Decimal("0.000")
    assert _money(dash["today_gross_sales"]) == Decimal("0.000")
    assert _money(dash["today_returns_total"]) == Decimal("0.000")
    assert _money(dash["today_return_activity_total"]) == Decimal("400.000")


def test_daily_report_separates_performance_from_activity(
    client, admin_headers, db
):
    _sale, sale_day, return_day = _year_returned_sale(
        client, admin_headers, db, "4.000"
    )

    body = _daily(client, admin_headers, sale_day, return_day)
    rows = {row["date"]: row for row in body["items"]}

    sale_row = rows[sale_day.isoformat()]
    assert _money(sale_row["net_sales"]) == Decimal("600.000")
    assert _money(sale_row["attributed_returns_total"]) == Decimal("400.000")
    assert _money(sale_row["returns_total"]) == Decimal("0.000")
    assert _money(sale_row["cogs_net"]) == Decimal("360.000")

    return_row = rows[return_day.isoformat()]
    assert _money(return_row["net_sales"]) == Decimal("0.000")
    assert _money(return_row["attributed_returns_total"]) == Decimal("0.000")
    assert _money(return_row["returns_total"]) == Decimal("400.000")

    # Totals agree with the financial report for the same window.
    assert _money(body["totals"]["net_sales"]) == Decimal("600.000")
    assert _money(body["totals"]["returns_total"]) == Decimal("400.000")
    assert _money(body["totals"]["return_activity_total"]) == Decimal("400.000")


def test_product_performance_credits_the_later_return_to_the_sale(
    client, admin_headers, db
):
    product = _product(client, admin_headers, name="Seasonal Widget")
    sale = _sale_1000(client, admin_headers, product)
    _return(client, admin_headers, sale, "4.000")
    row = db.get(Sale, uuid.UUID(sale["id"]))
    row.sale_date = row.sale_date - timedelta(days=1)
    db.commit()
    sale_day = _today() - timedelta(days=1)

    body = client.get(
        "/api/v1/reports/products",
        params={
            "date_from": sale_day.isoformat(),
            "date_to": sale_day.isoformat(),
        },
        headers=admin_headers,
    ).json()
    row_item = next(r for r in body["items"] if r["name"] == "Seasonal Widget")
    assert _money(row_item["net_revenue"]) == Decimal("1000.000")
    assert _money(row_item["return_amount"]) == Decimal("400.000")
    assert _money(row_item["return_cost"]) == Decimal("240.000")
    # Net of the later refund: the sale's own period is 600, not 1 000.
    assert (
        _money(row_item["net_revenue"]) - _money(row_item["return_amount"])
        == Decimal("600.000")
    )

    # The return's period has no sale row for it, so nothing is counted twice.
    later = client.get(
        "/api/v1/reports/products",
        params={
            "date_from": _today().isoformat(),
            "date_to": _today().isoformat(),
        },
        headers=admin_headers,
    ).json()
    assert [r for r in later["items"] if r["name"] == "Seasonal Widget"] == []


def test_full_return_in_a_later_period_zeroes_the_sale_performance(
    client, admin_headers, db
):
    """A December sale fully returned in January nets to 0 in December."""
    _sale, sale_day, return_day = _year_returned_sale(
        client, admin_headers, db, "10.000"
    )

    sale_period = _financial(client, admin_headers, sale_day, sale_day)
    assert _money(sale_period["sales_after_discounts"]) == Decimal("1000.000")
    assert _money(sale_period["returns_total"]) == Decimal("1000.000")
    assert _money(sale_period["net_sales"]) == Decimal("0.000")

    return_period = _financial(client, admin_headers, return_day, return_day)
    assert _money(return_period["return_activity_total"]) == Decimal("1000.000")
    assert _money(return_period["returns_total"]) == Decimal("0.000")
    assert _money(return_period["net_sales"]) == Decimal("0.000")


# ---------------------------------------------------------------------------
# 9. Unrelated metrics are untouched
# ---------------------------------------------------------------------------


def test_returns_do_not_change_cash_debt_profit_or_stock_rules(
    client, admin_headers
):
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)

    before = _financial(client, admin_headers)
    _return(client, admin_headers, sale, "4.000")
    after = _financial(client, admin_headers)

    # Cash actually collected is a payment fact, not a sales figure.
    assert _money(after["paid_cash"]) == _money(before["paid_cash"])
    assert _money(after["collected_total"]) == _money(before["collected_total"])
    assert after["invoice_count"] == before["invoice_count"]
    assert _money(after["debt_created"]) == _money(before["debt_created"])

    # The profit rule nets BOTH the refunded revenue and the returned cost
    # (§5.3), and it stays consistent with the net-sales figure.
    assert _money(after["net_sales"]) == Decimal("600.000")
    assert _money(after["returns_cost"]) == Decimal("240.000")
    assert _money(after["cogs_net"]) == _money(after["cogs"]) - _money(
        after["returns_cost"]
    )
    assert _money(after["gross_profit"]) == _money(after["net_sales"]) - _money(
        after["cogs_net"]
    )

    # Supplier and purchase blocks never see a SALES return.
    suppliers = client.get(
        "/api/v1/reports/suppliers",
        params={
            "date_from": _today().isoformat(),
            "date_to": _today().isoformat(),
        },
        headers=admin_headers,
    ).json()
    assert _money(suppliers["purchases_total"]) == Decimal("0.000")
    assert _money(suppliers["supplier_payable"]) == Decimal("0.000")

    # Stock is restored by the return (its own movement rule, unchanged).
    restored = client.get(f"/api/v1/products/{product['id']}", headers=admin_headers)
    assert restored.status_code == 200, restored.text
    assert _money(restored.json()["quantity"]) == Decimal("94.000")


def test_return_of_a_voided_sale_is_rejected(client, admin_headers):
    """An ineffective return (rejected) can never reduce sales."""
    product = _product(client, admin_headers)
    sale = _sale_1000(client, admin_headers, product)
    line = next(ln for ln in sale["lines"] if ln["product_id"] is not None)
    voided = client.post(
        f"/api/v1/sales/{sale['id']}/void",
        json={"reason": "wrong item"},
        headers=admin_headers,
    )
    assert voided.status_code == 200, voided.text

    resp = client.post(
        "/api/v1/returns",
        json={
            "client_request_id": str(uuid.uuid4()),
            "sale_id": sale["id"],
            "reason": "defective",
            "lines": [{"sale_line_id": line["id"], "quantity": "1.000"}],
            "device_id": "POS-1",
        },
        headers=admin_headers,
    )
    assert resp.status_code in (400, 409), resp.text

    fin = _financial(client, admin_headers)
    assert _money(fin["returns_total"]) == Decimal("0.000")
    assert _money(fin["net_sales"]) == Decimal("0.000")
    assert _money(fin["sales_after_discounts"]) == Decimal("0.000")
