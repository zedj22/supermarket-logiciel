"""Phase 4 — build a disposable customer-like upgrade fixture.

Creates an isolated database on the rehearsal cluster, migrates it to an
older Alembic revision, and fills it with deterministic synthetic business
data.  Nothing here touches a real installation: the database name is
always ``klickpos_p4_*`` and the cluster is the isolated one.

Usage::

    python installer/tests/phase4_fixture.py --tag old --revision b7d1c3e5f9a2
    python installer/tests/phase4_fixture.py --tag large --revision b7d1c3e5f9a2 --scale large
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND = ROOT / "new_app" / "backend"
PSQL = Path(r"C:\Program Files\PostgreSQL\18\bin\psql.exe")


#: The role a real installer creates and the backend uses at runtime.
APP_USER = "app_user"
APP_PASSWORD = "P4FixturePassw0rd-2026"


def _env(dbname: str, password: str, owner: str, owner_password: str) -> dict[str, str]:
    env = {**os.environ}
    env.update(
        {
            "APP_ENV": "development",
            "APP_SECRET_KEY": "p4" * 24,
            "JWT_SECRET_KEY": "p4j" * 16,
            "DATABASE_URL": (
                f"postgresql+psycopg2://{owner}:{owner_password}@127.0.0.1:15432/{dbname}"
            ),
            "PYTHONPATH": str(BACKEND),
        }
    )
    return env


ACTIVE_USER = "postgres"


def psql(sql: str, dbname: str = "postgres", password: str = "") -> str:
    secret = password if ACTIVE_USER == "postgres" else APP_PASSWORD
    env = {**os.environ, "PGPASSWORD": secret}
    # The SQL goes through stdin: a Windows command line is capped at about
    # 32 KB, and a bulk INSERT of a few hundred rows is larger than that.
    done = subprocess.run(
        [str(PSQL), "-X", "-q", "-t", "-A", "-v", "ON_ERROR_STOP=1",
         "-h", "127.0.0.1", "-p", "15432", "-U", ACTIVE_USER, "-d", dbname,
         "-f", "-"],
        env=env, input=sql, capture_output=True, text=True, encoding="utf-8",
        errors="replace",
    )
    if done.returncode != 0:
        raise SystemExit(f"psql failed ({sql[:60]}): {done.stderr.strip()[:800]}")
    return done.stdout.strip()


def recreate(dbname: str, password: str, owner: str, owner_password: str) -> None:
    psql(
        f"DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '{owner}') "
        f"THEN CREATE ROLE \"{owner}\" LOGIN PASSWORD '{owner_password}'; "
        f"ELSE ALTER ROLE \"{owner}\" LOGIN PASSWORD '{owner_password}'; END IF; END $$;",
        password=password,
    )
    psql(
        f'DROP DATABASE IF EXISTS "{dbname}" WITH (FORCE);', password=password
    )
    # A real install's database is OWNED by the application role: every table
    # and alembic_version included.
    psql(f'CREATE DATABASE "{dbname}" OWNER "{owner}";', password=password)


def migrate(dbname: str, revision: str, password: str, owner: str = APP_USER,
            owner_password: str = APP_PASSWORD) -> None:
    done = subprocess.run(
        [sys.executable, "-m", "alembic", "-c", "alembic.ini", "upgrade", revision],
        cwd=str(BACKEND), env=_env(dbname, password, owner, owner_password),
        capture_output=True, text=True, encoding="utf-8", errors="replace",
    )
    if done.returncode != 0:
        raise SystemExit(
            f"alembic upgrade {revision} failed:\n{done.stdout[-3000:]}\n{done.stderr[-3000:]}"
        )


def columns(dbname: str, table: str, password: str) -> list[dict]:
    rows = psql(
        "SELECT json_agg(row_to_json(c)) FROM ("
        " SELECT column_name, data_type, is_nullable, column_default"
        " FROM information_schema.columns"
        f" WHERE table_schema='public' AND table_name='{table}'"
        " ORDER BY ordinal_position) c;",
        dbname=dbname, password=password,
    )
    return json.loads(rows or "[]")


def insert(dbname: str, table: str, rows: list[dict], password: str) -> None:
    if not rows:
        return
    names = list(rows[0])
    batch_size = 400  # a Windows command line has a hard length limit
    for start in range(0, len(rows), batch_size):
        _insert_batch(dbname, table, names, rows[start : start + batch_size], password)


def _insert_batch(dbname, table, names, rows, password) -> None:
    values = []
    for row in rows:
        cells = []
        for name in names:
            value = row[name]
            if value is None:
                cells.append("NULL")
            elif isinstance(value, bool):
                cells.append("true" if value else "false")
            elif isinstance(value, (int, float)):
                cells.append(str(value))
            else:
                cells.append("'" + str(value).replace("'", "''") + "'")
        values.append("(" + ", ".join(cells) + ")")
    psql(
        f'INSERT INTO "{table}" ({", ".join(names)}) VALUES ' + ", ".join(values) + ";",
        dbname=dbname, password=password,
    )


NOW = dt.datetime(2026, 12, 1, 12, 0, 0, tzinfo=dt.timezone.utc)


def _row(table: str, index: int, overrides: dict) -> dict:
    """Fill every NOT NULL column that has no default."""
    row = {}
    for column in columns_cache.get(table, []):
        if column["is_nullable"] == "YES" or column["column_default"]:
            continue
        name = column["column_name"]
        kind = column["data_type"]
        if name in overrides:
            row[name] = overrides[name]
        elif kind == "uuid":
            row[name] = str(uuid.uuid5(uuid.NAMESPACE_URL, f"p4/{table}/{index}"))
        elif kind.startswith("timestamp"):
            row[name] = NOW.isoformat()
        elif kind in ("numeric", "integer", "bigint", "smallint", "double precision"):
            row[name] = 0 if kind != "numeric" else 0
        elif kind == "boolean":
            row[name] = False
        else:
            row[name] = f"p4 {table} {index}"
    row.update({k: v for k, v in overrides.items() if k in row or k in {
        c["column_name"] for c in columns_cache.get(table, [])
    }})
    return row


columns_cache: dict[str, list[dict]] = {}


def seed(dbname: str, password: str, scale: str) -> dict:
    sizes = {
        "small": dict(categories=4, products=20, customers=8, suppliers=4,
                      sales=30, purchases=10, movements=30, ledger=10),
        "large": dict(categories=20, products=2000, customers=800, suppliers=60,
                      sales=4000, purchases=600, movements=6000, ledger=800),
    }[scale]
    for table in ("categories", "products", "customers", "suppliers", "roles",
                  "permissions", "users", "sales", "sale_lines", "sale_payments",
                  "purchases", "purchase_lines", "inventory_movements",
                  "supplier_ledger_entries", "debt_ledger_entries"):
        columns_cache[table] = columns(dbname, table, password)

    cats = []
    for i in range(sizes["categories"]):
        cats.append(_row("categories", i, {"name": f"Category {i}", "id": str(uuid.uuid4())}))
    insert(dbname, "categories", cats, password)

    products = []
    for i in range(sizes["products"]):
        products.append(
            _row(
                "products",
                i,
                {
                    "name": f"Synthetic product {i}",
                    "id": str(uuid.uuid4()),
                    "unit": "piece",
                    "price": 100 + i,
                    "cost": 60 + i,
                    "avg_cost": 60 + i,
                    "quantity": 1000 + i,
                    "low_stock_threshold": 5,
                    "allow_negative_stock": False,
                    "vat_rate": 0,
                    "category_id": cats[i % len(cats)]["id"],
                    "created_at": NOW.isoformat(),
                    "updated_at": NOW.isoformat(),
                },
            )
        )
    insert(dbname, "products", products, password)

    customers = [
        _row("customers", i, {"name": f"Customer {i}", "id": str(uuid.uuid4()),
                              "balance": 250 + i, "created_at": NOW.isoformat(),
                              "updated_at": NOW.isoformat()})
        for i in range(sizes["customers"])
    ]
    insert(dbname, "customers", customers, password)

    suppliers = [
        _row("suppliers", i, {"name": f"Supplier {i}", "id": str(uuid.uuid4()),
                              "balance": 500 + i, "created_at": NOW.isoformat(),
                              "updated_at": NOW.isoformat()})
        for i in range(sizes["suppliers"])
    ]
    insert(dbname, "suppliers", suppliers, password)

    # Sales: one document with two lines and one payment each.
    sales, lines, payments = [], [], []
    for i in range(sizes["sales"]):
        sale_id = str(uuid.uuid4())
        unit_price = 100 + (i % 50)
        quantity = 1 + (i % 3)
        line_total = unit_price * quantity
        total = line_total * 2
        sales.append(_row("sales", i, {
            "id": sale_id, "invoice_number": f"S-{i:06d}", "status": "completed",
            "subtotal": total, "discount": 0, "total": total, "paid": total,
            "change": 0, "payment_method": "cash", "sale_date": NOW.isoformat(),
            "created_at": NOW.isoformat(), "updated_at": NOW.isoformat(),
            "version": 1, "customer_id": customers[i % len(customers)]["id"],
        }))
        for line in range(2):
            product = products[(i * 2 + line) % len(products)]
            lines.append(_row("sale_lines", i * 2 + line, {
                "sale_id": sale_id, "product_id": product["id"],
                "product_name": product["name"], "product_unit": "piece",
                "unit_price": unit_price, "unit_cost": 60 + (i % 40),
                "quantity": quantity, "line_discount": 0, "line_total": line_total,
                "created_at": NOW.isoformat(), "updated_at": NOW.isoformat(),
            }))
        payments.append(_row("sale_payments", i, {
            "sale_id": sale_id, "method": "cash", "amount": total,
            "created_at": NOW.isoformat(), "updated_at": NOW.isoformat(),
        }))
    insert(dbname, "sales", sales, password)
    insert(dbname, "sale_lines", lines, password)
    insert(dbname, "sale_payments", payments, password)

    purchases, purchase_lines = [], []
    for i in range(sizes["purchases"]):
        purchase_id = str(uuid.uuid4())
        quantity = 10 + i
        unit_cost = 50 + i
        line_total = quantity * unit_cost
        purchases.append(_row("purchases", i, {
            "id": purchase_id, "invoice_number": f"P-{i:06d}", "status": "received",
            "subtotal": line_total, "discount": 0, "total": line_total,
            "paid": line_total // 2, "purchase_date": NOW.isoformat(),
            "created_at": NOW.isoformat(), "updated_at": NOW.isoformat(),
            "version": 1, "supplier_id": suppliers[i % len(suppliers)]["id"],
            "registers_payable": True,
        }))
        purchase_lines.append(_row("purchase_lines", i, {
            "purchase_id": purchase_id,
            "product_id": products[i % len(products)]["id"],
            "product_name": products[i % len(products)]["name"],
            "product_unit": "piece", "unit_cost": unit_cost, "quantity": quantity,
            "line_total": line_total, "created_at": NOW.isoformat(),
            "updated_at": NOW.isoformat(), "affects_inventory": True,
        }))
    insert(dbname, "purchases", purchases, password)
    insert(dbname, "purchase_lines", purchase_lines, password)

    movements = [
        _row("inventory_movements", i, {
            "product_id": products[i % len(products)]["id"],
            "movement_type": "sale" if i % 2 else "purchase",
            "quantity_change": -(i % 5 + 1) if i % 2 else (i % 5 + 1),
            "quantity_before": 1000, "quantity_after": 1000 - (i % 5 + 1),
            "movement_date": NOW.isoformat(), "created_at": NOW.isoformat(),
            "updated_at": NOW.isoformat(),
        })
        for i in range(sizes["movements"])
    ]
    insert(dbname, "inventory_movements", movements, password)

    supplier_ledger = [
        _row("supplier_ledger_entries", i, {
            "supplier_id": suppliers[i % len(suppliers)]["id"],
            "entry_type": "purchase", "amount": 1000 + i,
            "entry_date": NOW.isoformat(), "created_at": NOW.isoformat(),
            "updated_at": NOW.isoformat(),
        })
        for i in range(sizes["ledger"])
    ]
    insert(dbname, "supplier_ledger_entries", supplier_ledger, password)

    debt_ledger = [
        _row("debt_ledger_entries", i, {
            "customer_id": customers[i % len(customers)]["id"],
            "entry_type": "sale", "amount": 100 + i,
            "entry_date": NOW.isoformat(), "created_at": NOW.isoformat(),
            "updated_at": NOW.isoformat(),
        })
        for i in range(sizes["ledger"])
    ]
    insert(dbname, "debt_ledger_entries", debt_ledger, password)

    counts = {}
    for table in ("products", "customers", "suppliers", "sales", "sale_lines",
                  "purchases", "purchase_lines", "inventory_movements",
                  "supplier_ledger_entries", "debt_ledger_entries"):
        counts[table] = int(psql(f'SELECT count(*) FROM "{table}";',
                                 dbname=dbname, password=password))
    return counts


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--scale", default="small", choices=("small", "large"))
    parser.add_argument("--password-file", default=r"D:\R5Isolation\pg\superuser_password.txt")
    parser.add_argument("--data-dir", default="")
    parser.add_argument("--port", type=int, default=18110)
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()

    global ACTIVE_USER
    dbname = f"klickpos_p4_{args.tag}"
    password = Path(args.password_file).read_text(encoding="utf-8").strip()
    if not args.keep:
        recreate(dbname, password, APP_USER, APP_PASSWORD)
    # Everything after creation runs as the application role, exactly like a
    # real installation (it owns every table and alembic_version).
    ACTIVE_USER = APP_USER
    migrate(dbname, args.revision, password)
    counts = seed(dbname, password, args.scale)
    revision = psql("SELECT version_num FROM alembic_version;", dbname=dbname,
                    password=password)

    if args.data_dir:
        config = Path(args.data_dir) / "config"
        config.mkdir(parents=True, exist_ok=True)
        (config / "database.env").write_text(
            f"DATABASE_PASSWORD={APP_PASSWORD}\n", encoding="utf-8"
        )
        (config / ".env").write_text(
            "APP_ENV=development\n"
            f"DATABASE_URL=postgresql+psycopg2://{APP_USER}:{APP_PASSWORD}"
            f"@127.0.0.1:15432/{dbname}\n"
            "APP_SECRET_KEY=change-me-to-a-strong-random-value\n"
            "JWT_SECRET_KEY=change-me-to-another-strong-random-value\n"
            f"HOST=127.0.0.1\nPORT={args.port}\nLOG_LEVEL=INFO\n",
            encoding="utf-8",
        )
    print(json.dumps({"database": dbname, "revision": revision,
                      "scale": args.scale, "counts": counts}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
