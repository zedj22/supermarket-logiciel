"""Phase 3 — the read-only runtime schema guard.

The guard must allow serving only when the database is exactly at the head
of the SHIPPED migration chain.  Every other answer fails closed and never
changes the database.
"""

from __future__ import annotations

from pathlib import Path

import pytest

from app.core import schema_guard


# ── fakes ───────────────────────────────────────────────────────────────


class _UndefinedTable(Exception):
    pgcode = "42P01"


class _FakeCursor:
    def __init__(self, rows, exc=None):
        self._rows = rows
        self._exc = exc

    def execute(self, sql):  # noqa: ARG002 - one fixed query is expected
        if self._exc is not None:
            raise self._exc

    def fetchall(self):
        return list(self._rows)

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        return False


class _FakeConn:
    def __init__(self, rows, exc=None):
        self._rows = rows
        self._exc = exc
        self.closed = False

    def cursor(self):
        return _FakeCursor(self._rows, self._exc)

    def close(self):
        self.closed = True


def _connect_returning(rows, exc=None):
    def connect(_url, connect_timeout=10):  # noqa: ARG001
        return _FakeConn(rows, exc)

    return connect


def _connect_failing(message="could not connect"):
    def connect(_url, connect_timeout=10):  # noqa: ARG001
        raise RuntimeError(message)

    return connect


def _chain(tmp_path: Path, revisions: dict[str, str | None]) -> Path:
    """A minimal migration package: {revision: down_revision}."""
    versions = tmp_path / "migrations" / "versions"
    versions.mkdir(parents=True, exist_ok=True)
    for revision, down in revisions.items():
        down_text = "None" if down is None else repr(down)
        (versions / f"{revision}_test.py").write_text(
            f'"""test revision {revision}"""\n'
            f"revision = {revision!r}\n"
            f"down_revision = {down_text}\n"
            "branch_labels = None\n"
            "depends_on = None\n\n"
            "def upgrade():\n    pass\n\n"
            "def downgrade():\n    pass\n",
            encoding="utf-8",
        )
    return tmp_path / "migrations"


# ── the shipped chain ───────────────────────────────────────────────────


def test_shipped_head_is_the_known_current_revision():
    """The chain that ships with this build ends at f3c9a1d7e5b2."""
    head, code, detail = schema_guard.expected_head()
    assert code == "", detail
    assert head == "f3c9a1d7e5b2"


def test_exact_match_allows_startup():
    head = schema_guard.expected_head()[0]
    check = schema_guard.check_schema(
        "postgresql://app:pw@127.0.0.1:5432/supermarket_pro",
        connect=_connect_returning([(head,)]),
    )
    assert check.ok is True
    assert check.code == schema_guard.CODE_MATCH
    assert check.actual == head
    assert "supermarket_pro" in check.detail
    assert "app:pw" not in check.detail and "pw@" not in check.detail


def test_older_revision_is_behind_and_blocks_startup(tmp_path):
    chain = _chain(tmp_path, {"aaaa": None, "bbbb": "aaaa"})
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        script_dir=chain,
        connect=_connect_returning([("aaaa",)]),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_BEHIND
    assert check.expected == "bbbb" and check.actual == "aaaa"
    assert "installer" in check.detail


def test_unknown_revision_blocks_startup(tmp_path):
    chain = _chain(tmp_path, {"aaaa": None})
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        script_dir=chain,
        connect=_connect_returning([("zzzz",)]),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNKNOWN
    assert "zzzz" in check.detail


def test_missing_alembic_version_blocks_startup():
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        connect=_connect_returning([], _UndefinedTable("relation does not exist")),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_MISSING
    assert "alembic_version" in check.detail


def test_empty_alembic_version_blocks_startup():
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        connect=_connect_returning([]),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_MISSING


def test_database_connection_failure_blocks_startup():
    check = schema_guard.check_schema(
        "postgresql://u:secret@127.0.0.1:5432/db",
        connect=_connect_failing("connection refused"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNREACHABLE
    assert "secret" not in check.detail


def test_explicit_test_mode_allows_sqlite():
    """The launcher's own tests use sqlite; only an explicit test mode may."""
    check = schema_guard.check_schema(
        "sqlite:///:memory:",
        mode=schema_guard.MODE_TEST,
        connect=_connect_failing("should not connect"),
    )
    assert check.code == schema_guard.CODE_NOT_APPLICABLE
    assert check.ok is True
    assert check.mode == schema_guard.MODE_TEST
    assert "test mode" in check.detail


def test_no_database_url_blocks_startup():
    check = schema_guard.check_schema("", connect=_connect_returning([]))
    assert check.ok is False
    assert check.code == schema_guard.CODE_MALFORMED_URL


# ── Phase 3.1: environment-aware, fail-closed policy ────────────────────


def test_production_accepts_postgres_at_the_shipped_head():
    head = schema_guard.expected_head()[0]
    check = schema_guard.check_schema(
        "postgresql://app:s3cret@127.0.0.1:5432/supermarket_pro",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect_returning([(head,)]),
    )
    assert check.ok is True
    assert check.code == schema_guard.CODE_MATCH
    assert check.mode == schema_guard.MODE_PRODUCTION
    assert "s3cret" not in check.detail


def test_production_accepts_a_driver_qualified_postgresql_url():
    """``postgresql+psycopg2://`` names PostgreSQL; it must not block startup.

    Regression (Phase 4 audit): the guard compared the raw scheme, so a
    restored or hand-edited ``.env`` carrying the SQLAlchemy driver suffix
    exited 6 on a perfectly valid database.
    """
    head = schema_guard.expected_head()[0]
    seen: list[str] = []

    def _connect(url, **_kwargs):
        seen.append(url)
        return _FakeConn([(head,)])

    check = schema_guard.check_schema(
        "postgresql+psycopg2://app:s3cret@127.0.0.1:5432/supermarket_pro",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect,
    )
    assert check.ok is True, check.detail
    assert check.code == schema_guard.CODE_MATCH
    # The driver only understands the libpq spelling.
    assert seen and seen[0].startswith("postgresql://"), seen
    assert "+" not in seen[0].split("://", 1)[0]


def test_driver_qualified_sqlite_is_still_refused_in_production():
    check = schema_guard.check_schema(
        "sqlite+aiosqlite:///C:/data/db.sqlite3",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect_failing("must not be called"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND


def test_production_refuses_sqlite():
    check = schema_guard.check_schema(
        "sqlite:///C:/data/db.sqlite3",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect_failing("must not be called"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND
    assert "sqlite" in check.detail


def test_production_refuses_mysql():
    check = schema_guard.check_schema(
        "mysql+pymysql://root:hunter2@127.0.0.1:3306/shop",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect_failing("must not be called"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND
    assert "hunter2" not in check.detail


def test_production_refuses_an_empty_url():
    for value in ("", "   "):
        check = schema_guard.check_schema(value, mode=schema_guard.MODE_PRODUCTION)
        assert check.ok is False
        assert check.code == schema_guard.CODE_MALFORMED_URL


def test_production_refuses_a_malformed_url():
    check = schema_guard.check_schema(
        "127.0.0.1:5432/supermarket_pro", mode=schema_guard.MODE_PRODUCTION
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_MALFORMED_URL


def test_production_refuses_unreachable_postgres():
    check = schema_guard.check_schema(
        "postgresql://app:pw@127.0.0.1:5432/supermarket_pro",
        mode=schema_guard.MODE_PRODUCTION,
        connect=_connect_failing("connection refused"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNREACHABLE


def test_test_mode_still_refuses_mysql():
    check = schema_guard.check_schema(
        "mysql://u:p@127.0.0.1:3306/db",
        mode=schema_guard.MODE_TEST,
        connect=_connect_failing("must not be called"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND


def test_missing_or_tampered_mode_resolves_to_production():
    for raw in ("", "   ", "developmnet", "rehearsal", "staging", "PROD"):
        mode, note = schema_guard.resolve_mode(raw)
        assert mode == schema_guard.MODE_PRODUCTION, raw
        assert note, raw
    assert schema_guard.resolve_mode("test") == (schema_guard.MODE_TEST, "")
    assert schema_guard.resolve_mode("production") == (
        schema_guard.MODE_PRODUCTION,
        "",
    )


def test_a_tampered_mode_cannot_open_the_guard():
    """A marker or config that claims a permissive mode must not help."""
    check = schema_guard.check_schema(
        "sqlite:///:memory:",
        mode="rehearsal",
        connect=_connect_failing("must not be called"),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND
    assert check.mode == schema_guard.MODE_PRODUCTION
    assert "rehearsal" in check.mode_note


def test_mode_defaults_to_production_when_the_environment_is_unset(monkeypatch):
    monkeypatch.delenv("APP_ENV", raising=False)
    check = schema_guard.check_schema(
        "sqlite:///:memory:", connect=_connect_failing("must not be called")
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_UNSUPPORTED_BACKEND
    assert check.mode == schema_guard.MODE_PRODUCTION


def test_multiple_heads_fail_closed(tmp_path):
    chain = _chain(tmp_path, {"aaaa": None, "bbbb": None})
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        script_dir=chain,
        connect=_connect_returning([("aaaa",)]),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_MULTIPLE_HEADS
    assert "aaaa" in check.detail and "bbbb" in check.detail


def test_unreadable_chain_fails_closed(tmp_path):
    check = schema_guard.check_schema(
        "postgresql://u:p@127.0.0.1:5432/db",
        script_dir=tmp_path / "does-not-exist",
        connect=_connect_returning([("aaaa",)]),
    )
    assert check.ok is False
    assert check.code == schema_guard.CODE_CHAIN_UNREADABLE


# ── the launcher integration ────────────────────────────────────────────


def test_launcher_checks_the_schema_before_serving_and_never_migrates():
    source = Path(schema_guard.BACKEND_ROOT, "run_production.py").read_text(
        encoding="utf-8"
    )
    guard = source.rindex("from app.core.schema_guard import")
    assert "check_schema" in source[guard:guard + 120]
    assert source.index("EXIT_SCHEMA_MISMATCH") < guard
    # the actual serve call is the LAST mention of uvicorn.run
    serving = source.rindex("uvicorn.run") if "uvicorn.run" in source else None
    assert serving is None or guard < serving
    assert guard < source.index("_harden_config_acls(data_dir)")
    # never migrate / downgrade / stamp from the runtime path
    lowered = source.lower()
    for forbidden in ("alembic upgrade", "alembic downgrade", "alembic stamp"):
        assert forbidden not in lowered
    assert "run_migrations(" not in source
