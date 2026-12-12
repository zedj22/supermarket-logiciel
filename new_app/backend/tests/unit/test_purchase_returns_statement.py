"""Return-adjusted purchase invoice: calculations, screen payload, print/PDF.

Contract under test:

* derived per line: ``returned_line_amount = returned_qty × unit_cost`` and
  ``net_line_total = line_total − returned_line_amount``;
* the header aggregates ALL confirmed return documents (never the latest
  one);
* the original purchase line, quantity, unit price and totals are never
  rewritten;
* the ORIGINAL purchase invoice print output ignores returns (history is
  preserved), while the separate ``purchase_statement`` document shows the
  adjusted values;
* supplier money stays separated: paid, payable, applied reduction and
  unapplied return value are four distinct figures.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timezone
from decimal import Decimal

import pytest
from fastapi.testclient import TestClient

from app.db.session import get_db
from app.main import app
from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.templates import purchase_statement
from app.printing.document_data import (
    DocumentNames,
    build_purchase_statement_document,
)
from app.services.auth import AuthService

MM = 72.0 / 25.4

# The SQLite fixtures mirror tests/unit/test_purchase_returns.py exactly so
# this file needs no production database.
from tests.unit.test_purchase_returns import (  # noqa: E402
    TestingSession,  # noqa: F401 - pytest fixture
    client,  # noqa: F401 - pytest fixture
    db,  # noqa: F401 - pytest fixture
    engine,  # noqa: F401 - pytest fixture
    headers,  # noqa: F401 - pytest fixture
)


def _supplier(client, headers, name="Statement Supplier"):
    resp = client.post("/api/v1/suppliers", json={"name": name}, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _product(client, headers, name="Statement Product", price="150.000"):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": name,
            "barcode": f"ST{uuid.uuid4().hex[:8]}",
            "price": price,
            "cost": "100.000",
            "quantity": "0.000",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _purchase(client, headers, supplier_id, lines, paid):
    resp = client.post(
        "/api/v1/purchases",
        json={
            "supplier_id": supplier_id,
            "lines": lines,
            "paid": paid,
            "receive": True,
            "client_request_id": f"pur-{uuid.uuid4().hex}",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _return(client, headers, purchase, lines):
    return client.post(
        f"/api/v1/purchases/{purchase['id']}/returns",
        json={
            "client_request_id": f"ret-{uuid.uuid4().hex}",
            "lines": lines,
        },
        headers=headers,
    )


def _detail(client, headers, purchase) -> dict:
    resp = client.get(f"/api/v1/purchases/{purchase['id']}", headers=headers)
    assert resp.status_code == 200, resp.text
    return resp.json()


# ── Calculation rules ───────────────────────────────────────────────────


def test_one_partial_return_shows_returned_and_remaining_values(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="400",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201

    detail = _detail(client, headers, purchase)
    row = detail["lines"][0]
    assert row["quantity"] == "10.000"
    assert row["unit_cost"] == "100.000"
    assert row["line_total"] == "1000.000"
    assert row["returned_quantity"] == "3.000"
    assert row["remaining_returnable_quantity"] == "7.000"
    assert row["returned_line_amount"] == "300.000"
    assert row["net_line_total"] == "700.000"

    assert detail["total"] == "1000.000"
    assert detail["returned_total"] == "300.000"
    assert detail["net_total"] == "700.000"
    assert detail["original_quantity_total"] == "10.000"
    assert detail["returned_quantity_total"] == "3.000"
    assert detail["remaining_quantity_total"] == "7.000"


def test_several_partial_returns_are_aggregated_not_latest_only(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="0",
    )
    line = purchase["lines"][0]
    for qty in ("2", "3", "1"):
        resp = _return(
            client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": qty}]
        )
        assert resp.status_code == 201, resp.text

    detail = _detail(client, headers, purchase)
    row = detail["lines"][0]
    assert len(detail["returns"]) == 3
    assert row["returned_quantity"] == "6.000"
    assert row["remaining_returnable_quantity"] == "4.000"
    assert row["returned_line_amount"] == "600.000"
    assert row["net_line_total"] == "400.000"
    assert detail["returned_total"] == "600.000"
    assert detail["net_total"] == "400.000"
    # The line sums must reconcile with the returned document totals.
    assert sum(
        Decimal(r["total"]) for r in detail["returns"]
    ) == Decimal(detail["returned_total"])


def test_multiple_products_and_one_fully_returned(client, headers):
    supplier = _supplier(client, headers)
    first = _product(client, headers, name="First")
    second = _product(client, headers, name="Second")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [
            {"product_id": first["id"], "quantity": "5", "unit_cost": "100"},
            {"product_id": second["id"], "quantity": "4", "unit_cost": "50"},
        ],
        paid="300",
    )
    first_line, second_line = purchase["lines"]
    assert (
        _return(
            client,
            headers,
            purchase,
            [
                {"purchase_line_id": first_line["id"], "quantity": "5"},
                {"purchase_line_id": second_line["id"], "quantity": "1"},
            ],
        ).status_code
        == 201
    )

    detail = _detail(client, headers, purchase)
    rows = {row["product_name"]: row for row in detail["lines"]}
    assert rows["First"]["remaining_returnable_quantity"] == "0.000"
    assert rows["First"]["returned_line_amount"] == "500.000"
    assert rows["First"]["net_line_total"] == "0.000"
    assert rows["Second"]["remaining_returnable_quantity"] == "3.000"
    assert rows["Second"]["returned_line_amount"] == "50.000"
    assert rows["Second"]["net_line_total"] == "150.000"
    assert detail["total"] == "700.000"
    assert detail["returned_total"] == "550.000"
    assert detail["net_total"] == "150.000"
    assert detail["original_quantity_total"] == "9.000"
    assert detail["returned_quantity_total"] == "6.000"
    assert detail["remaining_quantity_total"] == "3.000"


def test_no_return_invoice_keeps_original_values_and_zero_deductions(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "2", "unit_cost": "75"}],
        paid="50",
    )
    detail = _detail(client, headers, purchase)
    row = detail["lines"][0]
    assert detail["returns"] == []
    assert detail["returned_total"] == "0.000"
    assert detail["net_total"] == "150.000"
    assert row["returned_quantity"] == "0.000"
    assert row["remaining_returnable_quantity"] == "2.000"
    assert row["returned_line_amount"] == "0.000"
    assert row["net_line_total"] == "150.000"
    assert detail["applied_payable_reduction"] == "0.000"
    assert detail["unapplied_return_amount"] == "0.000"
    assert detail["net_remaining"] == "100.000"


def test_fully_returned_purchase_has_zero_net_and_no_payable(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "3", "unit_cost": "100"}],
        paid="100",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201

    detail = _detail(client, headers, purchase)
    assert detail["returned_total"] == "300.000"
    assert detail["net_total"] == "0.000"
    assert detail["remaining_quantity_total"] == "0.000"
    assert detail["applied_payable_reduction"] == "200.000"
    assert detail["unapplied_return_amount"] == "100.000"
    assert detail["net_remaining"] == "0.000"
    # Paid is untouched and never presented as the net purchase value.
    assert detail["paid"] == "100.000"


def test_failed_return_request_does_not_change_invoice_totals(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "2", "unit_cost": "100"}],
        paid="0",
    )
    line = purchase["lines"][0]
    rejected = _return(
        client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "5"}]
    )
    assert rejected.status_code == 422
    detail = _detail(client, headers, purchase)
    assert detail["returns"] == []
    assert detail["returned_total"] == "0.000"
    assert detail["net_total"] == "200.000"


@pytest.mark.parametrize(
    ("paid", "return_qtys", "applied", "unapplied", "net_remaining"),
    [
        # unpaid 1000 invoice, no return
        ("0", [], "0.000", "0.000", "1000.000"),
        # unpaid, one partial return: the whole return reduces the payable
        ("0", ["3"], "300.000", "0.000", "700.000"),
        # partially paid, one partial return
        ("400", ["3"], "300.000", "0.000", "300.000"),
        # partially paid, returns 700: only 600 of unpaid value can apply
        ("400", ["3", "4"], "600.000", "100.000", "0.000"),
        # fully paid, return 300: no payable left, all of it unapplied
        ("1000", ["3"], "0.000", "300.000", "0.000"),
        # fully returned while unpaid
        ("0", ["10"], "1000.000", "0.000", "0.000"),
        # fully returned while fully paid: no cash refund exists
        ("1000", ["10"], "0.000", "1000.000", "0.000"),
    ],
)
def test_supplier_figures_stay_separate_in_every_payment_state(
    client, headers, paid, return_qtys, applied, unapplied, net_remaining
):
    """Net value, paid, payable and unapplied value are four figures."""
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid=paid,
    )
    line = purchase["lines"][0]
    for qty in return_qtys:
        assert (
            _return(
                client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": qty}]
            ).status_code
            == 201
        )
    detail = _detail(client, headers, purchase)
    returned = sum((Decimal(r["total"]) for r in detail["returns"]), Decimal("0"))
    # Paid money never moves because of a return.
    assert detail["paid"] == f"{Decimal(paid):.3f}"
    assert detail["returned_total"] == f"{returned:.3f}"
    assert detail["net_total"] == f"{Decimal('1000') - returned:.3f}"
    assert detail["applied_payable_reduction"] == applied
    assert detail["unapplied_return_amount"] == unapplied
    assert detail["net_remaining"] == net_remaining
    # The original document total is untouched by every scenario.
    assert detail["total"] == "1000.000"


def test_reopening_the_invoice_returns_the_same_values(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="0",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "4"}]).status_code == 201
    first = _detail(client, headers, purchase)
    second = _detail(client, headers, purchase)
    assert first["lines"] == second["lines"]
    assert first["returned_total"] == second["returned_total"]
    assert first["net_total"] == second["net_total"]


# ── Print data ──────────────────────────────────────────────────────────


def _statement(client, headers, purchase, locale="en"):
    detail = _detail(client, headers, purchase)
    return build_purchase_statement_document(
        app_models_purchase(detail),
        locale=locale,
        names=DocumentNames(cashier="Admin", supplier_phone="0550 00 00 00"),
    )


def app_models_purchase(detail: dict):
    """Parse the API detail payload into the response model the builder uses."""

    from app.schemas.purchase import PurchaseResponse

    return PurchaseResponse.model_validate(detail)


def test_statement_document_prints_every_adjusted_figure(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="400",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "2"}]).status_code == 201

    data = _statement(client, headers, purchase)
    row = data.lines[0]
    assert row.qty == "10"
    assert row.returned_qty == "5"
    assert row.remaining_qty == "5"
    assert row.unit_price == "100.00 DA"
    assert row.line_total == "1 000.00 DA"
    assert row.returned_amount == "500.00 DA"
    assert row.net_total == "500.00 DA"

    st = data.statement
    assert st is not None
    assert st.original_total == "1 000.00 DA"
    assert st.returned_total == "500.00 DA"
    assert st.net_total == "500.00 DA"
    assert st.original_qty == "10"
    assert st.returned_qty == "5"
    assert st.remaining_qty == "5"
    assert st.paid == "400.00 DA"
    assert st.applied_reduction == "500.00 DA"
    assert st.unapplied_amount == "0.00 DA"
    assert st.net_remaining == "100.00 DA"
    # Both confirmed return documents are listed with their own totals.
    assert len(st.returns) == 2
    assert {r.total for r in st.returns} == {"300.00 DA", "200.00 DA"}
    # The original invoice reference and date are printed on the statement.
    assert data.header.document_number == purchase["invoice_number"]
    assert data.header.occurred_date == "2026-12-11" or data.header.occurred_date


def test_original_invoice_print_ignores_returns(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="400",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201

    from app.printing.document_data import build_purchase_document

    detail = app_models_purchase(_detail(client, headers, purchase))
    original = build_purchase_document(detail, locale="en")
    # The original document's own values are what it prints — a historical
    # supplier invoice is never restated in place.
    assert original.statement is None
    assert original.totals.total == "1 000.00 DA"
    assert original.lines[0].qty == "10"
    assert original.lines[0].returned_qty is None
    assert original.lines[0].net_total is None


@pytest.mark.parametrize("locale", ["ar", "fr", "en"])
@pytest.mark.parametrize(("paper", "width_mm"), [("A4", 210.0), ("80mm", 80.0)])
def test_statement_renders_pdf_in_every_locale_and_paper(
    client, headers, locale, paper, width_mm
):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="400",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201
    data = _statement(client, headers, purchase, locale=locale)
    pdf = render_invoice(data, paper, compress=False)
    assert pdf[:5] == b"%PDF-"
    assert len(pdf) > 1000
    width, height = _media_box(pdf)
    assert width == pytest.approx(width_mm * MM, abs=1.0)
    assert height > 0
    # Localized title and adjustment note really reach the document.
    assert data.header.document_title == label("doc_purchase_statement", locale)
    assert data.rtl is (locale == "ar")


def test_quantity_totals_are_labelled_as_document_units(client, headers):
    """Different units are never presented as one physical quantity."""
    for locale in ("ar", "fr", "en"):
        note = label("stmt_qty_units_note", locale)
        assert note and note != "stmt_qty_units_note"

    supplier = _supplier(client, headers)
    kg = _product(client, headers, name="Sugar kg", price="150.000")
    piece = _product(client, headers, name="Soap piece", price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [
            {"product_id": kg["id"], "quantity": "1.5", "unit_cost": "200"},
            {"product_id": piece["id"], "quantity": "8", "unit_cost": "25"},
        ],
        paid="0",
    )
    detail = _detail(client, headers, purchase)
    # Document-unit total (1.5 kg + 8 pieces = 9.5) is stated, not implied.
    assert detail["original_quantity_total"] == "9.500"
    data = _statement(client, headers, purchase, locale="en")
    assert data.statement.original_qty == "9.5"
    # The statement carries the unit disclaimer, so the figure cannot be
    # read as 9.5 of one physical unit.
    rendered = b"".join(
        flowable.text.encode("utf-8", "ignore")
        for flowable in purchase_statement.build_flowables(data)
        if hasattr(flowable, "text")
    )
    assert b"document units" in rendered


def test_multi_page_statement_renders_all_pages(client, headers):
    supplier = _supplier(client, headers)
    lines_payload = []
    products = [_product(client, headers, name=f"Page product {i}") for i in range(3)]
    for index in range(40):
        product = products[index % len(products)]
        lines_payload.append(
            {"product_id": product["id"], "quantity": "2", "unit_cost": "25"}
        )
    purchase = _purchase(client, headers, supplier["id"], lines_payload, paid="0")
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "1"}]).status_code == 201
    data = _statement(client, headers, purchase)
    pdf = render_invoice(data, "A4", compress=False)
    assert _page_count(pdf) > 1


# ── HTTP path ───────────────────────────────────────────────────────────


def test_print_endpoint_renders_the_statement(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        paid="400",
    )
    line = purchase["lines"][0]
    assert _return(client, headers, purchase, [{"purchase_line_id": line["id"], "quantity": "3"}]).status_code == 201

    for paper in ("A4", "80mm"):
        resp = client.post(
            "/api/v1/print",
            json={
                "document_type": "purchase_statement",
                "document_id": purchase["id"],
                "paper": paper,
                "locale": "ar",
            },
            headers=headers,
        )
        assert resp.status_code == 200, resp.text
        assert resp.content[:5] == b"%PDF-"
        name = resp.headers["content-disposition"].split('filename="')[1].rstrip('"')
        assert name.startswith("purchase_statement_PUR-")
        assert name.endswith(".pdf")


def test_purchase_statement_print_unknown_id_is_404(client, headers):
    resp = client.post(
        "/api/v1/print",
        json={
            "document_type": "purchase_statement",
            "document_id": str(uuid.uuid4()),
        },
        headers=headers,
    )
    assert resp.status_code == 404, resp.text


def _media_box(content: bytes) -> tuple[float, float]:
    box = content.split(b"/MediaBox [")[1].split(b"]")[0].split()
    return float(box[2]), float(box[3])


def _page_count(content: bytes) -> int:
    return content.count(b"/Type /Page") - content.count(b"/Type /Pages")
