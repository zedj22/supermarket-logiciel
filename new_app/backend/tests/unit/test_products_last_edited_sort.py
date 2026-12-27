"""Products "Last Edited" ordering (sort_by=updated_at, sort_order=desc).

Covers the authoritative modification timestamp (products.updated_at):
newest-modified first, deterministic tie-breaker (Product.id), combination
with search / category / pagination, and the create/update timestamp rules.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timezone

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.db.base import Base
from app.models.catalog import Category, Product
from app.schemas.catalog import ProductUpdateRequest
from app.services.catalog import ProductService


@pytest.fixture()
def db():
    engine = create_engine(
        "sqlite://",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(bind=engine)
    Session = sessionmaker(bind=engine, autoflush=False)
    session = Session()
    yield session
    session.close()
    engine.dispose()


def _ts(year: int, month: int, day: int, hour: int = 0) -> datetime:
    return datetime(year, month, day, hour, tzinfo=timezone.utc)


def _add_product(
    db,
    name: str,
    *,
    updated_at: datetime,
    barcode: str | None = None,
    category: Category | None = None,
    price: float = 10,
) -> Product:
    product = Product(
        name=name,
        barcode=barcode or f"BC-{uuid.uuid4().hex[:10]}",
        price=price,
        cost=1,
        quantity=5,
        unit="piece",
        category_id=category.id if category is not None else None,
        updated_at=updated_at,
    )
    db.add(product)
    db.flush()
    return product


def _names(items) -> list[str]:
    return [p.name for p in items]


def test_last_edited_sorts_most_recently_modified_first(db):
    service = ProductService(db)
    _add_product(db, "Old", updated_at=_ts(2024, 1, 1))
    _add_product(db, "Newest", updated_at=_ts(2025, 6, 1))
    _add_product(db, "Middle", updated_at=_ts(2025, 3, 1))
    db.commit()

    items, total = service.list(
        page=1, page_size=10, sort_by="updated_at", sort_order="desc"
    )
    assert total == 3
    assert _names(items) == ["Newest", "Middle", "Old"]


def test_default_order_remains_name_ascending(db):
    service = ProductService(db)
    _add_product(db, "Zebra", updated_at=_ts(2025, 6, 1))
    _add_product(db, "Apple", updated_at=_ts(2024, 1, 1))
    _add_product(db, "Mango", updated_at=_ts(2025, 1, 1))
    db.commit()

    items, _ = service.list(page=1, page_size=10)
    assert _names(items) == ["Apple", "Mango", "Zebra"]


def test_identical_timestamps_use_deterministic_id_secondary_sort(db):
    service = ProductService(db)
    same = _ts(2025, 5, 5, 12)
    products = [
        _add_product(db, f"Same {i}", updated_at=same) for i in range(5)
    ]
    db.commit()
    expected_ids = sorted(str(p.id) for p in products)

    for _ in range(3):
        items, _ = service.list(
            page=1, page_size=10, sort_by="updated_at", sort_order="desc"
        )
        assert [str(p.id) for p in items] == expected_ids


def test_last_edited_combines_with_search(db):
    service = ProductService(db)
    _add_product(db, "Apple recent", updated_at=_ts(2025, 6, 1))
    _add_product(db, "Apple old", updated_at=_ts(2024, 1, 1))
    _add_product(db, "Banana recent", updated_at=_ts(2025, 7, 1))
    db.commit()

    items, total = service.list(
        page=1,
        page_size=10,
        search="apple",
        sort_by="updated_at",
        sort_order="desc",
    )
    assert total == 2
    assert _names(items) == ["Apple recent", "Apple old"]


def test_last_edited_combines_with_category_filter(db):
    service = ProductService(db)
    drinks = Category(name="Drinks")
    food = Category(name="Food")
    db.add_all([drinks, food])
    db.flush()
    _add_product(db, "Juice", updated_at=_ts(2025, 6, 1), category=drinks)
    _add_product(db, "Soda", updated_at=_ts(2024, 1, 1), category=drinks)
    _add_product(db, "Bread", updated_at=_ts(2025, 7, 1), category=food)
    db.commit()

    items, total = service.list(
        page=1,
        page_size=10,
        category_id=drinks.id,
        sort_by="updated_at",
        sort_order="desc",
    )
    assert total == 2
    assert _names(items) == ["Juice", "Soda"]


def test_last_edited_pagination_has_no_duplicates_or_gaps(db):
    service = ProductService(db)
    for i in range(5):
        _add_product(db, f"P{i}", updated_at=_ts(2025, 1, i + 1))

    db.commit()
    seen: list[str] = []
    for page in (1, 2, 3):
        items, total = service.list(
            page=page,
            page_size=2,
            sort_by="updated_at",
            sort_order="desc",
        )
        assert total == 5
        seen.extend(_names(items))

    assert seen == ["P4", "P3", "P2", "P1", "P0"]
    assert len(seen) == len(set(seen))


def test_old_timestamp_stays_last_and_never_bumped_by_read(db):
    service = ProductService(db)
    old = _add_product(db, "Legacy", updated_at=_ts(2000, 1, 1))
    _add_product(db, "Edited", updated_at=_ts(2025, 1, 1))
    db.commit()

    service.list(page=1, page_size=10, sort_by="updated_at", sort_order="desc")
    db.expire_all()
    refreshed = db.get(Product, old.id)
    assert refreshed.updated_at is not None
    assert refreshed.updated_at.year == 2000


def test_create_sets_modification_timestamp(db):
    service = ProductService(db)
    _add_product(db, "Fresh", updated_at=_ts(2025, 1, 1))
    db.commit()
    product = Product(
        name="Created",
        barcode="CREATED-1",
        price=10,
        cost=1,
        quantity=1,
        unit="piece",
    )
    db.add(product)
    db.commit()
    db.refresh(product)
    assert product.created_at is not None
    assert product.updated_at is not None
    assert product.updated_at == product.created_at


def test_update_advances_updated_at(db):
    service = ProductService(db)
    product = _add_product(db, "Before", updated_at=_ts(2020, 1, 1))
    db.commit()

    service.update(product.id, ProductUpdateRequest(name="After"))
    db.expire_all()
    refreshed = db.get(Product, product.id)
    assert refreshed.name == "After"
    assert refreshed.updated_at is not None
    assert refreshed.updated_at.year > 2020


def test_read_list_does_not_modify_created_or_updated_at(db):
    """Displaying/sorting the catalog must never touch stored timestamps."""
    created = _ts(2020, 3, 4, 5)
    updated = _ts(2025, 6, 1, 12)
    product = Product(
        name="ReadOnly",
        barcode="READONLY-1",
        price=10,
        cost=1,
        quantity=5,
        unit="piece",
        created_at=created,
        updated_at=updated,
    )
    db.add(product)
    db.commit()
    product_id = product.id

    service = ProductService(db)
    for _ in range(2):
        service.list(
            page=1, page_size=10, sort_by="updated_at", sort_order="desc"
        )
    db.expire_all()
    refreshed = db.get(Product, product_id)
    assert refreshed.created_at is not None
    assert refreshed.updated_at is not None
    assert refreshed.created_at.replace(tzinfo=timezone.utc) == created
    assert refreshed.updated_at.replace(tzinfo=timezone.utc) == updated
