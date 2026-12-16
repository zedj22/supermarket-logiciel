"""Expected resale benefit: canonical domain calculation, API payload, PDFs.

Contract verified here:

* ONE canonical formula (``app.domain.purchase_benefit``): line benefit is
  expected resale revenue minus the effective net purchase cost; the
  document percentage is markup on cost computed from the AGGREGATE
  amounts (never an average of line percentages), and gross margin is
  exposed as a separate field;
* line snapshot selling price wins (including an explicit ZERO price,
  which yields a negative benefit); otherwise the effective catalog price
  is used; a missing/zero catalog price excludes the line (never 0, never
  invented);
* the document discount is allocated proportionally and counted once;
* purchase units convert document quantity to base units;
* returns: the adjusted statement reports the expected benefit of the
  REMAINING quantity only (returned products excluded), separate from the
  original figure;
* A4 and 80mm receipts carry the benefit block when enabled and omit BOTH
  values when the print option is disabled, in ar / fr / en;
* draft save/update has no stock or supplier-ledger effect and uses the
  optimistic version guard; finalization is atomic and single-shot.
"""

from __future__ import annotations

import uuid
from decimal import Decimal

import pymupdf
import pytest
from sqlalchemy import select

from app.domain.purchase_benefit import (
    BenefitLineInput,
    compute_expected_benefit,
)
from app.models.inventory import InventoryMovement
from app.models.catalog import Product
from app.models.supplier_ledger import SupplierLedgerEntry
from app.printing.document_data import (
    build_purchase_document,
    build_purchase_statement_document,
)
from app.printing.labels import label
from app.printing.render import render_invoice
from app.printing.text import format_money, format_percent
from app.schemas.purchase import PurchaseResponse

from tests.unit.test_purchase_returns import (  # noqa: F401
    TestingSession,
    client,
    db,
    engine,
    headers,
)

MM = 72.0 / 25.4


# ── Pure domain tests ───────────────────────────────────────────────────


def _li(
    *,
    qty="10",
    cost="100",
    price=None,
    catalog="150",
    mult=None,
    returned="0",
    evaluable=True,
) -> BenefitLineInput:
    return BenefitLineInput(
        line_id=uuid.uuid4(),
        quantity=Decimal(qty),
        unit_cost=Decimal(cost),
        returned_quantity=Decimal(returned),
        multiplier=Decimal(mult) if mult is not None else None,
        selling_price=Decimal(price) if price is not None else None,
        catalog_price=Decimal(catalog) if catalog is not None else None,
        evaluable=evaluable,
    )


def test_one_product_positive_benefit_and_markup_vs_margin():
    res = compute_expected_benefit([_li(qty="1", cost="100", catalog="150")])
    assert res.total == Decimal("50.000")
    assert res.cost_basis == Decimal("100.000")
    assert res.revenue == Decimal("150.000")
    # Markup on cost = 50 / 100 * 100
    assert res.percent == Decimal("50.00")
    # Gross margin on revenue = 50 / 150 * 100 (separate concept, never
    # labelled as the primary benefit %)
    assert res.gross_margin_percent == Decimal("33.33")
    assert res.eligible_lines == 1
    assert res.excluded_lines == 0


def test_multiple_products_and_aggregate_not_average_of_line_percentages():
    lines = [
        _li(qty="2", cost="100", catalog="150"),  # benefit 100, cost 200
        _li(qty="10", cost="50", catalog="60"),  # benefit 100, cost 500
    ]
    res = compute_expected_benefit(lines)
    assert res.total == Decimal("200.000")
    assert res.cost_basis == Decimal("700.000")
    # Aggregate = 200 / 700 * 100 = 28.57; average of line %s would be 35.
    assert res.percent == Decimal("28.57")
    assert res.gross_margin_percent == Decimal("22.22")
    assert res.eligible_lines == 2


def test_discount_allocated_proportionally_and_counted_once():
    lines = [
        _li(qty="10", cost="100", catalog="150"),  # subtotal 1000
        _li(qty="5", cost="200", catalog="250"),  # subtotal 1000
    ]
    res = compute_expected_benefit(lines, discount=Decimal("200"))
    # Net factor 1800/2000 = 0.9 -> net cost 900 + 900.
    assert res.cost_basis == Decimal("1800.000")
    # Revenue = 10*150 + 5*250 = 2750 -> benefit 950.
    assert res.total == Decimal("950.000")
    assert res.percent == Decimal("52.78")
    assert res.revenue == Decimal("2750.000")


def test_zero_snapshot_selling_price_is_real_zero_and_negative_benefit():
    res = compute_expected_benefit([_li(qty="1", cost="100", price="0", catalog="150")])
    assert res.total == Decimal("-100.000")
    # Net cost is the only basis and is positive -> markup -100%.
    assert res.percent == Decimal("-100.00")
    # Revenue is 0 -> gross margin undefined, never invented.
    assert res.gross_margin_percent is None
    assert res.eligible_lines == 1


def test_missing_selling_price_is_excluded_not_treated_as_zero():
    res = compute_expected_benefit(
        [
            _li(qty="1", cost="100", catalog=None),
            _li(qty="1", cost="100", catalog="0"),  # zero catalog = not configured
        ]
    )
    assert res.total is None
    assert res.percent is None
    assert res.eligible_lines == 0
    assert res.excluded_lines == 2
    assert all(v is None for v in res.line_benefits.values())


def test_ineligible_line_excluded_from_numerator_and_denominators():
    res = compute_expected_benefit(
        [
            _li(qty="1", cost="100", catalog="150"),
            _li(qty="1", cost="100", catalog=None),
        ]
    )
    assert res.total == Decimal("50.000")
    assert res.cost_basis == Decimal("100.000")  # excluded cost not added
    assert res.percent == Decimal("50.00")
    assert res.eligible_lines == 1
    assert res.excluded_lines == 1


def test_negative_catalog_benefit_never_clamped():
    res = compute_expected_benefit([_li(qty="4", cost="100", catalog="70")])
    assert res.total == Decimal("-120.000")
    assert res.percent == Decimal("-30.00")
    assert res.gross_margin_percent == Decimal("-42.86")


def test_unit_conversion_uses_base_quantity_and_snapshot_base_price():
    # 2 Boxes x12 = 24 base units; package cost 1200 -> base cost 100.
    res = compute_expected_benefit(
        [_li(qty="2", cost="1200", catalog="150", mult="12")]
    )
    assert res.total == Decimal("1200.000")
    assert res.cost_basis == Decimal("2400.000")
    assert res.percent == Decimal("50.00")
    assert res.gross_margin_percent == Decimal("33.33")


def test_unit_conversion_with_discount():
    res = compute_expected_benefit(
        [_li(qty="2", cost="1200", catalog="150", mult="12")],
        discount=Decimal("240"),
    )
    assert res.cost_basis == Decimal("2160.000")
    assert res.total == Decimal("1440.000")
    assert res.percent == Decimal("66.67")
    assert res.gross_margin_percent == Decimal("40.00")


def test_returns_remaining_uses_remaining_quantity_only():
    line = _li(qty="10", cost="100", catalog="150", returned="3")
    original = compute_expected_benefit([line], remaining=False)
    remaining = compute_expected_benefit([line], remaining=True)
    assert original.total == Decimal("500.000")
    assert remaining.total == Decimal("350.000")
    assert remaining.cost_basis == Decimal("700.000")
    assert remaining.percent == Decimal("50.00")


def test_fully_returned_line_has_no_remaining_benefit():
    line = _li(qty="10", cost="100", catalog="150", returned="10")
    remaining = compute_expected_benefit([line], remaining=True)
    assert remaining.total is None
    assert remaining.eligible_lines == 0
    assert remaining.excluded_lines == 1


def test_rounding_to_currency_precision():
    res = compute_expected_benefit([_li(qty="3", cost="33.333", catalog="50")])
    assert res.total == Decimal("50.001")
    assert res.cost_basis == Decimal("99.999")
    assert res.percent == Decimal("50.00")


# ── Helpers for API integration ─────────────────────────────────────────


def _supplier(client, headers, name="Benefit Supplier"):
    resp = client.post("/api/v1/suppliers", json={"name": name}, headers=headers)
    assert resp.status_code == 201, resp.text
    return resp.json()


def _product(client, headers, name="Benefit Product", price="150.000", cost="100.000"):
    resp = client.post(
        "/api/v1/products",
        json={
            "name": name,
            "barcode": f"BEN{uuid.uuid4().hex[:8]}",
            "price": price,
            "cost": cost,
            "quantity": "0.000",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _purchase(client, headers, supplier_id, lines, *, receive=True, discount="0", paid="0"):
    resp = client.post(
        "/api/v1/purchases",
        json={
            "supplier_id": supplier_id,
            "lines": lines,
            "discount": discount,
            "paid": paid,
            "receive": receive,
            "client_request_id": f"pur-{uuid.uuid4().hex}",
        },
        headers=headers,
    )
    assert resp.status_code == 201, resp.text
    return resp.json()


def _detail(client, headers, purchase_id):
    resp = client.get(f"/api/v1/purchases/{purchase_id}", headers=headers)
    assert resp.status_code == 200, resp.text
    return resp.json()


def _stock(db, product_id: str) -> Product:
    db.expire_all()
    return db.get(Product, uuid.UUID(product_id))


def _movements(db, product_id: str) -> list[InventoryMovement]:
    db.expire_all()
    return list(
        db.execute(
            select(InventoryMovement).where(
                InventoryMovement.product_id == uuid.UUID(product_id)
            )
        ).scalars()
    )


def _ledger_entries(db, supplier_id: str) -> list[SupplierLedgerEntry]:
    db.expire_all()
    return list(
        db.execute(
            select(SupplierLedgerEntry).where(
                SupplierLedgerEntry.supplier_id == uuid.UUID(supplier_id)
            )
        ).scalars()
    )


def _pdf_text(pdf: bytes) -> str:
    """Extracted PDF text with runs of whitespace normalized to one space
    (narrow columns wrap labels, which is normal and not a missing value)."""
    doc = pymupdf.open(stream=pdf, filetype="pdf")
    try:
        raw = "\n".join(page.get_text() for page in doc)
    finally:
        doc.close()
    return " ".join(raw.split())


# ── API payload tests ───────────────────────────────────────────────────


def test_purchase_detail_exposes_expected_benefit_fields(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        receive=True,
        discount="100",
    )
    detail = _detail(client, headers, purchase["id"])
    assert detail["expected_benefit_total"] == "600.000"
    assert detail["expected_benefit_cost"] == "900.000"
    assert detail["expected_benefit_percent"] == "66.67"
    assert detail["expected_benefit_gross_margin_percent"] == "40.00"
    assert detail["expected_benefit_eligible_lines"] == 1
    assert detail["expected_benefit_excluded_lines"] == 0
    line = detail["lines"][0]
    assert line["expected_selling_price"] == "150.000"
    assert line["expected_benefit"] == "600.000"
    # No returns: remaining equals the original quantity evaluation.
    assert detail["remaining_expected_benefit_total"] == "600.000"
    assert detail["remaining_expected_benefit_percent"] == "66.67"


def test_missing_catalog_price_excluded_from_api_percentage(client, headers):
    supplier = _supplier(client, headers)
    priced = _product(client, headers, name="Priced", price="150.000")
    unpriced = _product(client, headers, name="No price", price="0.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [
            {"product_id": priced["id"], "quantity": "1", "unit_cost": "100"},
            {"product_id": unpriced["id"], "quantity": "1", "unit_cost": "100"},
        ],
        receive=True,
    )
    detail = _detail(client, headers, purchase["id"])
    assert detail["expected_benefit_total"] == "50.000"
    assert detail["expected_benefit_cost"] == "100.000"
    assert detail["expected_benefit_percent"] == "50.00"
    assert detail["expected_benefit_eligible_lines"] == 1
    assert detail["expected_benefit_excluded_lines"] == 1
    unpriced_line = next(
        ln for ln in detail["lines"] if ln["product_id"] == unpriced["id"]
    )
    assert unpriced_line["expected_benefit"] is None
    assert unpriced_line["expected_selling_price"] is None


def test_snapshot_selling_price_wins_and_explicit_zero_is_negative(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [
            {
                "product_id": product["id"],
                "quantity": "2",
                "unit_cost": "100",
                "selling_price": "0",
            }
        ],
        receive=False,
    )
    detail = _detail(client, headers, purchase["id"])
    assert detail["lines"][0]["expected_selling_price"] == "0.000"
    assert detail["expected_benefit_total"] == "-200.000"
    assert detail["expected_benefit_percent"] == "-100.00"
    assert detail["expected_benefit_gross_margin_percent"] is None


def test_purchase_unit_conversion_in_api_benefit(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000", cost="100.000")
    unit_resp = client.post(
        f"/api/v1/products/{product['id']}/purchase-units",
        json={"name": "Box", "unit_type": "piece", "multiplier": "12"},
        headers=headers,
    )
    assert unit_resp.status_code == 201, unit_resp.text
    unit = unit_resp.json()
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [
            {
                "product_id": product["id"],
                "purchase_unit_id": unit["id"],
                "quantity": "2",
                "unit_cost": "1200",
            }
        ],
        receive=True,
        discount="240",
    )
    detail = _detail(client, headers, purchase["id"])
    assert detail["expected_benefit_total"] == "1440.000"
    assert detail["expected_benefit_percent"] == "66.67"
    assert detail["expected_benefit_gross_margin_percent"] == "40.00"


def test_adjusted_statement_remaining_benefit_excludes_returned_quantity(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        receive=True,
        discount="100",
    )
    detail_before = _detail(client, headers, purchase["id"])
    line_id = detail_before["lines"][0]["id"]
    ret = client.post(
        f"/api/v1/purchases/{purchase['id']}/returns",
        json={
            "client_request_id": f"ret-{uuid.uuid4().hex}",
            "lines": [{"purchase_line_id": line_id, "quantity": "3"}],
        },
        headers=headers,
    )
    assert ret.status_code == 201, ret.text
    detail = _detail(client, headers, purchase["id"])
    # Original benefit is untouched (immutable historical invoice).
    assert detail["expected_benefit_total"] == "600.000"
    assert detail["expected_benefit_percent"] == "66.67"
    # Remaining stock only: 7 units × 150 - 7 × 100 × 0.9 = 420 on 630.
    assert detail["remaining_expected_benefit_total"] == "420.000"
    assert detail["remaining_expected_benefit_cost"] == "630.000"
    assert detail["remaining_expected_benefit_percent"] == "66.67"
    assert detail["lines"][0]["expected_benefit"] == "600.000"
    assert detail["lines"][0]["remaining_expected_benefit"] == "420.000"


# ── Print / PDF tests ───────────────────────────────────────────────────


@pytest.mark.parametrize("locale", ["ar", "fr", "en"])
@pytest.mark.parametrize("paper", ["A4", "80mm"])
def test_purchase_benefit_block_enabled_and_disabled(
    client, headers, locale, paper
):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        receive=True,
        discount="100",
    )
    detail = _detail(client, headers, purchase["id"])
    model = PurchaseResponse.model_validate(detail)

    enabled = build_purchase_document(
        model, locale=locale, include_expected_benefit=True
    )
    assert enabled.benefit is not None
    assert enabled.benefit.total == format_money(Decimal("600.000"))
    assert enabled.benefit.percent == format_percent(Decimal("66.67"))
    # Figures agree across the detail payload and both papers (same block).
    pdf_enabled = render_invoice(enabled, paper, compress=False)
    assert pdf_enabled[:5] == b"%PDF-"
    width = float(
        pdf_enabled.split(b"/MediaBox [")[1].split(b"]")[0].split()[2]
    )
    expected_width = (210 if paper == "A4" else 80) * MM
    assert width == pytest.approx(expected_width, abs=1.0)

    disabled = build_purchase_document(
        model, locale=locale, include_expected_benefit=False
    )
    assert disabled.benefit is None
    pdf_disabled = render_invoice(disabled, paper, compress=False)
    assert pdf_disabled[:5] == b"%PDF-"

    if locale in ("en", "fr"):
        total_label = label("expected_benefit_total", locale)
        percent_label = label("expected_benefit_percent", locale)
        text_enabled = _pdf_text(pdf_enabled)
        text_disabled = _pdf_text(pdf_disabled)
        assert total_label in text_enabled
        assert percent_label in text_enabled
        assert total_label not in text_disabled
        assert percent_label not in text_disabled


@pytest.mark.parametrize("paper", ["A4", "80mm"])
def test_statement_prints_remaining_benefit_only(client, headers, paper):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        receive=True,
        discount="100",
    )
    line_id = _detail(client, headers, purchase["id"])["lines"][0]["id"]
    assert (
        client.post(
            f"/api/v1/purchases/{purchase['id']}/returns",
            json={
                "client_request_id": f"ret-{uuid.uuid4().hex}",
                "lines": [{"purchase_line_id": line_id, "quantity": "3"}],
            },
            headers=headers,
        ).status_code
        == 201
    )
    model = PurchaseResponse.model_validate(_detail(client, headers, purchase["id"]))
    enabled = build_purchase_statement_document(
        model, locale="en", include_expected_benefit=True
    )
    assert enabled.benefit is not None
    assert enabled.benefit.remaining is True
    assert enabled.benefit.total == format_money(Decimal("420.000"))
    assert enabled.benefit.percent == format_percent(Decimal("66.67"))
    # The original invoice block (600) and the remaining block (420) are
    # deliberately distinct figures.
    original = build_purchase_document(
        model, locale="en", include_expected_benefit=True
    )
    assert original.benefit is not None
    assert original.benefit.total == format_money(Decimal("600.000"))
    assert enabled.benefit.total != original.benefit.total

    pdf_enabled = render_invoice(enabled, paper, compress=False)
    text_enabled = _pdf_text(pdf_enabled)
    assert label("remaining_expected_benefit_total", "en") in text_enabled
    assert label("remaining_expected_benefit_percent", "en") in text_enabled

    disabled = build_purchase_statement_document(
        model, locale="en", include_expected_benefit=False
    )
    assert disabled.benefit is None
    text_disabled = _pdf_text(render_invoice(disabled, paper, compress=False))
    assert label("remaining_expected_benefit_total", "en") not in text_disabled


@pytest.mark.parametrize("paper", ["A4", "80mm"])
def test_print_endpoint_show_expected_benefit_toggle(client, headers, paper):
    supplier = _supplier(client, headers)
    product = _product(client, headers, price="150.000")
    purchase = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "2", "unit_cost": "100"}],
        receive=True,
    )
    total_label = label("expected_benefit_total", "en")
    percent_label = label("expected_benefit_percent", "en")

    on = client.post(
        "/api/v1/print",
        json={
            "document_type": "purchase",
            "document_id": purchase["id"],
            "paper": paper,
            "locale": "en",
        },
        headers=headers,
    )
    assert on.status_code == 200, on.text
    text_on = _pdf_text(on.content)
    assert total_label in text_on
    assert percent_label in text_on

    off = client.post(
        "/api/v1/print",
        json={
            "document_type": "purchase",
            "document_id": purchase["id"],
            "paper": paper,
            "locale": "en",
            "show_expected_benefit": False,
        },
        headers=headers,
    )
    assert off.status_code == 200, off.text
    text_off = _pdf_text(off.content)
    assert total_label not in text_off
    assert percent_label not in text_off
    # Stored data is unchanged by the print choice.
    detail = _detail(client, headers, purchase["id"])
    assert detail["expected_benefit_total"] == "100.000"


# ── Draft identity / side-effect tests ──────────────────────────────────


def test_draft_save_and_update_same_id_no_side_effects(client, headers, db):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    other = _product(client, headers, name="Added later")

    draft = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "10", "unit_cost": "100"}],
        receive=False,
        discount="50",
        paid="300",
    )
    assert draft["status"] == "draft"
    draft_id = draft["id"]
    version = draft["version"]
    # Draft creation posted nothing.
    assert float(_stock(db, product["id"]).quantity) == pytest.approx(0.0)
    assert _movements(db, product["id"]) == []
    assert _ledger_entries(db, supplier["id"]) == []

    update = client.put(
        f"/api/v1/purchases/{draft_id}",
        json={
            "supplier_id": supplier["id"],
            "lines": [
                {
                    "product_id": product["id"],
                    "quantity": "4",
                    "unit_cost": "120",
                    "selling_price": "180",
                },
                {
                    "product_id": other["id"],
                    "quantity": "3",
                    "unit_cost": "50",
                    "selling_price": "70",
                },
            ],
            "discount": "100",
            "paid": "250",
            "registers_payable": False,
            "note": "edited draft",
            "expected_version": version,
        },
        headers=headers,
    )
    assert update.status_code == 200, update.text
    body = update.json()
    assert body["id"] == draft_id  # SAME draft record
    assert body["status"] == "draft"
    assert body["version"] == version + 1
    assert len(body["lines"]) == 2
    assert body["note"] == "edited draft"
    assert body["registers_payable"] is False
    assert body["paid"] == "250.000"
    assert body["discount"] == "100.000"
    # Saving a draft (again) has NO stock/ledger side effect.
    assert float(_stock(db, product["id"]).quantity) == pytest.approx(0.0)
    assert float(_stock(db, other["id"]).quantity) == pytest.approx(0.0)
    assert _movements(db, product["id"]) == []
    assert _movements(db, other["id"]) == []
    assert _ledger_entries(db, supplier["id"]) == []

    # Reopen: every persisted field round-trips.
    reopened = _detail(client, headers, draft_id)
    assert reopened["invoice_number"] == draft["invoice_number"]
    assert reopened["supplier_id"] == supplier["id"]
    assert [ln["product_id"] for ln in reopened["lines"]] == [
        product["id"],
        other["id"],
    ]
    assert reopened["lines"][0]["selling_price"] == "180.000"
    assert reopened["lines"][0]["unit_cost"] == "120.000"
    assert reopened["lines"][1]["quantity"] == "3.000"
    assert reopened["version"] == version + 1

    # Finalize exactly once through the existing receive endpoint.
    first = client.post(f"/api/v1/purchases/{draft_id}/receive", headers=headers)
    assert first.status_code == 200, first.text
    assert first.json()["status"] == "received"
    second = client.post(f"/api/v1/purchases/{draft_id}/receive", headers=headers)
    assert second.status_code == 409
    assert second.json()["error"]["code"] == "PURCHASE_ALREADY_RECEIVED"
    # Stock moved exactly once (4 + 3 base units), one purchase movement each.
    assert float(_stock(db, product["id"]).quantity) == pytest.approx(4.0)
    assert float(_stock(db, other["id"]).quantity) == pytest.approx(3.0)
    product_moves = [m for m in _movements(db, product["id"]) if m.movement_type == "purchase"]
    assert len(product_moves) == 1
    assert float(product_moves[0].quantity_change) == pytest.approx(4.0)
    # No duplicate drafts were created by the edits.
    listed = client.get(
        "/api/v1/purchases",
        params={"page_size": 100},
        headers=headers,
    ).json()["items"]
    assert sum(1 for item in listed if item["id"] == draft_id) == 1
    assert sum(
        1
        for item in listed
        if item["supplier_id"] == supplier["id"] and item["status"] == "draft"
    ) == 0


def test_draft_update_rejects_stale_version_and_edits_after_receive(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    draft = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "5", "unit_cost": "100"}],
        receive=False,
    )
    draft_id = draft["id"]
    base_payload = {
        "supplier_id": supplier["id"],
        "lines": [
            {"product_id": product["id"], "quantity": "6", "unit_cost": "100"}
        ],
    }
    first = client.put(
        f"/api/v1/purchases/{draft_id}",
        json={**base_payload, "expected_version": draft["version"]},
        headers=headers,
    )
    assert first.status_code == 200, first.text
    # A second editor still holding the original version is rejected (409),
    # not allowed to silently overwrite the newer edit.
    stale = client.put(
        f"/api/v1/purchases/{draft_id}",
        json={**base_payload, "expected_version": draft["version"]},
        headers=headers,
    )
    assert stale.status_code == 409
    assert stale.json()["error"]["code"] == "PURCHASE_VERSION_CONFLICT"
    assert _detail(client, headers, draft_id)["lines"][0]["quantity"] == "6.000"

    # Finalize, then an editor still open on the draft is rejected.
    assert (
        client.post(f"/api/v1/purchases/{draft_id}/receive", headers=headers).status_code
        == 200
    )
    after = client.put(
        f"/api/v1/purchases/{draft_id}",
        json={**base_payload, "expected_version": first.json()["version"]},
        headers=headers,
    )
    assert after.status_code == 409
    assert after.json()["error"]["code"] == "INVALID_PURCHASE_STATE"


def test_draft_update_missing_supplier_or_product_is_rejected(client, headers):
    supplier = _supplier(client, headers)
    product = _product(client, headers)
    draft = _purchase(
        client,
        headers,
        supplier["id"],
        [{"product_id": product["id"], "quantity": "1", "unit_cost": "100"}],
        receive=False,
    )
    missing_product = client.put(
        f"/api/v1/purchases/{draft['id']}",
        json={
            "lines": [
                {
                    "product_id": str(uuid.uuid4()),
                    "quantity": "1",
                    "unit_cost": "100",
                }
            ],
            "expected_version": draft["version"],
        },
        headers=headers,
    )
    assert missing_product.status_code == 404
    missing_supplier = client.put(
        f"/api/v1/purchases/{draft['id']}",
        json={
            "supplier_id": str(uuid.uuid4()),
            "expected_version": draft["version"],
        },
        headers=headers,
    )
    assert missing_supplier.status_code == 404
    # The draft was not partially mutated by the rejected attempts.
    detail = _detail(client, headers, draft["id"])
    assert detail["supplier_id"] == supplier["id"]
    assert len(detail["lines"]) == 1
    assert detail["version"] == draft["version"]
