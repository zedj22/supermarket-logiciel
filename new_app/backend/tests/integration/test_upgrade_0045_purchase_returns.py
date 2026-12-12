"""H1: prove the upgrade from ``b7d1c3e5f9a2`` to ``f3c9a1d7e5b2``.

The only database this module touches is a scratch database that it creates
itself: ``supermarket_pro_upgrade_test``.  The development database, the
shared test database and any customer database are refused by name *and* by
URL shape before a single connection is opened.

What is exercised:

1. a database is migrated to the exact previous revision ``b7d1c3e5f9a2``;
2. representative business rows are inserted (supplier, product, purchase,
   purchase line) through the ORM, so they are valid rows, not raw guesses;
3. the production migration path (``postgres_provisioning.run_migrations``,
   i.e. ``alembic upgrade head`` in a subprocess) is executed;
4. the result is asserted: revision ``f3c9a1d7e5b2``, both new tables, their
   foreign keys, indexes and unique constraints;
5. the pre-existing rows are compared value by value;
6. the same migration path is run again and must report "no change";
7. a failing migration leaves the database exactly where it was, and the
   next run recovers.

Skipped when PostgreSQL is not reachable, exactly like the other
integration modules.
"""

from __future__ import annotations

import os
import uuid
from decimal import Decimal
from pathlib import Path

import psycopg2
import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import Session

from app.core import postgres_provisioning as pp
from app.core.config import BACKEND_ROOT
from app.models import Product, Purchase, PurchaseLine, Supplier

#: This module may only ever create and migrate THIS database.
SCRATCH_DB = "supermarket_pro_upgrade_test"

#: Databases that must never be touched by this module.
FORBIDDEN_DATABASES = (
    "supermarket_pro",
    "supermarket_pro_dev",
    "supermarket_pro_test",
    "supermarket_pro_staging",
    "postgres",
    "template0",
    "template1",
)

PREVIOUS_REVISION = "b7d1c3e5f9a2"  # 0044_purchase_registers_payable
EXPECTED_HEAD = "f3c9a1d7e5b2"  # 0045_purchase_returns


def _admin_url() -> str | None:
    """Maintenance URL on the server that hosts the configured database.

    The developer's own database name is never opened: only its *server* is
    reused, with the connection pointed at ``postgres`` so a scratch database
    can be created next to it.  ``SUPERMARKET_PG_ADMIN_URL`` overrides both.
    """
    override = (os.environ.get("SUPERMARKET_PG_ADMIN_URL") or "").strip()
    if override:
        return override
    url = None
    env_file = Path(BACKEND_ROOT) / ".env"
    if env_file.is_file():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            if line.startswith("DATABASE_URL="):
                url = line.split("=", 1)[1].strip()
                break
    url = url or (os.environ.get("DATABASE_URL") or "").strip()
    if "postgresql" not in url:
        return None
    return url.rsplit("/", 1)[0] + "/postgres"


ADMIN_URL = _admin_url()
SCRATCH_URL = (
    ADMIN_URL.rsplit("/", 1)[0] + "/" + SCRATCH_DB if ADMIN_URL else None
)


def _scratch_available() -> bool:
    if not ADMIN_URL:
        return False
    try:
        conn = psycopg2.connect(ADMIN_URL, connect_timeout=4)
        conn.close()
        return True
    except Exception:  # noqa: BLE001 - unavailable means "skip", never fail
        return False


PG_AVAILABLE = _scratch_available()

pytestmark = pytest.mark.skipif(
    not PG_AVAILABLE,
    reason="isolated PostgreSQL scratch server not reachable",
)


# ── isolation guards ───────────────────────────────────────────────────────


def _assert_scratch_url(url: str) -> None:
    """Refuse any URL that is not exactly the scratch database.

    Checked on the string, before connecting, so a wrong configuration can
    never even open a socket to a real database.
    """
    assert url, "no PostgreSQL URL configured"
    tail = url.rsplit("/", 1)[-1].split("?", 1)[0]
    assert tail == SCRATCH_DB, f"refusing non-scratch database: {tail!r}"
    for forbidden in FORBIDDEN_DATABASES:
        assert not url.endswith("/" + forbidden), forbidden


#: The dedicated, disposable cluster this module may destroy databases on.
#: A name check is not enough: the server is asked for its own data directory,
#: port and address, and the fixture refuses to run anywhere else.
ISOLATED_DATA_DIR = (os.environ.get("SUPERMARKET_PG_ISOLATED_DATA_DIR") or "").strip()
ISOLATED_PORT = (os.environ.get("SUPERMARKET_PG_ISOLATED_PORT") or "").strip()
LOOPBACK = ("127.0.0.1", "::1", "localhost")


def _assert_instance_identity(conn) -> None:
    """Prove *which* server this is before a single database is dropped.

    Host, port, data directory and database name all have to match the
    injected isolated-cluster facts.  Without those facts the destructive
    part is skipped: an unidentified server is never treated as scratch.
    """
    if not ISOLATED_DATA_DIR:
        pytest.skip("SUPERMARKET_PG_ISOLATED_DATA_DIR not set: server identity unknown")
    with conn.cursor() as cur:
        try:
            cur.execute(
                "SELECT current_setting('data_directory'), current_setting('port'), "
                "current_database(), coalesce(inet_server_addr()::text, 'local')"
            )
            data_dir, port, dbname, addr = cur.fetchone()
        finally:
            # leave no open transaction: the caller sets autocommit next
            conn.rollback()
    assert Path(data_dir).resolve() == Path(ISOLATED_DATA_DIR).resolve(), (
        f"refusing to drop databases on a foreign cluster: {data_dir!r}"
    )
    if ISOLATED_PORT:
        assert str(port) == ISOLATED_PORT, f"unexpected port {port!r}"
    assert dbname == "postgres", dbname
    # Windows reports the server address with its netmask ("127.0.0.1/32").
    host = addr.split("/", 1)[0]
    assert host in LOOPBACK, f"not a loopback server: {addr!r}"


@pytest.fixture(scope="module", autouse=True)
def scratch_database():
    """Create (or recreate) the scratch database, and prove it is scratch."""
    if not PG_AVAILABLE:
        pytest.skip("isolated PostgreSQL scratch server not reachable")
    _assert_scratch_url(SCRATCH_URL)
    assert ADMIN_URL.endswith("/postgres"), ADMIN_URL.rsplit("/", 1)[-1]

    admin = psycopg2.connect(ADMIN_URL)
    _assert_instance_identity(admin)
    admin.autocommit = True
    try:
        with admin.cursor() as cur:
            cur.execute("SELECT 1 FROM pg_database WHERE datname = %s", (SCRATCH_DB,))
            exists = cur.fetchone() is not None
        if exists:  # only ever our own scratch database
            with admin.cursor() as cur:
                cur.execute(
                    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                    "WHERE datname = %s AND pid <> pg_backend_pid()",
                    (SCRATCH_DB,),
                )
            with admin.cursor() as cur:
                cur.execute(f'DROP DATABASE "{SCRATCH_DB}"')
        with admin.cursor() as cur:
            cur.execute(f'CREATE DATABASE "{SCRATCH_DB}"')
    finally:
        admin.close()
    yield SCRATCH_DB


def _connect(url: str = SCRATCH_URL):
    conn = psycopg2.connect(url)
    conn.autocommit = True
    return conn


def _revision() -> str | None:
    with _connect() as conn, conn.cursor() as cur:
        try:
            cur.execute("SELECT version_num FROM alembic_version LIMIT 1")
        except psycopg2.errors.UndefinedTable:
            return None
        row = cur.fetchone()
        return row[0] if row else None


# ── business data ──────────────────────────────────────────────────────────


def _insert_business_rows() -> dict[str, object]:
    """Insert one supplier, one product, one received purchase with a line."""
    engine = create_engine(SCRATCH_URL, future=True)
    try:
        with Session(bind=engine) as db:
            supplier = Supplier(
                name="Audit Supplier SARL",
                phone="0555 01 02 03",
                balance=Decimal("1500.000"),
            )
            product = Product(
                name="Audit Sugar 1kg",
                barcode="AUDIT-0001",
                sku="AUD-SUG",
                unit="kg",
                price=Decimal("250.000"),
                cost=Decimal("200.000"),
                avg_cost=Decimal("200.000"),
                quantity=Decimal("40.000"),
            )
            db.add_all([supplier, product])
            db.flush()
            purchase = Purchase(
                invoice_number="PUR-AUDIT-0001",
                status="received",
                supplier_id=supplier.id,
                subtotal=Decimal("3000.000"),
                discount=Decimal("0.000"),
                total=Decimal("3000.000"),
                paid=Decimal("1000.000"),
            )
            db.add(purchase)
            db.flush()
            line = PurchaseLine(
                purchase_id=purchase.id,
                product_id=product.id,
                product_name=product.name,
                product_unit=product.unit,
                quantity=Decimal("12.000"),
                unit_cost=Decimal("250.000"),
                line_total=Decimal("3000.000"),
            )
            db.add(line)
            db.commit()
            ids = {
                "supplier": str(supplier.id),
                "product": str(product.id),
                "purchase": str(purchase.id),
                "line": str(line.id),
            }
    finally:
        engine.dispose()
    return ids


def _business_snapshot() -> dict[str, object]:
    """Every row and value the upgrade must not change."""
    with _connect() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM suppliers")
        suppliers = cur.fetchone()[0]
        cur.execute("SELECT COUNT(*) FROM products")
        products = cur.fetchone()[0]
        cur.execute("SELECT COUNT(*) FROM purchases")
        purchases = cur.fetchone()[0]
        cur.execute("SELECT COUNT(*) FROM purchase_lines")
        lines = cur.fetchone()[0]
        cur.execute(
            "SELECT name, phone, balance FROM suppliers ORDER BY name"
        )
        supplier_rows = cur.fetchall()
        cur.execute(
            "SELECT name, barcode, unit, price, cost, quantity "
            "FROM products ORDER BY name"
        )
        product_rows = cur.fetchall()
        cur.execute(
            "SELECT invoice_number, status, subtotal, total, paid "
            "FROM purchases ORDER BY invoice_number"
        )
        purchase_rows = cur.fetchall()
        cur.execute(
            "SELECT product_name, quantity, unit_cost, line_total "
            "FROM purchase_lines ORDER BY product_name"
        )
        line_rows = cur.fetchall()
    return {
        "counts": (suppliers, products, purchases, lines),
        "suppliers": supplier_rows,
        "products": product_rows,
        "purchases": purchase_rows,
        "lines": line_rows,
    }


# ── schema probes ──────────────────────────────────────────────────────────


def _tables() -> set[str]:
    with _connect() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT table_name FROM information_schema.tables "
            "WHERE table_schema = 'public' AND table_type = 'BASE TABLE'"
        )
        return {row[0] for row in cur.fetchall()}


def _foreign_keys(table: str) -> dict[str, tuple[str, str, str]]:
    """{constraint: (column, referred table, on delete)} for one table."""
    with _connect() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT c.conname,
                   a.attname,
                   ref.relname,
                   c.confdeltype
            FROM pg_constraint c
            JOIN pg_class t ON t.oid = c.conrelid
            JOIN pg_class ref ON ref.oid = c.confrelid
            JOIN pg_attribute a ON a.attrelid = c.conrelid
                               AND a.attnum = c.conkey[1]
            WHERE c.contype = 'f' AND t.relname = %s
            """,
            (table,),
        )
        # confdeltype: a=NO ACTION, r=RESTRICT, c=CASCADE, n=SET NULL, d=SET DEFAULT
        actions = {"a": "NO ACTION", "r": "RESTRICT", "c": "CASCADE",
                   "n": "SET NULL", "d": "SET DEFAULT"}
        return {
            row[0]: (row[1], row[2], actions.get(row[3], row[3]))
            for row in cur.fetchall()
        }


def _indexes(table: str) -> set[str]:
    with _connect() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT indexname FROM pg_indexes WHERE schemaname = 'public' "
            "AND tablename = %s",
            (table,),
        )
        return {row[0] for row in cur.fetchall()}


def _unique_indexes(table: str) -> set[str]:
    with _connect() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT i.relname
            FROM pg_index x
            JOIN pg_class i ON i.oid = x.indexrelid
            JOIN pg_class t ON t.oid = x.indrelid
            WHERE t.relname = %s AND x.indisunique
            """,
            (table,),
        )
        return {row[0] for row in cur.fetchall()}


# ── the upgrade ────────────────────────────────────────────────────────────


@pytest.fixture(scope="module")
def upgraded():
    """Migrate to the previous revision, seed data, then migrate to head."""
    # 1. exact previous revision through the production migration path
    outcome = pp.run_migrations(SCRATCH_URL, revision=PREVIOUS_REVISION)
    assert outcome.after == PREVIOUS_REVISION

    # the purchase-return tables must NOT exist yet
    assert "purchase_returns" not in _tables()
    assert "purchase_return_lines" not in _tables()

    # 2. representative business data
    ids = _insert_business_rows()
    before = _business_snapshot()

    # 3./4. the production path, upgrade head
    upgrade = pp.run_migrations(SCRATCH_URL)
    return {"ids": ids, "before": before, "outcome": outcome, "upgrade": upgrade}


class TestUpgradePathProof:
    def test_previous_revision_reached(self, upgraded):
        assert upgraded["outcome"].before is None
        assert upgraded["outcome"].after == PREVIOUS_REVISION

    def test_final_revision_is_0045(self, upgraded):
        assert upgraded["upgrade"].before == PREVIOUS_REVISION
        assert upgraded["upgrade"].after == EXPECTED_HEAD
        assert _revision() == EXPECTED_HEAD
        assert upgraded["upgrade"].changed is True

    def test_both_tables_exist(self, upgraded):
        tables = _tables()
        assert "purchase_returns" in tables
        assert "purchase_return_lines" in tables

    def test_purchase_returns_columns(self, upgraded):
        with _connect() as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT column_name, is_nullable FROM information_schema.columns "
                "WHERE table_name = 'purchase_returns' ORDER BY ordinal_position"
            )
            columns = {row[0]: row[1] for row in cur.fetchall()}
        for name in (
            "id", "return_number", "purchase_id", "supplier_id", "user_id",
            "reason", "subtotal", "total", "payable_reduction",
            "unapplied_amount", "note", "device_id", "client_request_id",
            "return_date", "created_at", "updated_at", "version",
        ):
            assert name in columns, name
        assert columns["purchase_id"] == "NO"

    def test_foreign_keys(self, upgraded):
        # exact expectations, by column -> (table, on delete)
        returns = _foreign_keys("purchase_returns")
        by_column = {value[0]: value[1:] for value in returns.values()}
        assert by_column["purchase_id"] == ("purchases", "RESTRICT")
        assert by_column["supplier_id"] == ("suppliers", "SET NULL")
        assert by_column["user_id"] == ("users", "SET NULL")

        line_fks = _foreign_keys("purchase_return_lines")
        by_column = {value[0]: value[1:] for value in line_fks.values()}
        assert by_column["purchase_return_id"] == ("purchase_returns", "CASCADE")
        assert by_column["purchase_line_id"] == ("purchase_lines", "RESTRICT")
        assert by_column["product_id"] == ("products", "RESTRICT")
        assert by_column["variant_id"] == ("product_variants", "RESTRICT")

    def test_indexes(self, upgraded):
        assert _indexes("purchase_returns") >= {
            "ix_purchase_returns_id",
            "ix_purchase_returns_return_number",
            "ix_purchase_returns_purchase_id",
            "ix_purchase_returns_supplier_id",
            "ix_purchase_returns_return_date",
            "ix_purchase_returns_client_request_id",
        }
        assert _indexes("purchase_return_lines") >= {
            "ix_purchase_return_lines_id",
            "ix_purchase_return_lines_purchase_return_id",
            "ix_purchase_return_lines_purchase_line_id",
            "ix_purchase_return_lines_product_id",
        }

    def test_unique_constraints(self, upgraded):
        unique = _unique_indexes("purchase_returns")
        assert "ix_purchase_returns_return_number" in unique
        assert "ix_purchase_returns_client_request_id" in unique

    def test_business_data_unchanged(self, upgraded):
        after = _business_snapshot()
        before = upgraded["before"]
        assert after["counts"] == before["counts"] == (1, 1, 1, 1)
        assert after["suppliers"] == before["suppliers"]
        assert after["products"] == before["products"]
        assert after["purchases"] == before["purchases"]
        assert after["lines"] == before["lines"]

    def test_rows_are_still_by_id(self, upgraded):
        ids = upgraded["ids"]
        with _connect() as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT invoice_number, total FROM purchases WHERE id = %s",
                (ids["purchase"],),
            )
            row = cur.fetchone()
        assert row is not None
        assert row[0] == "PUR-AUDIT-0001"
        assert row[1] == Decimal("3000.000")


class TestIdempotentAndFailurePaths:
    def test_second_run_reports_no_change(self, upgraded):
        before = _business_snapshot()
        again = pp.run_migrations(SCRATCH_URL)
        assert again.before == again.after == EXPECTED_HEAD
        assert again.changed is False
        assert _business_snapshot() == before

    def test_failed_migration_leaves_the_database_intact(self, upgraded):
        before_revision = _revision()
        before = _business_snapshot()
        with pytest.raises(pp.MigrationError):
            pp.run_migrations(SCRATCH_URL, revision="no_such_revision")
        assert _revision() == before_revision
        assert _business_snapshot() == before

    def test_recovery_after_failure(self, upgraded):
        # a failed run never blocks the next, correct run
        with pytest.raises(pp.MigrationError):
            pp.run_migrations(SCRATCH_URL, revision="no_such_revision")
        recovered = pp.run_migrations(SCRATCH_URL)
        assert recovered.after == EXPECTED_HEAD
        assert recovered.changed is False

    def test_new_tables_are_writable_after_upgrade(self, upgraded):
        """The upgraded schema accepts a return row linked to the old purchase."""
        ids = upgraded["ids"]
        return_id = str(uuid.uuid4())
        line_id = str(uuid.uuid4())
        with _connect() as conn, conn.cursor() as cur:
            cur.execute(
                "INSERT INTO purchase_returns "
                "(id, return_number, purchase_id, subtotal, total, "
                "payable_reduction, unapplied_amount) "
                "VALUES (%s, %s, %s, 500, 500, 500, 0)",
                (return_id, "PRE-AUDIT-0001", ids["purchase"]),
            )
            cur.execute(
                "INSERT INTO purchase_return_lines "
                "(id, purchase_return_id, purchase_line_id, product_id, "
                "product_name, product_unit, quantity, quantity_base, "
                "unit_cost, line_total) "
                "VALUES (%s, %s, %s, %s, %s, %s, 2, 2, 250, 500)",
                (
                    line_id,
                    return_id,
                    ids["line"],
                    ids["product"],
                    "Audit Sugar 1kg",
                    "kg",
                ),
            )
            cur.execute(
                "SELECT COUNT(*) FROM purchase_return_lines "
                "WHERE purchase_return_id = %s",
                (return_id,),
            )
            assert cur.fetchone()[0] == 1
        # the old rows are still exactly as they were
        snapshot = _business_snapshot()
        assert snapshot["counts"] == (1, 1, 1, 1)
