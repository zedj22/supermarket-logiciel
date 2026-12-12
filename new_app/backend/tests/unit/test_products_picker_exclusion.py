"""Purchase picker exclusion: `exclude_ids` on every product read endpoint.

The purchase product picker must never see a product that is already staged
on the invoice. Excluding rows in Flutter AFTER the server cut a page produced
empty pages and skipped rows (an excluded product between two pages pushed a
real row out of the window), so the exclusion is a query predicate:

* ``POST /products/available``  — the picker's page: the body carries the
  staged ids with no length limit, and the page window AND ``total`` describe
  the eligible set;
* ``POST /products/select-all`` — "select all matching" can never re-add a
  staged product, including ids beyond the old 300-id URL bound;
* ``GET /products`` / ``/products/search`` — the same rule for a URL-carried
  list, which stays bounded by the transport (a URL has a length limit).

The suite covers 250, 500 and 1 000 products, drafts with more than 300 and
more than 500 staged products, paging across excluded rows, search + category
filters, and the guard rails (permission, page-size bound, URL bound).
"""

from __future__ import annotations

import uuid

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.api.v1.products import MAX_URL_EXCLUDE_IDS
from app.core.constants import MAX_PAGE_SIZE
from app.core.seed import seed_roles_and_permissions
from app.db.base import Base
from app.db.session import get_db
from app.main import app
from app.models.catalog import Category, Product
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
    seed_roles_and_permissions(session)
    service = AuthService(session)
    service.setup_first_admin(name="Admin", pin="1234", pin_confirm="1234")
    service.create_user(name="Guest No Roles", pin="9999", role_names=[])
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


def _login(client: TestClient, full_name: str = "Admin", pin: str = "1234") -> dict:
    items = client.get("/api/v1/auth/login-users").json()["items"]
    user_id = next(i["id"] for i in items if i["full_name"] == full_name)
    resp = client.post(
        "/api/v1/auth/login", json={"user_id": user_id, "pin": pin}
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


@pytest.fixture()
def admin_headers(client):
    return _login(client)


def _build_catalogue(db, count: int) -> dict:
    """``count`` active products in two categories, name-ordered."""
    bakery = Category(name=f"Picker Bakery {uuid.uuid4().hex[:6]}")
    dairy = Category(name=f"Picker Dairy {uuid.uuid4().hex[:6]}")
    db.add_all([bakery, dairy])
    db.flush()

    rows = [
        Product(
            name=f"Picker {index:04d}",
            barcode=f"PKX{uuid.uuid4().hex[:10]}",
            price=100,
            cost=60,
            avg_cost=60,
            quantity=10,
            category_id=(bakery.id if index % 2 == 0 else dairy.id),
        )
        for index in range(count)
    ]
    db.add_all(rows)
    db.commit()
    return {
        "ids": [str(row.id) for row in rows],
        "count": count,
        "bakery": str(bakery.id),
        "dairy": str(dairy.id),
    }


@pytest.fixture()
def catalogue(db):
    return _build_catalogue(db, 250)


def _available(client, headers, **body) -> dict:
    payload = {"page": 1, "page_size": 50, **body}
    resp = client.post(
        "/api/v1/products/available", json=payload, headers=headers
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _names(body: dict) -> list[str]:
    return [item["name"] for item in body["items"]]


def _select_all(client, headers, **body) -> dict:
    resp = client.post(
        "/api/v1/products/select-all", json=body, headers=headers
    )
    assert resp.status_code == 200, resp.text
    return resp.json()


def _walk(client, headers, pages: int, **body) -> list[str]:
    seen: list[str] = []
    for page in range(1, pages + 1):
        seen.extend(_names(_available(client, headers, page=page, **body)))
    return seen


# ---------------------------------------------------------------------------
# 250 products
# ---------------------------------------------------------------------------


def test_250_products_first_page_is_50(client, admin_headers, catalogue):
    body = _available(client, admin_headers)
    assert body["total"] == 250
    assert body["pages"] == 5
    assert len(body["items"]) == 50
    assert _names(body)[0] == "Picker 0000"
    assert _names(body)[-1] == "Picker 0049"


def test_100_staged_of_250_leaves_the_remaining_150(
    client, admin_headers, catalogue
):
    staged = catalogue["ids"][:100]
    body = _available(client, admin_headers, exclude_ids=staged)

    assert body["total"] == 150
    assert body["pages"] == 3
    assert _names(body)[0] == "Picker 0100"
    assert not set(staged) & {item["id"] for item in body["items"]}

    seen = _walk(client, admin_headers, 3, exclude_ids=staged)
    assert len(seen) == 150
    assert len(set(seen)) == 150
    assert seen[0] == "Picker 0100"
    assert seen[-1] == "Picker 0249"


def test_paging_across_excluded_rows_never_skips_or_repeats(
    client, admin_headers, catalogue
):
    """Excluded rows sit exactly on two page boundaries (49, 50, 51)."""
    staged = catalogue["ids"][49:52] + catalogue["ids"][:10]
    expected = 250 - len(set(staged))

    seen = _walk(client, admin_headers, 5, exclude_ids=staged)
    assert len(seen) == expected
    assert len(set(seen)) == expected
    assert "Picker 0049" not in seen
    assert "Picker 0050" not in seen
    assert "Picker 0051" not in seen
    assert seen == sorted(seen)
    assert seen[0] == "Picker 0010"  # 0000-0009 are staged


# ---------------------------------------------------------------------------
# 500 / 1 000 products and drafts beyond the old 300-id bound
# ---------------------------------------------------------------------------


def test_500_products_page_through_10_pages(client, admin_headers, db):
    catalogue = _build_catalogue(db, 500)
    body = _available(client, admin_headers)
    assert body["total"] == 500
    assert body["pages"] == 10

    seen = _walk(client, admin_headers, 10)
    assert len(seen) == 500
    assert len(set(seen)) == 500
    assert seen == [f"Picker {index:04d}" for index in range(500)]


def test_600_staged_of_1000_leaves_400_and_is_not_rejected(
    client, admin_headers, db
):
    """The old implementation rejected more than 300 ids with a 422."""
    catalogue = _build_catalogue(db, 1000)
    staged = catalogue["ids"][:600]

    body = _available(client, admin_headers, exclude_ids=staged)
    assert body["total"] == 400
    assert body["pages"] == 8
    assert _names(body)[0] == "Picker 0600"
    assert not set(staged) & {item["id"] for item in body["items"]}

    seen = _walk(client, admin_headers, 8, exclude_ids=staged)
    assert len(seen) == 400
    assert len(set(seen)) == 400
    assert seen[0] == "Picker 0600"
    assert seen[-1] == "Picker 0999"


def test_select_all_matching_excludes_every_staged_product_beyond_300(
    client, admin_headers, db
):
    catalogue = _build_catalogue(db, 1000)
    staged = catalogue["ids"][:550]

    body = _select_all(client, admin_headers, exclude_ids=staged)
    assert body["total"] == 450
    assert len(body["items"]) == 450
    ids = {item["id"] for item in body["items"]}
    assert len(ids) == 450
    assert not set(staged) & ids


def test_500_staged_of_500_leaves_nothing(client, admin_headers, db):
    catalogue = _build_catalogue(db, 500)
    body = _available(client, admin_headers, exclude_ids=catalogue["ids"])
    assert body["total"] == 0
    assert body["pages"] == 1
    assert body["items"] == []


def test_reopening_the_picker_offers_only_the_new_products(
    client, admin_headers, catalogue
):
    """Two sessions: what session 1 confirmed is gone in session 2."""
    first = _walk(client, admin_headers, 2)  # 100 products added
    assert len(first) == 100
    confirmed = {
        item["id"]
        for page in (1, 2)
        for item in _available(client, admin_headers, page=page)["items"]
    }

    second = _available(client, admin_headers, exclude_ids=sorted(confirmed))
    assert second["total"] == 150
    assert not confirmed & {item["id"] for item in second["items"]}
    assert len(confirmed) + second["total"] == 250


# ---------------------------------------------------------------------------
# Search / category
# ---------------------------------------------------------------------------


def test_search_and_category_combine_with_exclusion(
    client, admin_headers, catalogue
):
    """Even ids are Bakery: search + category + exclusion in one query."""
    staged = [catalogue["ids"][index] for index in (20, 22, 24)]

    body = _available(
        client,
        admin_headers,
        search="Picker 002",
        category_id=catalogue["bakery"],
        exclude_ids=staged,
    )
    # 0020-0029 → five even (Bakery) → three staged → 0026 and 0028 remain.
    assert _names(body) == ["Picker 0026", "Picker 0028"]
    assert body["total"] == 2

    everything = _select_all(
        client,
        admin_headers,
        search="Picker 002",
        category_id=catalogue["bakery"],
        exclude_ids=staged,
    )
    assert everything["total"] == 2
    assert {item["id"] for item in everything["items"]} == {
        item["id"] for item in body["items"]
    }


def test_search_without_category_scopes_to_the_eligible_set(
    client, admin_headers, catalogue
):
    staged = catalogue["ids"][:10]
    body = _available(
        client, admin_headers, search="Picker 000", exclude_ids=staged
    )
    assert _names(body) == []


# ---------------------------------------------------------------------------
# Guard rails
# ---------------------------------------------------------------------------


def test_duplicate_and_unknown_ids_are_harmless(
    client, admin_headers, catalogue
):
    staged = catalogue["ids"][:5]
    body = _available(
        client,
        admin_headers,
        exclude_ids=staged + staged + [str(uuid.uuid4())],
    )
    assert body["total"] == 245


def test_page_size_is_bounded(client, admin_headers, catalogue):
    body = _available(client, admin_headers, page_size=5000)
    assert body["page_size"] == MAX_PAGE_SIZE
    assert len(body["items"]) == MAX_PAGE_SIZE
    assert body["pages"] == 3


def test_url_carried_exclusion_stays_bounded(client, admin_headers, catalogue):
    """The GET form is a URL: it keeps a transport bound (the picker never
    uses it — it posts the draft in a body with no such limit)."""
    too_many = [str(uuid.uuid4()) for _ in range(MAX_URL_EXCLUDE_IDS + 1)]
    resp = client.get(
        "/api/v1/products", params={"exclude_ids": too_many}, headers=admin_headers
    )
    assert resp.status_code == 422, resp.text
    assert resp.json()["error"]["code"] == "PRODUCT_EXCLUDE_TOO_MANY"


def test_available_keeps_the_product_view_permission(client, db, catalogue):
    headers = _login(client, "Guest No Roles", "9999")
    for path in ("/api/v1/products/available", "/api/v1/products/select-all"):
        resp = client.post(
            path,
            json={"exclude_ids": catalogue["ids"][:2]},
            headers=headers,
        )
        assert resp.status_code == 403, (path, resp.text)
