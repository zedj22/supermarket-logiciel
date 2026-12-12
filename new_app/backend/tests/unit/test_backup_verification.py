"""Phase 3A — a pre-migration dump counts only after a real restore.

These tests inject every command result, so they run without PostgreSQL.
The live restore is exercised separately against the isolated scratch
cluster (``installer/tests/phase3_backup_live.py``).
"""

from __future__ import annotations

import hashlib
import subprocess
import sys
from pathlib import Path

import pytest

INSTALLER_DIR = Path(__file__).resolve().parents[4] / "installer"
if str(INSTALLER_DIR) not in sys.path:
    sys.path.insert(0, str(INSTALLER_DIR))

import installer_provision as ip  # noqa: E402


def _completed(rc=0, stdout="", stderr=""):
    return subprocess.CompletedProcess(args=[], returncode=rc, stdout=stdout, stderr=stderr)


def _dump(tmp_path: Path, text="-- dump\nCREATE TABLE t (id int);\n") -> Path:
    path = tmp_path / "pre_migrate_20261211_150000.sql"
    path.write_text(text, encoding="utf-8")
    return path


def _psql(tmp_path: Path) -> Path:
    path = tmp_path / "psql.exe"
    path.write_bytes(b"fake")
    return path


@pytest.fixture(autouse=True)
def _no_real_process(monkeypatch):
    """No test may spawn psql for a restore (the fake replaces it)."""

    def fail(*_a, **_kw):  # pragma: no cover - a call here is a test bug
        raise AssertionError("a real psql was started in a unit test")

    monkeypatch.setattr(ip, "_psql_run", fail)


def _verify(tmp_path, monkeypatch, *, dump, psql=None, run=None):
    if run is not None:
        monkeypatch.setattr(ip, "_psql_run", run)
    return ip._verify_backup(
        backup_file=str(dump),
        psql=psql if psql is not None else _psql(tmp_path),
        host="127.0.0.1",
        port=15432,
        user="postgres",
        password="secret",
        dbname="supermarket_pro",
        server_version="18.6",
    )


def test_sha256_matches_hashlib(tmp_path):
    path = _dump(tmp_path)
    assert ip._file_sha256(path) == hashlib.sha256(path.read_bytes()).hexdigest()


def test_missing_backup_fails(tmp_path, monkeypatch):
    result = _verify(tmp_path, monkeypatch, dump=tmp_path / "nope.sql")
    assert result["verification"] == "failed"
    assert "does not exist" in result["detail"]
    assert result["sha256"] == ""


def test_empty_backup_fails(tmp_path, monkeypatch):
    dump = tmp_path / "empty.sql"
    dump.write_bytes(b"")
    result = _verify(tmp_path, monkeypatch, dump=dump)
    assert result["verification"] == "failed"
    assert "empty" in result["detail"]
    assert result["bytes"] == 0


def test_missing_restore_executable_fails(tmp_path, monkeypatch):
    result = _verify(
        tmp_path, monkeypatch, dump=_dump(tmp_path), psql=tmp_path / "missing-psql.exe"
    )
    assert result["verification"] == "failed"
    assert "restore executable" in result["detail"]


def test_corrupt_backup_fails_on_restore(tmp_path, monkeypatch):
    dump = _dump(tmp_path, text="this is not a pg dump\n\x00\x01garbage\n")

    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        if "CREATE DATABASE" in " ".join(args):
            return _completed(0)
        if "-f" in args:
            return _completed(3, stderr="psql: error: invalid command \\g")
        return _completed(0, stdout="0")

    result = _verify(tmp_path, monkeypatch, dump=dump, run=run)
    assert result["verification"] == "failed"
    assert result["status_code"] == "restore_failed"
    assert "restore into the temporary database" in result["detail"]
    assert result["scratch_dropped"] is False
    # Phase 3.1: the scratch database is kept as evidence, and named.
    assert result["scratch_kept"] is True
    assert ip._is_scratch_name(result["scratch_database"])


def test_restore_without_tables_fails(tmp_path, monkeypatch):
    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        if "CREATE DATABASE" in " ".join(args):
            return _completed(0)
        if "-f" in args:
            return _completed(0)
        return _completed(0, stdout="0")

    result = _verify(tmp_path, monkeypatch, dump=_dump(tmp_path), run=run)
    assert result["verification"] == "failed"
    assert "no tables" in result["detail"]


def test_cannot_create_scratch_database_fails(tmp_path, monkeypatch):
    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        return _completed(1, stderr="permission denied to create database")

    result = _verify(tmp_path, monkeypatch, dump=_dump(tmp_path), run=run)
    assert result["verification"] == "failed"
    assert result["status_code"] == "scratch_create_failed"
    assert "temporary restore database" in result["detail"]


def test_verified_backup_is_dropped_and_reported(tmp_path, monkeypatch):
    calls: list[str] = []

    def run(psql, *, dbname, args, **_kw):
        joined = " ".join(args)
        calls.append(joined)
        if "CREATE DATABASE" in joined:
            return _completed(0)
        if "-f" in args:
            return _completed(0)
        if "DROP DATABASE" in joined:
            return _completed(0)
        if "information_schema.tables" in joined:
            return _completed(0, stdout="42\n")
        if "alembic_version" in joined and "count" in joined:
            return _completed(0, stdout="1\n")
        if "alembic_version" in joined:
            return _completed(0, stdout="f3c9a1d7e5b2\n")
        return _completed(0, stdout="1\n")

    result = _verify(tmp_path, monkeypatch, dump=_dump(tmp_path), run=run)
    assert result["verification"] == "restored"
    assert result["scratch_dropped"] is True
    assert result["restored_tables"] == 42
    assert result["restored_revision"] == "f3c9a1d7e5b2"
    assert result["source_database"] == "supermarket_pro@127.0.0.1:15432"
    assert result["server_version"] == "18.6"
    assert result["sha256"] and result["bytes"] > 0
    assert any("DROP DATABASE" in c for c in calls)
    # the original dump is never touched
    assert Path(result["path"]).is_file()


def test_failed_drop_keeps_the_scratch_database_for_a_retry(tmp_path, monkeypatch):
    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "CREATE DATABASE" in joined or "-f" in args:
            return _completed(0)
        if "DROP DATABASE" in joined:
            return _completed(1, stderr="database is being accessed by other users")
        if "information_schema.tables" in joined:
            return _completed(0, stdout="5\n")
        if "alembic_version" in joined and "count" in joined:
            return _completed(0, stdout="1\n")
        if "alembic_version" in joined:
            return _completed(0, stdout="head\n")
        return _completed(0, stdout="1\n")

    result = _verify(tmp_path, monkeypatch, dump=_dump(tmp_path), run=run)
    # The BACKUP is verified even when the scratch database cannot be
    # dropped: the leftover is named, kept and retried on the next run.
    assert result["verification"] == "restored"
    assert result["status_code"] == "ok"
    assert result["scratch_dropped"] is False
    assert result["scratch_kept"] is True
    assert "could not be dropped" in result["detail"]
    assert "could not be dropped" in result["drop_error"]


def test_pg_dump_failure_raises(tmp_path):
    with pytest.raises(SystemExit) as exc:
        ip._run_backup(
            pg_dump=tmp_path / "no" / "pg_dump.exe",
            host="127.0.0.1",
            port=15432,
            user="postgres",
            password="x",
            dbname="supermarket_pro",
            backup_dir=str(tmp_path / "backups"),
        )
    assert "pg_dump" in str(exc.value)


def test_missing_pg_dump_path_raises(tmp_path):
    """A missing executable becomes a clear SystemExit, not a traceback."""
    with pytest.raises(SystemExit) as exc:
        ip._run_backup(
            pg_dump=tmp_path / "no" / "pg_dump.exe",
            host="127.0.0.1",
            port=1,
            user="postgres",
            password="x",
            dbname="db",
            backup_dir=str(tmp_path / "backups"),
        )
    assert "could not be started" in str(exc.value)


def test_verification_failure_blocks_the_migration():
    source = Path(ip.__file__).read_text(encoding="utf-8")
    verify = source.index("verification = _verify_backup(")
    block = source.index('if verification["verification"] != "restored":', verify)
    fail = source.index("return _fail(", block)
    provision = source.index("provision_database(", fail)
    assert verify < block < fail < provision
    assert "extra={\"backup\": verification}" in source[block:provision]


def test_report_records_the_backup_and_verification():
    source = Path(ip.__file__).read_text(encoding="utf-8")
    assert 'payload["backup"] = verification' in source
    assert 'payload["backup_file"] = backup_file' in source
    for key in (
        "sha256",
        "bytes",
        "source_database",
        "server_version",
        "verified_at",
        "verification",
        "status_code",
        "scratch_database",
        "scratch_kept",
        "restored_tables",
    ):
        assert f'"{key}"' in source
