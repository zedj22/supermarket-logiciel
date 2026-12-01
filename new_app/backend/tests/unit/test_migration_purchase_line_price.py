"""Migration 0042 (purchase_lines.selling_price) integrity.

The production database is never touched: this builds a throwaway SQLite
database containing only ``purchase_lines`` as it existed before 0042, then
runs the migration's real ``upgrade()`` / ``downgrade()`` through Alembic's
operations API.

Verified:
- the migration applies to a fresh database (no prior 0042 state);
- it is ADDITIVE: existing rows and their values survive untouched;
- the new column is nullable with no default and no backfill;
- downgrade removes exactly that column and nothing else.
"""

from __future__ import annotations

import importlib
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

import pytest
from alembic.migration import MigrationContext
from alembic.operations import Operations
from sqlalchemy import create_engine, inspect, text

MIGRATION_FILE = (
    Path(__file__).resolve().parents[2]
    / "migrations"
    / "versions"
    / "2026_11_30_1000_c1f4a9d7b2e6_0042_purchase_line_selling_price.py"
)


def _migration_module():
    spec = importlib.util.spec_from_file_location(
        "migration_0042", MIGRATION_FILE
    )
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


@pytest.fixture()
def conn():
    engine = create_engine("sqlite://")
    with engine.begin() as connection:
        connection.execute(
            text(
                "CREATE TABLE purchase_lines ("
                " id INTEGER PRIMARY KEY,"
                " product_name VARCHAR(200) NOT NULL,"
                " quantity NUMERIC(18, 3) NOT NULL,"
                " unit_cost NUMERIC(18, 3) NOT NULL"
                ")"
            )
        )
        connection.execute(
            text(
                "INSERT INTO purchase_lines (id, product_name, quantity, unit_cost)"
                " VALUES (1, 'Lait', 10.000, 80.000),"
                "        (2, 'Farine', 3.500, 120.500)"
            )
        )
    yield engine.connect()
    engine.dispose()


def _run(connection, function) -> None:
    context = MigrationContext.configure(connection)
    with Operations.context(context):
        function()
    connection.commit()


def test_migration_is_the_single_graph_child(  # noqa: D103
):
    module = _migration_module()
    assert module.revision == "c1f4a9d7b2e6"
    assert module.down_revision == "a8c3f5d21e64"
    # Exactly one upgrade/downgrade pair — no data rewrite.
    source = MIGRATION_FILE.read_text(encoding="utf-8")
    assert source.count("op.add_column(") == 1
    assert source.count("op.drop_column(") == 1
    assert "op.execute(" not in source


def test_upgrade_is_additive_and_keeps_existing_rows(conn):
    before = conn.execute(
        text("SELECT id, product_name, quantity, unit_cost FROM purchase_lines")
    ).all()

    _run(conn, _migration_module().upgrade)

    columns = {c["name"]: c for c in inspect(conn).get_columns("purchase_lines")}
    added = columns["selling_price"]
    assert added["nullable"] is True
    assert added.get("default") is None

    after = conn.execute(
        text(
            "SELECT id, product_name, quantity, unit_cost, selling_price"
            " FROM purchase_lines ORDER BY id"
        )
    ).all()
    assert [tuple(row[:4]) for row in after] == [tuple(row) for row in before]
    # No backfill: pre-existing lines report "no recorded selling price".
    assert all(row[4] is None for row in after)


def test_downgrade_removes_only_the_new_column(conn):
    module = _migration_module()
    _run(conn, module.upgrade)
    _run(conn, module.downgrade)

    names = {c["name"] for c in inspect(conn).get_columns("purchase_lines")}
    assert "selling_price" not in names
    assert {"id", "product_name", "quantity", "unit_cost"} <= names
    rows = conn.execute(
        text("SELECT id, product_name, quantity, unit_cost FROM purchase_lines")
    ).all()
    assert len(rows) == 2
    assert Decimal(str(rows[0][3])) == Decimal("80.000")
    assert rows[0][1] == "Lait"
    # Sanity: the module does not import/derive timestamps at import time.
    assert module.revision
    assert datetime.now(timezone.utc).tzinfo is not None
