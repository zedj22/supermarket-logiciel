"""Phase 3A live test: create, verify and prove-invalid backups.

Runs ONLY against the isolated rehearsal cluster in ``D:\\R5Isolation``
(port 15432).  It never touches a development or customer database.

Usage:
    python installer/tests/phase3_backup_live.py --isolation-root D:\\R5Isolation
"""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "installer"))

import installer_provision as ip  # noqa: E402

RESULTS: list[tuple[bool, str]] = []


def check(ok: bool, message: str) -> None:
    RESULTS.append((bool(ok), message))
    print(("    PASS  " if ok else "    FAIL  ") + message, flush=True)


def psql_scalar(psql: Path, port: int, password: str, dbname: str, sql: str) -> str:
    env = {"PGPASSWORD": password, "PATH": str(psql.parent)}
    proc = subprocess.run(
        [str(psql), "-X", "-q", "-t", "-A", "-h", "127.0.0.1", "-p", str(port),
         "-U", "postgres", "-d", dbname, "-c", sql],
        env={**__import__("os").environ, **env},
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or proc.stdout.strip())
    return proc.stdout.strip()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--isolation-root", default=r"D:\R5Isolation")
    args = parser.parse_args()

    root = Path(args.isolation_root)
    bin_dir = root / "pg" / "pgsql" / "bin"
    pg_dump = bin_dir / "pg_dump.exe"
    psql = bin_dir / "psql.exe"
    password_file = root / "pg" / "superuser_password.txt"
    port = 15432
    dbname = "supermarket_pro"
    backup_dir = root / "build" / "phase3_backups"
    backup_dir.mkdir(parents=True, exist_ok=True)
    password = password_file.read_text(encoding="utf-8").strip()

    print("Phase 3A live backup verification", flush=True)
    print(f"  cluster   : {root / 'pg' / 'rehearsal-data'}", flush=True)
    print(f"  database  : {dbname} on 127.0.0.1:{port}", flush=True)
    print(f"  pg_dump   : {pg_dump}", flush=True)
    print(f"  target    : {backup_dir}", flush=True)

    # ── 1. real dump + real restore verification ──────────────────────
    dump = Path(
        ip._run_backup(
            pg_dump=pg_dump, host="127.0.0.1", port=port, user="postgres",
            password=password, dbname=dbname, backup_dir=str(backup_dir),
        )
    )
    check(dump.is_file(), f"pg_dump created {dump.name}")
    size = dump.stat().st_size
    check(size > 0, f"backup size is non-zero ({size} bytes)")
    sha_before = hashlib.sha256(dump.read_bytes()).hexdigest()

    source_revision = psql_scalar(psql, port, password, dbname,
                                 "SELECT version_num FROM alembic_version")

    verified = ip._verify_backup(
        backup_file=str(dump), psql=psql, host="127.0.0.1", port=port,
        user="postgres", password=password, dbname=dbname, server_version="18.6",
    )
    print("    verification record: " + json.dumps(verified), flush=True)
    check(verified["verification"] == "restored", "backup restored and verified")
    check(verified["bytes"] == size, "report records the real byte size")
    check(verified["sha256"] == sha_before, "report records the real sha256")
    check(verified["restored_tables"] > 0,
          f"restored database has tables ({verified['restored_tables']})")
    check(verified["restored_revision"] == source_revision,
          f"restored revision {verified['restored_revision']} equals source")
    check(verified["source_database"] == f"{dbname}@127.0.0.1:{port}",
          "report records the source database identity")
    check(verified["scratch_dropped"] is True, "scratch database dropped")
    left = psql_scalar(psql, port, password, "postgres",
                       "SELECT count(*) FROM pg_database "
                       "WHERE datname LIKE 'klickpos_backup_verify_%'")
    check(left == "0", "no scratch database left behind")
    check(hashlib.sha256(dump.read_bytes()).hexdigest() == sha_before,
          "original backup unchanged (sha256)")
    check(source_revision == "f3c9a1d7e5b2", f"source revision {source_revision}")

    # ── 2. empty backup ───────────────────────────────────────────────
    empty = backup_dir / "phase3_empty.sql"
    empty.write_bytes(b"")
    result = ip._verify_backup(
        backup_file=str(empty), psql=psql, host="127.0.0.1", port=port,
        user="postgres", password=password, dbname=dbname,
    )
    check(result["verification"] == "failed" and "empty" in result["detail"],
          "empty backup is refused")

    # ── 3. corrupt backup ─────────────────────────────────────────────
    corrupt = backup_dir / "phase3_corrupt.sql"
    corrupt.write_bytes(b"\x00\x01 not a PostgreSQL dump \xff\xfe\n")
    result = ip._verify_backup(
        backup_file=str(corrupt), psql=psql, host="127.0.0.1", port=port,
        user="postgres", password=password, dbname=dbname,
    )
    check(result["verification"] == "failed",
          "corrupt backup is refused (" + result["detail"][:80] + ")")
    check(result["scratch_dropped"] is False,
          "scratch database is kept for a failed verification")

    # ── 4. truncated real backup (failed restore) ─────────────────────
    truncated = backup_dir / "phase3_truncated.sql"
    data = dump.read_bytes()
    truncated.write_bytes(data[: max(1, len(data) // 3)])
    result = ip._verify_backup(
        backup_file=str(truncated), psql=psql, host="127.0.0.1", port=port,
        user="postgres", password=password, dbname=dbname,
    )
    check(result["verification"] == "failed",
          "truncated backup fails the restore")

    # ── 5. missing restore executable ─────────────────────────────────
    result = ip._verify_backup(
        backup_file=str(dump), psql=backup_dir / "no-psql.exe",
        host="127.0.0.1", port=port, user="postgres", password=password,
        dbname=dbname,
    )
    check(result["verification"] == "failed"
          and "restore executable" in result["detail"],
          "missing psql (restore executable) is refused")

    # ── 6. missing pg_dump ────────────────────────────────────────────
    try:
        ip._run_backup(
            pg_dump=bin_dir / "no-pg_dump.exe", host="127.0.0.1", port=port,
            user="postgres", password=password, dbname=dbname,
            backup_dir=str(backup_dir),
        )
        check(False, "missing pg_dump should stop the backup")
    except SystemExit as exc:
        check("pg_dump" in str(exc), f"missing pg_dump stops the backup ({exc})")

    # ── 7. clean up ONLY the scratch databases this test created ──────
    for name in psql_scalar(
        psql, port, password, "postgres",
        "SELECT datname FROM pg_database "
        "WHERE datname LIKE 'klickpos_backup_verify_%'",
    ).splitlines():
        name = name.strip()
        if name:
            psql_scalar(psql, port, password, "postgres",
                        f'DROP DATABASE IF EXISTS "{name}"')
    left = psql_scalar(psql, port, password, "postgres",
                       "SELECT count(*) FROM pg_database "
                       "WHERE datname LIKE 'klickpos_backup_verify_%'")
    check(left == "0", "all scratch databases removed at the end")

    failed = [message for ok, message in RESULTS if not ok]
    print(f"\n  {len(RESULTS) - len(failed)} passed, {len(failed)} failed")
    print("  PHASE3_BACKUP_LIVE_OK" if not failed else "  PHASE3_BACKUP_LIVE_FAILED")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
