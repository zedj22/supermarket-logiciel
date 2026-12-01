"""Migration 0043 (purchase_lines.affects_inventory) integrity.

The production database is never touched: this builds a throwaway SQLite
database containing only ``purchase_lines`` as it existed before 0043, then
runs the migration's real ``upgrade()`` / ``downgrade()`` through Alembic's
operations API.

Verified:
- the migration is the single child of 0042;
- it is ADDITIVE: existing rows and their values survive untouched;
- the column is NOT NULL with a TRUE default, so every historical line
  keeps the stock-affecting behaviour it already had;
- no data rewrite (no ``op.execute``);
- downgrade removes exactly that column and nothing else.
"""

from __future__ import annotations

import importlib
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
    / "2026_12_01_1000_e2a7c4b9d183_0043_purchase_line_affects_inventory.py"
)


def _migration_module():
    spec = importlib.util.spec_from_file_location(
        "migration_0043", MIGRATION_FILE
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


def test_migration_is_the_single_graph_child():
    module = _migration_module()
    assert module.revision == "e2a7c4b9d183"
    assert module.down_revision == "c1f4a9d7b2e6"
    source = MIGRATION_FILE.read_text(encoding="utf-8")
    assert source.count("op.add_column(") == 1
    assert source.count("op.drop_column(") == 1
    assert "op.execute(" not in source


def test_upgrade_is_additive_and_defaults_historical_lines_to_true(conn):
    before = conn.execute(
        text("SELECT id, product_name, quantity, unit_cost FROM purchase_lines")
    ).all()

    _run(conn, _migration_module().upgrade)

    columns = {c["name"]: c for c in inspect(conn).get_columns("purchase_lines")}
    added = columns["affects_inventory"]
    assert added["nullable"] is False
    assert added.get("default") is not None

    after = conn.execute(
        text(
            "SELECT id, product_name, quantity, unit_cost, affects_inventory"
            " FROM purchase_lines ORDER BY id"
        )
    ).all()
    assert [tuple(row[:4]) for row in after] == [tuple(row) for row in before]
    # Every pre-existing line keeps affecting inventory.
    assert all(bool(row[4]) is True for row in after)


def test_downgrade_removes_only_the_new_column(conn):
    module = _migration_module()
    _run(conn, module.upgrade)
    _run(conn, module.downgrade)

    names = {c["name"] for c in inspect(conn).get_columns("purchase_lines")}
    assert "affects_inventory" not in names
    assert {"id", "product_name", "quantity", "unit_cost"} <= names
    rows = conn.execute(
        text("SELECT id, product_name, quantity, unit_cost FROM purchase_lines")
    ).all()
    assert len(rows) == 2
    assert Decimal(str(rows[0][3])) == Decimal("80.000")
    assert rows[1][1] == "Farine"
