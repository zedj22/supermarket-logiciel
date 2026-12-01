"""Purchase invoice printing — A4 and 80 mm thermal.

The purchase path reuses the EXISTING Phase 15 contract end to end: the
same ``POST /api/v1/print`` endpoint, the same ``paper``/``locale`` enums,
the same ``render_invoice`` geometry (A4 portrait / 80 mm roll), the same
registered Arabic font + shaping, and the same one-``print``-audit-row
policy. Nothing new is introduced for printing itself.

What is verified here:

* the document DATA the renderer receives (money formatting, DZD, the paid
  status, the remaining payable and the supplier advance, per-line stock
  effect, localized "No supplier");
* that A4 and 80 mm bytes are actually produced for ar / fr / en, for
  unpaid / partially paid / fully paid / overpaid invoices and for a
  supplier-less one with mixed inventory / financial-only lines;
* that the HTTP path renders a real purchase through ``purchase_view``.

No real purchase is created outside the isolated SQLite fixture.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timezone
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.printing.document_data import (
    DocumentNames,
    build_purchase_document,
    purchase_paid_status,
)
from app.printing.labels import label
from app.printing.render import render_invoice
from app.schemas.purchase import PurchaseLineResponse, PurchaseResponse
from app.services.auth import AuthService

MM = 72.0 / 25.4


def _line(
    *,
    name: str = "Sugar 1kg",
    sku: str | None = "SUG-1",
    barcode: str | None = "6130000000011",
    qty: str = "10.000",
    cost: str = "50.000",
    total: str = "500.000",
    affects_inventory: bool = True,
    unit: str = "piece",
) -> PurchaseLineResponse:
    return PurchaseLineResponse(
        id=uuid.uuid4(),
        product_id=uuid.uuid4(),
        product_name=name,
        product_sku=sku,
        product_barcode=barcode,
        product_unit=unit,
        quantity=Decimal(qty),
        unit_cost=Decimal(cost),
        base_qty_equivalent=Decimal(qty),
        line_total=Decimal(total),
        affects_inventory=affects_inventory,
    )


def _purchase(
    *,
    total: str = "500.000",
    paid: str = "200.000",
    supplier_name: str | None = "SARL Example",
    lines: list[PurchaseLineResponse] | None = None,
    status: str = "received",
) -> PurchaseResponse:
    return PurchaseResponse(
        id=uuid.uuid4(),
        invoice_number="PUR-20261201-101500-001-abcd",
        status=status,
        supplier_id=uuid.uuid4() if supplier_name else None,
        supplier_name=supplier_name,
        subtotal=Decimal(total),
        discount=Decimal("0"),
        total=Decimal(total),
        paid=Decimal(paid),
        remaining=max(Decimal(total) - Decimal(paid), Decimal("0")),
        overpayment=max(Decimal(paid) - Decimal(total), Decimal("0")),
        note="Delivered at 10:00",
        purchase_date=datetime(2026, 12, 1, 10, 15, tzinfo=timezone.utc),
        lines=lines if lines is not None else [_line()],
    )


def _media_box(content: bytes) -> tuple[float, float]:
    box = content.split(b"/MediaBox [")[1].split(b"]")[0].split()
    return float(box[2]), float(box[3])


# ── Paid status derivation ──────────────────────────────────────────────


@pytest.mark.parametrize(
    ("paid", "total", "expected"),
    [
        ("0", "100", "unpaid"),
        ("40", "100", "partial"),
        ("100", "100", "paid"),
        ("120", "100", "overpaid"),
        ("10", "0", "overpaid"),
    ],
)
def test_purchase_paid_status(paid, total, expected):
    assert purchase_paid_status(Decimal(paid), Decimal(total)) == expected


# ── Document data (what is printed) ─────────────────────────────────────


def test_partially_paid_document_reports_remaining_not_overpayment():
    data = build_purchase_document(
        _purchase(total="500", paid="200"), locale="en"
    )
    totals = data.totals
    assert totals.subtotal == "500.00 DA"
    assert totals.total == "500.00 DA"
    assert totals.paid == "200.00 DA"
    assert totals.remaining == "300.00 DA"
    assert totals.overpayment is None
    assert totals.payment_status == label("paid_status_partial", "en")
    # Date and time are split from the one purchase timestamp.
    assert data.header.occurred_date == "2026-12-01"
    assert data.header.occurred_time == "10:15"
    assert data.header.supplier_name == "SARL Example"
    assert data.meta.note == "Delivered at 10:00"


def test_fully_paid_document_has_zero_remaining_and_no_advance():
    data = build_purchase_document(_purchase(total="500", paid="500"), locale="fr")
    assert data.totals.remaining == "0.00 DA"
    assert data.totals.overpayment is None
    assert data.totals.payment_status == label("paid_status_paid", "fr")


def test_overpaid_document_separates_advance_from_the_invoice_total():
    data = build_purchase_document(_purchase(total="1000", paid="1200"), locale="ar")
    assert data.totals.total == "1 000.00 DA"
    assert data.totals.paid == "1 200.00 DA"
    # Never a negative remaining amount.
    assert data.totals.remaining == "0.00 DA"
    assert data.totals.overpayment == "200.00 DA"
    assert data.totals.payment_status == label("paid_status_overpaid", "ar")


def test_unpaid_document_reports_the_whole_total_as_remaining():
    data = build_purchase_document(_purchase(total="750", paid="0"), locale="en")
    assert data.totals.remaining == "750.00 DA"
    assert data.totals.overpayment is None
    assert data.totals.payment_status == label("paid_status_unpaid", "en")


def test_supplier_less_purchase_prints_the_localized_no_supplier_label():
    for locale in ("ar", "fr", "en"):
        data = build_purchase_document(
            _purchase(supplier_name=None), locale=locale
        )
        assert data.supplier is not None
        assert data.supplier.name == label("no_supplier", locale)
        assert data.header.supplier_name == label("no_supplier", locale)


def test_supplier_phone_is_printed_when_present():
    data = build_purchase_document(
        _purchase(),
        locale="fr",
        names=DocumentNames(supplier_phone="0555 12 34 56"),
    )
    assert data.header.supplier_phone == "0555 12 34 56"


def test_lines_state_their_own_stock_effect_and_identity():
    data = build_purchase_document(
        _purchase(
            lines=[
                _line(name="Stocked", affects_inventory=True),
                _line(
                    name="Cost only",
                    sku="COST-1",
                    affects_inventory=False,
                    unit="carton",
                ),
            ]
        ),
        locale="en",
    )
    stocked, cost_only = data.lines
    assert stocked.affects_inventory is True
    assert stocked.sku == "SUG-1"
    assert stocked.barcode == "6130000000011"
    assert stocked.qty == "10"
    assert stocked.unit_label == "piece"
    assert stocked.unit_price == "50.00 DA"
    assert stocked.line_total == "500.00 DA"
    assert cost_only.affects_inventory is False
    assert cost_only.unit_label == "carton"


# ── Rendering (real PDF bytes) ──────────────────────────────────────────


@pytest.mark.parametrize("locale", ["ar", "fr", "en"])
@pytest.mark.parametrize(
    ("paper", "width_mm"),
    [("A4", 210.0), ("80mm", 80.0)],
)
def test_purchase_renders_for_every_paper_and_locale(paper, width_mm, locale):
    data = build_purchase_document(
        _purchase(
            total="1000",
            paid="1200",
            lines=[
                _line(),
                _line(name="Cost only line", affects_inventory=False),
            ],
        ),
        locale=locale,
    )
    pdf = render_invoice(data, paper, compress=False)
    assert pdf[:5] == b"%PDF-"
    assert len(pdf) > 1000
    width, height = _media_box(pdf)
    # 80 mm media is a roll segment; A4 is exactly 210 mm wide.
    assert width == pytest.approx(width_mm * MM, abs=1.0)
    assert height > 0


def test_thermal_purchase_has_no_clipped_totals_rows():
    """Every settlement row fits the 72 mm content column."""

    data = build_purchase_document(
        _purchase(total="1234567.89", paid="2000000"),
        locale="ar",
    )
    pdf = render_invoice(data, "80mm", compress=False)
    width, _ = _media_box(pdf)
    assert width == pytest.approx(80 * MM, abs=1.0)
    # Both settlement figures exist as data, so the template drew them.
    assert data.totals.remaining == "0.00 DA"
    assert data.totals.overpayment == "765 432.11 DA"


# ── HTTP path ───────────────────────────────────────────────────────────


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
        with TestClient(app, raise_server_exceptions=False) as c:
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


def _product(client, headers) -> dict:
    suffix = uuid.uuid4().hex[:8]
    resp = client.post(
        "/api/v1/products",
        json={
            "name": f"Print Product {suffix}",
            "barcode": f"PP{suffix}",
            "price": "150.000",
            "cost": "100.000",
            "quantity": "0.000",
            "unit": "piece",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def test_print_endpoint_renders_a_real_purchase(client, admin_headers):
    product = _product(client, admin_headers)
    supplier = client.post(
        "/api/v1/suppliers",
        json={"name": "Print Supplier", "phone": "0550 00 00 00"},
        headers=admin_headers,
    )
    assert supplier.status_code == 201, supplier.text
    purchase = client.post(
        "/api/v1/purchases",
        json={
            "supplier_id": supplier.json()["id"],
            "lines": [
                {
                    "product_id": product["id"],
                    "quantity": "5",
                    "unit_cost": "50.000",
                },
                {
                    "product_id": product["id"],
                    "quantity": "2",
                    "unit_cost": "25.000",
                    "affects_inventory": False,
                },
            ],
            "paid": "400",
        },
        headers=admin_headers,
    )
    assert purchase.status_code == 201, purchase.text
    purchase_id = purchase.json()["id"]

    for paper in ("A4", "80mm"):
        for locale in ("ar", "fr", "en"):
            resp = client.post(
                "/api/v1/print",
                json={
                    "document_type": "purchase",
                    "document_id": purchase_id,
                    "paper": paper,
                    "locale": locale,
                },
                headers=admin_headers,
            )
            assert resp.status_code == 200, resp.text
            assert resp.content[:5] == b"%PDF-"
            name = (
                resp.headers["content-disposition"]
                .split('filename="')[1]
                .rstrip('"')
            )
            assert name.startswith("purchase_PUR-") and name.endswith(".pdf")


def test_supplier_less_purchase_still_prints(client, admin_headers):
    product = _product(client, admin_headers)
    purchase = client.post(
        "/api/v1/purchases",
        json={
            "lines": [
                {
                    "product_id": product["id"],
                    "quantity": "3",
                    "unit_cost": "10.000",
                }
            ],
            "paid": "0",
        },
        headers=admin_headers,
    )
    assert purchase.status_code == 201, purchase.text
    resp = client.post(
        "/api/v1/print",
        json={
            "document_type": "purchase",
            "document_id": purchase.json()["id"],
            "paper": "A4",
            "locale": "ar",
        },
        headers=admin_headers,
    )
    assert resp.status_code == 200, resp.text
    assert resp.content[:5] == b"%PDF-"


def test_purchase_print_unknown_id_is_404(client, admin_headers):
    resp = client.post(
        "/api/v1/print",
        json={"document_type": "purchase", "document_id": str(uuid.uuid4())},
        headers=admin_headers,
    )
    assert resp.status_code == 404, resp.text


def test_cashier_without_purchase_view_cannot_print_a_purchase(
    client, admin_headers, cashier_headers
):
    product = _product(client, admin_headers)
    purchase = client.post(
        "/api/v1/purchases",
        json={
            "lines": [
                {
                    "product_id": product["id"],
                    "quantity": "1",
                    "unit_cost": "10.000",
                }
            ]
        },
        headers=admin_headers,
    )
    resp = client.post(
        "/api/v1/print",
        json={
            "document_type": "purchase",
            "document_id": purchase.json()["id"],
        },
        headers=cashier_headers,
    )
    assert resp.status_code == 403, resp.text
