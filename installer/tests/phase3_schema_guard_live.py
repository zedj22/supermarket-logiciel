"""Phase 3B live test: the read-only schema guard with a real PostgreSQL.

Every database it creates is a scratch database (``klickpos_guard_*``) on the
isolated rehearsal cluster (port 15432).  It never touches the rehearsal
``supermarket_pro`` database, the development server or any customer data.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND = ROOT / "new_app" / "backend"
sys.path.insert(0, str(BACKEND))

RESULTS: list[tuple[bool, str]] = []


def check(ok: bool, message: str) -> None:
    RESULTS.append((bool(ok), message))
    print(("    PASS  " if ok else "    FAIL  ") + message, flush=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--isolation-root", default=r"D:\R5Isolation")
    args = parser.parse_args()
    root = Path(args.isolation_root)
    bin_dir = root / "pg" / "pgsql" / "bin"
    password = (root / "pg" / "superuser_password.txt").read_text(encoding="utf-8").strip()
    port = 15432
    env = {**os.environ, "PGPASSWORD": password}

    from app.core.schema_guard import check_schema, expected_head

    def psql(dbname: str, sql: str) -> str:
        proc = subprocess.run(
            [str(bin_dir / "psql.exe"), "-X", "-q", "-t", "-A", "-h", "127.0.0.1",
             "-p", str(port), "-U", "postgres", "-d", dbname, "-c", sql],
            env=env, capture_output=True, text=True, check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(proc.stderr.strip() or proc.stdout.strip())
        return proc.stdout.strip()

    head = expected_head()[0]
    print(f"Phase 3B live schema guard (shipped head {head})", flush=True)

    def url(dbname: str) -> str:
        return (
            f"postgresql://postgres:{password}@127.0.0.1:{port}/{dbname}"
        )

    def drop(dbname: str) -> None:
        psql("postgres", f'DROP DATABASE IF EXISTS "{dbname}"')

    # ── missing alembic_version ──────────────────────────────────────
    empty_db = "klickpos_guard_empty"
    drop(empty_db)
    psql("postgres", f'CREATE DATABASE "{empty_db}"')
    try:
        result = check_schema(url(empty_db))
        check(result.code == "missing_alembic_version", "missing alembic_version -> refused")
        check(result.ok is False, "missing table blocks startup")

        # ── older revision ───────────────────────────────────────────
        psql(empty_db, "CREATE TABLE alembic_version (version_num varchar(32) NOT NULL PRIMARY KEY)")
        psql(empty_db, "INSERT INTO alembic_version VALUES ('b7d1c3e5f9a2')")
        result = check_schema(url(empty_db))
        check(result.ok is False, "older revision is refused")
        check(result.code in ("behind", "unknown"),
              f"older revision code is {result.code}")
        check(result.actual == "b7d1c3e5f9a2", "actual revision is reported")

        # ── exact head ──────────────────────────────────────────────
        psql(empty_db, f"UPDATE alembic_version SET version_num = '{head}'")
        result = check_schema(url(empty_db))
        check(result.ok is True and result.code == "match", "exact head is allowed")

        # ── unknown revision ────────────────────────────────────────
        psql(empty_db, "UPDATE alembic_version SET version_num = 'deadbeefcafe'")
        result = check_schema(url(empty_db))
        check(result.ok is False and result.code == "unknown",
              "unknown revision is refused")
    finally:
        drop(empty_db)
    check(
        "klickpos_guard_empty"
        not in psql("postgres", "SELECT datname FROM pg_database"),
        "scratch database removed",
    )

    # ── connection failure ──────────────────────────────────────────
    result = check_schema(
        f"postgresql://postgres:{password}@127.0.0.1:15999/nope"
    )
    check(result.ok is False and result.code == "database_unreachable",
          "unreachable database is refused")

    # ── the launcher refuses to serve on a stale schema ─────────────
    stale_db = "klickpos_guard_launcher"
    drop(stale_db)
    psql("postgres", f'CREATE DATABASE "{stale_db}"')
    try:
        psql(stale_db, "CREATE TABLE alembic_version (version_num varchar(32) NOT NULL PRIMARY KEY)")
        psql(stale_db, "INSERT INTO alembic_version VALUES ('b7d1c3e5f9a2')")
        venv_python = root / "app" / "backend" / ".venv" / "Scripts" / "python.exe"
        check(venv_python.is_file(), "installed venv python found")
        launcher_env = {
            **os.environ,
            "DATA_DIR": str(root / "data"),
            "DATABASE_URL": url(stale_db),
            "PORT": "18999",
            "HOST": "127.0.0.1",
        }
        for key in ("LICENSE_TRUST_PROFILE",):
            launcher_env.pop(key, None)
        proc = subprocess.run(
            [str(venv_python), "run_production.py"],
            cwd=str(root / "app" / "backend"),
            env=launcher_env,
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        stderr = (proc.stderr or "") + (proc.stdout or "")
        check(proc.returncode == 6, f"launcher exits 6 on a stale schema (got {proc.returncode})")
        check("not in the shipped migration chain" in stderr
              or "needs" in stderr or "schema" in stderr.lower(),
              "launcher prints a schema diagnostic")
        check(password not in stderr, "no password in the launcher output")
        time.sleep(1)
        import socket
        with socket.socket() as sock:
            sock.settimeout(2)
            listening = sock.connect_ex(("127.0.0.1", 18999)) == 0
        check(not listening, "launcher did not start serving")
    finally:
        drop(stale_db)

    failed = [message for ok, message in RESULTS if not ok]
    print(f"\n  {len(RESULTS) - len(failed)} passed, {len(failed)} failed")
    print("  PHASE3_SCHEMA_GUARD_LIVE_OK" if not failed else "  PHASE3_SCHEMA_GUARD_LIVE_FAILED")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
