"""Phase 4 — independent business-data fingerprint, before vs after.

Reads ONLY counts, an order-independent digest of primary keys and the sums
of numeric columns.  It never trusts Alembic: if a migration changed a row,
a sum, or dropped and re-created rows, the fingerprint changes.

Usage::

    python installer/tests/phase4_integrity.py --database klickpos_p4_old \
        --output before.json
    python installer/tests/phase4_integrity.py --database klickpos_p4_old \
        --output after.json --compare before.json
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

PSQL = Path(r"C:\Program Files\PostgreSQL\18\bin\psql.exe")
NUMERIC = (
    "numeric", "integer", "bigint", "smallint", "double precision", "real",
)


def psql(sql: str, dbname: str, password: str) -> str:
    env = {**os.environ, "PGPASSWORD": password}
    done = subprocess.run(
        [str(PSQL), "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1",
         "-h", "127.0.0.1", "-p", "15432", "-U", "postgres", "-d", dbname, "-f", "-"],
        env=env, input=sql, capture_output=True, text=True, encoding="utf-8",
        errors="replace",
    )
    if done.returncode != 0:
        raise SystemExit(f"psql failed: {done.stderr.strip()[:800]}")
    return done.stdout.strip()


def snapshot(dbname: str, password: str) -> dict:
    tables = [
        line for line in psql(
            "SELECT table_name FROM information_schema.tables "
            "WHERE table_schema='public' AND table_type='BASE TABLE' "
            "ORDER BY table_name;",
            dbname, password,
        ).splitlines() if line
    ]
    result: dict[str, dict] = {}
    for table in tables:
        if table == "alembic_version":
            continue
        columns = [
            line.split("|") for line in psql(
                "SELECT column_name, data_type FROM information_schema.columns "
                f"WHERE table_schema='public' AND table_name='{table}' "
                "ORDER BY ordinal_position;",
                dbname, password,
            ).splitlines() if line
        ]
        names = [c[0] for c in columns]
        entry: dict = {"count": int(psql(f'SELECT count(*) FROM "{table}";',
                                        dbname, password) or 0)}
        if "id" in names:
            entry["id_md5"] = psql(
                f'SELECT md5(coalesce(string_agg(id::text, \',\' ORDER BY id::text), \'\')) '
                f'FROM "{table}";', dbname, password) or ""
        sums = {}
        for name, kind in columns:
            if kind in NUMERIC and name not in ("id",):
                value = psql(f'SELECT coalesce(sum("{name}"), 0)::text FROM "{table}";',
                             dbname, password)
                sums[name] = value or "0"
        entry["sums"] = sums
        result[table] = entry
    return result


def compare(before: dict, after: dict) -> tuple[list[str], list[str], list[str]]:
    """(changes, missing_tables, new_tables)."""
    changes: list[str] = []
    for table, old in before.items():
        new = after.get(table)
        if new is None:
            changes.append(f"{table}: table disappeared")
            continue
        if new["count"] != old["count"]:
            changes.append(f"{table}: count {old['count']} -> {new['count']}")
        if old.get("id_md5") and new.get("id_md5") != old.get("id_md5"):
            changes.append(f"{table}: primary-key set changed")
        for name, value in old.get("sums", {}).items():
            if new.get("sums", {}).get(name) != value:
                changes.append(
                    f"{table}.{name}: sum {value} -> {new.get('sums', {}).get(name)}"
                )
    missing = [t for t in before if t not in after]
    new_tables = [t for t in after if t not in before]
    return changes, missing, new_tables


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--database", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--compare")
    parser.add_argument("--password-file", default=r"D:\R5Isolation\pg\superuser_password.txt")
    args = parser.parse_args()

    password = Path(args.password_file).read_text(encoding="utf-8").strip()
    current = snapshot(args.database, password)
    Path(args.output).write_text(json.dumps(current, indent=2, sort_keys=True), encoding="utf-8")
    print(json.dumps({"database": args.database, "tables": len(current),
                      "output": args.output}, indent=2))

    if not args.compare:
        return 0
    before = json.loads(Path(args.compare).read_text(encoding="utf-8"))
    changes, missing, new_tables = compare(before, current)
    report = {"changes": changes, "missing_tables": missing,
              "new_tables": new_tables}
    print(json.dumps(report, indent=2))
    return 0 if not changes and not missing else 1


if __name__ == "__main__":
    sys.exit(main())
