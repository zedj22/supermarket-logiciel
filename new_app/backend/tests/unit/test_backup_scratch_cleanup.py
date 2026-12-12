"""Phase 3.1B — temporary restore database lifecycle.

Covers the safe cleanup mechanism, its retry after an interrupted or failed
drop, the disk-space preflight and the evidence kept on failure.  Every
command is injected, so no PostgreSQL is needed.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

INSTALLER_DIR = Path(__file__).resolve().parents[4] / "installer"
if str(INSTALLER_DIR) not in sys.path:
    sys.path.insert(0, str(INSTALLER_DIR))

import installer_provision as ip  # noqa: E402


def _completed(rc=0, stdout="", stderr=""):
    return subprocess.CompletedProcess(
        args=[], returncode=rc, stdout=stdout, stderr=stderr
    )


def _dump(tmp_path: Path) -> Path:
    path = tmp_path / "pre_migrate_20261211_150000.sql"
    path.write_text("-- dump\nCREATE TABLE t (id int);\n", encoding="utf-8")
    return path


def _psql(tmp_path: Path) -> Path:
    path = tmp_path / "psql.exe"
    path.write_bytes(b"fake")
    return path


# ── naming: only generated names are ever a target ──────────────────────


def test_generated_names_match_the_scratch_pattern():
    for dbname in ("supermarket_pro", "shop-1", "A.B"):
        name = ip._scratch_name(dbname)
        assert ip._is_scratch_name(name), name
        assert len(name) <= 63
        assert name.startswith(ip.SCRATCH_DB_PREFIX)


def test_first_phase3_names_are_recognised_as_scratch_leftovers():
    """A name written by the first Phase 3 build is still ours to remove."""
    assert ip._is_scratch_name("klickpos_backup_verify_supermarket_pro_153512")
    # ... but a real database is not, even with a numeric suffix.
    assert not ip._is_scratch_name("supermarket_pro_153512")


def test_real_databases_are_never_scratch_names():
    for name in (
        "supermarket_pro",
        "postgres",
        "template1",
        "klickpos_backup_verify_",           # no suffix
        "klickpos_backup_verify_supermarket_pro",  # no timestamp
        "klickpos_backup_verify_x_2026",     # incomplete stamp
        "klickpos_backup_verify_x_20261211_150000_extra",
        "Klickpos_backup_verify_x_20261211_150000",
        "",
    ):
        assert not ip._is_scratch_name(name), name


def test_drop_refuses_a_real_database(tmp_path, monkeypatch):
    calls: list[list[str]] = []

    def run(psql, *, args, **_kw):  # noqa: ARG001
        calls.append(list(args))
        return _completed(0)

    monkeypatch.setattr(ip, "_psql_run", run)
    detail = ip._drop_scratch(
        _psql(tmp_path),
        host="127.0.0.1",
        port=15432,
        user="postgres",
        password="p",
        name="supermarket_pro",
    )
    assert "refusing to drop" in detail
    assert calls == []  # nothing reached the server


# ── cleanup: only leftovers, never a live run ───────────────────────────


def test_cleanup_drops_only_verification_uploads(tmp_path, monkeypatch):
    names = [
        ip._scratch_name("supermarket_pro"),
        "supermarket_pro",
        "postgres",
    ]
    dropped: list[str] = []

    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "pg_database" in joined:
            return _completed(0, stdout="\n".join(names) + "\n")
        if "pg_stat_activity" in joined:
            return _completed(0, stdout="\n")
        if "DROP DATABASE" in joined:
            dropped.append(joined)
            return _completed(0)
        return _completed(0, stdout="")

    monkeypatch.setattr(ip, "_psql_run", run)
    result = ip.cleanup_scratch_databases(
        _psql(tmp_path), host="127.0.0.1", port=15432, user="postgres",
        password="p",
    )
    assert result["removed"] == [names[0]]
    assert len(dropped) == 1 and names[0] in dropped[0]
    assert not result["failed"]
    # The real databases were reported as skipped, never dropped.
    skipped = " ".join(result["skipped"])
    assert "supermarket_pro" in skipped and "postgres" in skipped


def test_cleanup_keeps_the_database_of_this_run(tmp_path, monkeypatch):
    current = ip._scratch_name("supermarket_pro")

    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "pg_database" in joined:
            return _completed(0, stdout=current + "\n")
        if "pg_stat_activity" in joined:
            return _completed(0, stdout="\n")
        if "DROP DATABASE" in joined:
            raise AssertionError("this run's database must not be dropped")
        return _completed(0, stdout="")

    monkeypatch.setattr(ip, "_psql_run", run)
    result = ip.cleanup_scratch_databases(
        _psql(tmp_path), host="127.0.0.1", port=15432, user="postgres",
        password="p", keep=current,
    )
    assert result["removed"] == []
    assert any("this run" in item for item in result["skipped"])


def test_cleanup_skips_a_database_in_use(tmp_path, monkeypatch):
    busy = ip._scratch_name("supermarket_pro")

    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "pg_database" in joined:
            return _completed(0, stdout=busy + "\n")
        if "pg_stat_activity" in joined:
            return _completed(0, stdout=busy + "\n")
        if "DROP DATABASE" in joined:
            raise AssertionError("a database in use must be skipped")
        return _completed(0, stdout="")

    monkeypatch.setattr(ip, "_psql_run", run)
    result = ip.cleanup_scratch_databases(
        _psql(tmp_path), host="127.0.0.1", port=15432, user="postgres",
        password="p",
    )
    assert result["removed"] == []
    assert any("in use" in item for item in result["skipped"])


def test_failed_cleanup_is_reported_and_the_next_run_removes_it(
    tmp_path, monkeypatch
):
    """Interruption: the drop fails, the next run retries and succeeds."""
    leftover = ip._scratch_name("supermarket_pro")
    attempts: list[int] = []

    def failing(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "pg_database" in joined:
            return _completed(0, stdout=leftover + "\n")
        if "pg_stat_activity" in joined:
            return _completed(0, stdout="\n")
        if "DROP DATABASE" in joined:
            attempts.append(1)
            return _completed(1, stderr="terminating connection failed")
        return _completed(0, stdout="")

    monkeypatch.setattr(ip, "_psql_run", failing)
    first = ip.cleanup_scratch_databases(
        _psql(tmp_path), host="127.0.0.1", port=15432, user="postgres",
        password="p",
    )
    assert first["removed"] == []
    assert first["failed"]
    assert len(attempts) > 1  # the drop itself was retried

    def succeeding(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "pg_database" in joined:
            return _completed(0, stdout=leftover + "\n")
        if "pg_stat_activity" in joined:
            return _completed(0, stdout="\n")
        return _completed(0)

    monkeypatch.setattr(ip, "_psql_run", succeeding)
    second = ip.cleanup_scratch_databases(
        _psql(tmp_path), host="127.0.0.1", port=15432, user="postgres",
        password="p",
    )
    assert second["removed"] == [leftover]
    assert second["failed"] == []


# ── disk space ──────────────────────────────────────────────────────────


def test_estimate_and_detection():
    assert ip._estimated_scratch_bytes(1_000_000) > 2_000_000
    for text in (
        "could not extend file: No space left on device",
        "ERROR: insufficient disk space",
        "The disk is full",
    ):
        assert ip._looks_like_disk_full(text), text
    assert not ip._looks_like_disk_full("permission denied to create database")


def _verify(tmp_path, monkeypatch, run):
    monkeypatch.setattr(ip, "_psql_run", run)
    return ip._verify_backup(
        backup_file=str(_dump(tmp_path)),
        psql=_psql(tmp_path),
        host="127.0.0.1",
        port=15432,
        user="postgres",
        password="secret",
        dbname="supermarket_pro",
        server_version="18.6",
    )


def test_no_room_on_the_server_volume_stops_before_creating(tmp_path, monkeypatch):
    def run(*_a, **_kw):  # pragma: no cover - must not be reached
        raise AssertionError("no command may run when the disk is too small")

    monkeypatch.setattr(ip, "cleanup_scratch_databases", lambda *a, **k: {
        "removed": [], "failed": [], "skipped": []
    })
    monkeypatch.setattr(ip, "_server_data_dir", lambda *a, **k: str(tmp_path))
    monkeypatch.setattr(ip, "_free_bytes", lambda _p: 1024)
    result = _verify(tmp_path, monkeypatch, run)
    assert result["verification"] == "failed"
    assert result["status_code"] == "insufficient_disk_space"
    assert "not enough disk space" in result["detail"]
    assert result["scratch_database"] == ""  # nothing was created
    assert Path(result["path"]).is_file()  # the backup is untouched


def test_disk_full_during_create_is_reported_clearly(tmp_path, monkeypatch):
    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        if "CREATE DATABASE" in joined:
            return _completed(
                1, stderr="ERROR: could not extend file: No space left on device"
            )
        return _completed(0, stdout="")

    monkeypatch.setattr(ip, "cleanup_scratch_databases", lambda *a, **k: {
        "removed": [], "failed": [], "skipped": []
    })
    monkeypatch.setattr(ip, "_server_data_dir", lambda *a, **k: "")
    result = _verify(tmp_path, monkeypatch, run)
    assert result["status_code"] == "insufficient_disk_space"
    assert "not enough disk space" in result["detail"]


def test_cleanup_runs_first_and_is_recorded(tmp_path, monkeypatch):
    seen: list[str] = []

    def cleanup(*_a, **_kw):
        seen.append("cleanup")
        return {"removed": ["klickpos_backup_verify_old_20260101_000000"],
                "failed": [], "skipped": []}

    def run(psql, *, dbname, args, **_kw):  # noqa: ARG001
        joined = " ".join(args)
        seen.append(joined)
        if "CREATE DATABASE" in joined or "-f" in args:
            return _completed(0)
        if "information_schema.tables" in joined:
            return _completed(0, stdout="7\n")
        if "alembic_version" in joined and "count" in joined:
            return _completed(0, stdout="1\n")
        if "alembic_version" in joined:
            return _completed(0, stdout="head\n")
        return _completed(0, stdout="1\n")

    monkeypatch.setattr(ip, "cleanup_scratch_databases", cleanup)
    monkeypatch.setattr(ip, "_server_data_dir", lambda *a, **k: "")
    result = _verify(tmp_path, monkeypatch, run)
    assert seen[0] == "cleanup"
    assert result["scratch_cleanup"]["removed"]
    assert result["verification"] == "restored"
    assert result["status_code"] == "ok"
