"""Real PostgreSQL integration test for ``.kposbackup``.

Uses TWO isolated scratch databases created for this test only
(``kpos_it_src_*`` and ``kpos_it_dst_*``) on the local development
PostgreSQL server.  It never touches ``supermarket_pro_dev`` or any
other real database, and it drops every scratch database it created
(including preserved "previous" databases) at the end.

The test simulates a cross-PC transfer: a backup is created from the
source scratch database, copied to a destination service configured for
the destination scratch database and a different license state
directory, then restored and verified.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import uuid
from pathlib import Path
from urllib.parse import quote, urlparse, unquote

import psycopg2
import pytest

from app.business_backup import crypto
from app.business_backup import format as backup_format
from app.business_backup.gateway import PostgresGateway
from app.business_backup.journal import RestoreJournal
from app.business_backup.service import (
    RESTORE_VERIFICATION_FAILED,
    BusinessBackupService,
)
from app.core.config import BACKEND_ROOT, settings
from app.core.db_dump import DbParams, find_pg_tool
from app.core.exceptions import BusinessRuleError, ValidationError

HAVE_TOOLS = bool(find_pg_tool("pg_dump")) and bool(find_pg_tool("psql"))
PASSWORD = "integration-pass-77"


def _dev_env_url() -> str | None:
    env_file = BACKEND_ROOT / ".env"
    if not env_file.is_file():
        return None
    for line in env_file.read_text(encoding="utf-8").splitlines():
        if line.startswith("DATABASE_URL="):
            return line.split("=", 1)[1].strip()
    return None


DEV_URL = _dev_env_url()


def _available() -> bool:
    if not HAVE_TOOLS or not DEV_URL:
        return False
    try:
        params = DbParams.from_url(DEV_URL)
        conn = psycopg2.connect(
            host=params.host,
            port=params.port,
            dbname="postgres",
            user=params.user,
            password=params.password,
            connect_timeout=5,
        )
        conn.close()
        return True
    except Exception:
        return False


pytestmark = [
    pytest.mark.skipif(
        not _available(),
        reason="isolated PostgreSQL scratch databases or pg tools not available",
    ),
    pytest.mark.skipif(
        not (DEV_URL and DbParams.from_url(DEV_URL).user == "postgres"),
        reason="scratch database creation needs the maintenance role",
    ),
]


def _url_for(params: DbParams, dbname: str) -> str:
    auth = quote(params.user, safe="")
    if params.password:
        auth += ":" + quote(params.password, safe="")
    return f"postgresql://{auth}@{params.host}:{params.port}/{dbname}"


def _run_sql(dbname: str, sql: str, params: list | None = None) -> None:
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname=dbname,
        user=base.user,
        password=base.password,
        connect_timeout=5,
    )
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
    finally:
        conn.close()


def _migrate(dbname: str) -> None:
    env = dict(os.environ)
    env["DATABASE_URL"] = _url_for(DbParams.from_url(DEV_URL), dbname)
    env["APP_ENV"] = "testing"
    completed = subprocess.run(
        [sys.executable, "-m", "alembic", "upgrade", "head"],
        cwd=str(BACKEND_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=600,
        check=False,
    )
    assert completed.returncode == 0, completed.stderr[-2000:]


def _seed(dbname: str, prefix: str) -> None:
    now_sql = "now(), now()"
    for name in (f"{prefix} Customer A", f"{prefix} Customer B"):
        _run_sql(
            dbname,
            "INSERT INTO customers (id, name, created_at, updated_at) "
            f"VALUES (%s, %s, {now_sql})",
            [str(uuid.uuid4()), name],
        )
    _run_sql(
        dbname,
        "INSERT INTO categories (id, name, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix} Cat"],
    )
    _run_sql(
        dbname,
        "INSERT INTO products (id, name, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix} Product"],
    )
    _run_sql(
        dbname,
        "INSERT INTO sales (id, invoice_number, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix}-INV-1"],
    )
    _run_sql(
        dbname,
        "INSERT INTO suppliers (id, name, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix} Supplier"],
    )


def _scalar(dbname: str, sql: str, extra: list | None = None) -> object:
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname=dbname,
        user=base.user,
        password=base.password,
    )
    try:
        with conn.cursor() as cur:
            cur.execute(sql, extra or None)
            return cur.fetchone()[0]
    finally:
        conn.close()


def _rows(dbname: str, sql: str, params: list | None = None) -> list[tuple]:
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname=dbname,
        user=base.user,
        password=base.password,
    )
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            return list(cur.fetchall())
    finally:
        conn.close()


def _drop_database(name: str) -> None:
    try:
        _run_sql(
            "postgres",
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
            "WHERE datname = %s AND pid <> pg_backend_pid()",
            [name],
        )
        _run_sql("postgres", f'DROP DATABASE IF EXISTS "{name}"')
    except Exception:
        pass


def _db_names() -> set[str]:
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname="postgres",
        user=base.user,
        password=base.password,
    )
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT datname FROM pg_database")
            return {row[0] for row in cur.fetchall()}
    finally:
        conn.close()


@pytest.fixture(autouse=True)
def _fast_kdf(monkeypatch):
    monkeypatch.setattr(crypto, "DEFAULT_SCRYPT_N", 2**12)


@pytest.fixture()
def scratch(tmp_path, monkeypatch):
    token = uuid.uuid4().hex[:8]
    src = f"kpos_it_src_{token}"
    dst = f"kpos_it_dst_{token}"
    created: set[str] = set()
    extra_roles: list[str] = []
    before_databases = _db_names()
    base = DbParams.from_url(DEV_URL)
    for name in (src, dst):
        _run_sql("postgres", f'CREATE DATABASE "{name}"')
        created.add(name)
    try:
        _migrate(src)
        _migrate(dst)
        _seed(src, "Source")
        _seed(dst, "Dest")
        src_params = DbParams(base.host, base.port, src, base.user, base.password)
        dst_params = DbParams(base.host, base.port, dst, base.user, base.password)
        src_assets = tmp_path / "src_assets"
        (src_assets / "images").mkdir(parents=True)
        (src_assets / "images" / "logo.bin").write_bytes(b"\x00\x01SOURCE-ASSET")
        dst_assets = tmp_path / "dst_assets"
        dst_assets.mkdir(parents=True)
        (dst_assets / "old-only.txt").write_text("old", encoding="utf-8")
        src_license = tmp_path / "src_license"
        dst_license = tmp_path / "dst_license"
        src_license.mkdir()
        dst_license.mkdir()
        (src_license / "license.state").write_text("source-activated")
        (dst_license / "trial.state").write_text("dest-trial")

        src_service = BusinessBackupService(
            gateway=PostgresGateway(src_params, timeout=120),
            backup_dir=tmp_path / "src_backups",
            assets_dir=src_assets,
        )
        dst_service = BusinessBackupService(
            gateway=PostgresGateway(dst_params, timeout=120),
            backup_dir=tmp_path / "dst_backups",
            assets_dir=dst_assets,
        )
        yield {
            "src": src,
            "dst": dst,
            "src_service": src_service,
            "dst_service": dst_service,
            "src_assets": src_assets,
            "dst_assets": dst_assets,
            "src_license": src_license,
            "dst_license": dst_license,
            "tmp": tmp_path,
            "token": token,
            "extra_roles": extra_roles,
        }
    finally:
        # Drop the scratch databases plus any preserved/previous ones
        # created by this test run (system tables excluded by prefix).
        names = _db_names() - before_databases
        extra = [
            name
            for name in names
            if name.startswith(
                ("kpos_it_", "kpos_prev_", "kpos_restore_", "kpos_failed_")
            )
        ]
        for name in sorted(set(created) | set(extra)):
            try:
                _run_sql(
                    "postgres",
                    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                    "WHERE datname = %s AND pid <> pg_backend_pid()",
                    [name],
                )
                _run_sql("postgres", f'DROP DATABASE IF EXISTS "{name}"')
            except Exception:
                pass
        for role in extra_roles:
            try:
                _run_sql("postgres", f'DROP ROLE IF EXISTS "{role}"')
            except Exception:
                pass


def test_backup_restore_cross_pc_and_license_independence(scratch, monkeypatch):
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(scratch["src_license"]))
    src_service = scratch["src_service"]
    dst_service = scratch["dst_service"]

    info = src_service.create_backup(
        password=PASSWORD, description="cross-PC test"
    )
    assert info.filename.endswith(".kposbackup")
    assert info.schema_revision
    assert info.counts["customers"] == 2
    assert info.asset_count == 1
    backup_path = src_service.directory / info.filename
    # Copy the one portable file to a separate folder (destination PC).
    portable = scratch["tmp"] / "portable" / info.filename
    portable.parent.mkdir()
    shutil.copy2(backup_path, portable)

    # Preview with password verifies encryption + checksums.
    preview = dst_service.inspect_file(portable, password=PASSWORD)
    assert preview["valid"] is True
    assert preview["password_verified"] is True
    assert preview["schema_compatible"] is True
    assert preview["counts"]["customers"] == 2
    assert preview["counts"]["products"] == 1
    assert preview["counts"]["sales"] == 1
    assert preview["business_name"] == "Test Market" or preview["business_name"]

    # Wrong password is refused and the destination is unchanged.
    with pytest.raises(ValidationError) as exc:
        dst_service.restore_file(portable, password="wrong-pass-1", confirm=True)
    assert exc.value.code == crypto.WRONG_PASSWORD
    assert _scalar(scratch["dst"], "SELECT count(*) FROM customers") == 2

    # Destination PC has its own license state; restore must not touch it.
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(scratch["dst_license"]))
    result = dst_service.restore_file(
        portable, password=PASSWORD, confirm=True, actor_id=None
    )
    assert result["restored"] is True
    assert result["migration_applied"] is False
    assert result["assets_restored"] == 1
    assert result["safety_backup_id"] >= 1
    assert result["safety_backup_filename"] != info.filename
    safety_file = dst_service.directory / result["safety_backup_filename"]
    assert safety_file.is_file()
    # The safety backup restores the destination's previous data.
    safety_preview = dst_service.inspect_file(safety_file, password=PASSWORD)
    assert safety_preview["counts"]["customers"] == 2
    dst_tables = dst_service.gateway.verify_database(scratch["dst"])["tables"]
    # Dest-only customer is gone; source customers are present.
    names = _scalar(
        scratch["dst"],
        "SELECT string_agg(name, ',' ORDER BY name) FROM customers",
    )
    assert "Source Customer A" in names and "Dest Customer A" not in names
    assert _scalar(scratch["dst"], "SELECT count(*) FROM products") == 1
    assert _scalar(scratch["dst"], "SELECT count(*) FROM sales") == 1
    assert _scalar(scratch["dst"], "SELECT count(*) FROM suppliers") == 1
    # Assets were replaced: source asset is present, destination old file is
    # preserved aside and no longer in the live assets folder.
    assert (scratch["dst_assets"] / "images" / "logo.bin").read_bytes() == (
        b"\x00\x01SOURCE-ASSET"
    )
    assert not (scratch["dst_assets"] / "old-only.txt").exists()
    assert result["previous_assets_directory"]
    prev_assets = scratch["dst_assets"].with_name(
        result["previous_assets_directory"]
    )
    assert (prev_assets / "old-only.txt").is_file()
    # Source activation was NOT copied; destination trial state untouched.
    assert (scratch["dst_license"] / "trial.state").read_text() == "dest-trial"
    assert not (scratch["dst_license"] / "license.state").exists()
    assert (scratch["src_license"] / "license.state").read_text() == (
        "source-activated"
    )
    # Previous destination database is preserved.
    assert result["previous_database"] in _db_names()
    # Source database itself was never modified by backup/restore.
    assert _scalar(scratch["src"], "SELECT count(*) FROM customers") == 2


def test_failed_verification_keeps_destination_intact(scratch, monkeypatch):
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(scratch["src_license"]))
    src_service = scratch["src_service"]
    dst_service = scratch["dst_service"]
    info = src_service.create_backup(password=PASSWORD)
    path = src_service.directory / info.filename

    gateway = dst_service.gateway
    real_verify = gateway.verify_database

    def failing_verify(dbname, **kwargs):
        report = real_verify(dbname, **kwargs)
        if dbname.startswith("kpos_restore_"):
            report["count_mismatches"] = [
                {"table": "customers", "expected": 2, "actual": 1}
            ]
        return report

    monkeypatch.setattr(gateway, "verify_database", failing_verify)
    before = _scalar(scratch["dst"], "SELECT string_agg(name, ',' ORDER BY name) FROM customers")
    with pytest.raises(BusinessRuleError) as exc:
        dst_service.restore_file(path, password=PASSWORD, confirm=True)
    assert exc.value.code == RESTORE_VERIFICATION_FAILED
    assert _scalar(scratch["dst"], "SELECT string_agg(name, ',' ORDER BY name) FROM customers") == before
    assert not [
        name for name in _db_names()
        if name.startswith("kpos_restore_")
    ]


def test_corrupted_archive_and_unsupported_version_are_refused(scratch):
    src_service = scratch["src_service"]
    dst_service = scratch["dst_service"]
    info = src_service.create_backup(password=PASSWORD)
    path = src_service.directory / info.filename
    corpus = scratch["tmp"] / "corrupt.kposbackup"
    data = bytearray(path.read_bytes())
    data[-10] ^= 0xFF
    corpus.write_bytes(bytes(data))
    before = _scalar(scratch["dst"], "SELECT count(*) FROM customers")
    with pytest.raises(ValidationError) as exc:
        dst_service.restore_file(corpus, password=PASSWORD, confirm=True)
    assert exc.value.code in (crypto.WRONG_PASSWORD, crypto.CORRUPT_ARCHIVE)
    assert _scalar(scratch["dst"], "SELECT count(*) FROM customers") == before

    # Header version newer than supported -> explicit refusal.
    header, offset = crypto.read_header(path)
    header["format_version"] = 42
    raw = json.dumps(header).encode()
    newer = scratch["tmp"] / "newer.kposbackup"
    newer.write_bytes(
        crypto.MAGIC + len(raw).to_bytes(4, "big") + raw + path.read_bytes()[offset:]
    )
    with pytest.raises(ValidationError) as exc2:
        dst_service.inspect_file(newer, password=PASSWORD)
    assert exc2.value.code == crypto.UNSUPPORTED_FORMAT


def test_restore_preserves_database_ownership_and_permissions(scratch, monkeypatch):
    """Offline/admin restore must keep the destination's owners and ACLs."""
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(scratch["src_license"]))
    src_service = scratch["src_service"]
    dst_service = scratch["dst_service"]
    token = scratch["token"]
    dst = scratch["dst"]
    app_role = f"kpos_it_app_{token}"
    reader_role = f"kpos_it_reader_{token}"
    scratch["extra_roles"].extend([app_role, reader_role])

    _run_sql(
        "postgres",
        f'CREATE ROLE "{app_role}" LOGIN PASSWORD %s',
        [PASSWORD],
    )
    _run_sql(
        "postgres",
        f'CREATE ROLE "{reader_role}" LOGIN PASSWORD %s',
        [PASSWORD],
    )
    # Make the destination look like a real install owned by app_role,
    # with explicit schema/table/database permissions for another role.
    _run_sql("postgres", f'ALTER DATABASE "{dst}" OWNER TO "{app_role}"')
    _run_sql(
        "postgres",
        f'REVOKE CONNECT ON DATABASE "{dst}" FROM PUBLIC',
    )
    _run_sql(
        "postgres",
        f'GRANT CONNECT ON DATABASE "{dst}" TO "{app_role}", "{reader_role}"',
    )
    _run_sql(
        dst,
        f'ALTER SCHEMA public OWNER TO "{app_role}"',
    )
    _run_sql(
        dst,
        f'GRANT USAGE ON SCHEMA public TO "{app_role}", "{reader_role}"',
    )
    tables = [
        row[0]
        for row in _rows(
            dst,
            "SELECT table_name FROM information_schema.tables "
            "WHERE table_schema='public' AND table_type='BASE TABLE'",
        )
    ]
    for table in tables:
        _run_sql(dst, f'ALTER TABLE public."{table}" OWNER TO "{app_role}"')
    sequences = [
        row[0]
        for row in _rows(
            dst,
            "SELECT sequence_name FROM information_schema.sequences "
            "WHERE sequence_schema='public'",
        )
    ]
    for seq in sequences:
        _run_sql(dst, f'ALTER SEQUENCE public."{seq}" OWNER TO "{app_role}"')
    _run_sql(
        dst,
        f'GRANT SELECT ON TABLE public.customers TO "{reader_role}"',
    )

    info = src_service.create_backup(password=PASSWORD)
    backup_path = src_service.directory / info.filename
    result = dst_service.restore_file(backup_path, password=PASSWORD, confirm=True)
    assert result["restored"] is True

    # Database owner is the original role again.
    assert _scalar(
        "postgres",
        "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = %s",
        extra=[dst],
    ) == app_role
    # Every table and sequence has its original owner.
    owners = _rows(
        dst,
        "SELECT c.relname, pg_get_userbyid(c.relowner) FROM pg_class c "
        "JOIN pg_namespace n ON n.oid = c.relnamespace "
        "WHERE n.nspname='public' AND c.relkind IN ('r','p','S') "
        "AND c.relname <> 'alembic_version' ORDER BY c.relname",
    )
    assert owners
    assert all(owner == app_role for _name, owner in owners), owners[:5]

    # Explicit grants survived (reader keeps USAGE + SELECT on customers
    # only, not on sales), including the database CONNECT privilege.
    assert _scalar(
        "postgres",
        "SELECT has_database_privilege(%s, %s, 'CONNECT')",
        extra=[reader_role, dst],
    ) is True
    assert _scalar(
        dst,
        "SELECT has_schema_privilege(%s, 'public', 'USAGE')",
        extra=[reader_role],
    ) is True
    assert _scalar(
        dst,
        "SELECT has_table_privilege(%s, 'public.customers', 'SELECT')",
        extra=[reader_role],
    ) is True
    assert _scalar(
        dst,
        "SELECT has_table_privilege(%s, 'public.sales', 'SELECT')",
        extra=[reader_role],
    ) is False

    # The original application role can still connect and use the data.
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname=dst,
        user=app_role,
        password=PASSWORD,
    )
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT count(*) FROM public.customers")
            assert cur.fetchone()[0] == 2
            cur.execute("SELECT count(*) FROM public.sales")
            assert cur.fetchone()[0] == 1
    finally:
        conn.close()
    reader = psycopg2.connect(
        host=base.host,
        port=base.port,
        dbname=dst,
        user=reader_role,
        password=PASSWORD,
    )
    try:
        with reader.cursor() as cur:
            cur.execute("SELECT count(*) FROM public.customers")
            assert cur.fetchone()[0] == 2
            with pytest.raises(psycopg2.errors.InsufficientPrivilege):
                cur.execute("SELECT count(*) FROM public.sales")
            reader.rollback()
    finally:
        reader.close()


CRASH_POINTS = [
    "after_state:preflight_completed",
    "after_state:safety_backup_created",
    "after_state:temporary_database_restored",
    "after_state:temporary_database_verified",
    "after_state:destination_renamed",
    "after_destination_rename",
    "after_state:new_database_activated",
    "after_activation_rename",
    "after_state:post_switch_verified",
    "after_state:assets_swap_started",
    "during_assets_old_moved",
    "during_assets_staging_swapped",
    "after_state:assets_swapped",
    "after_state:completed",
]


def test_crash_at_every_restore_transition_recovers_on_restart(
    scratch, monkeypatch, tmp_path
):
    """Kill a real restore process at every critical transition.

    A fresh service start (the real startup recovery hook) must resolve
    every interrupted restore: roll back to the original destination
    database and assets, or keep a completed restore, never delete the
    previous database and never leave a temp database behind.  Recovery
    is called twice to prove it is idempotent.
    """
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(scratch["src_license"]))
    src_service = scratch["src_service"]
    info = src_service.create_backup(password=PASSWORD, description="crash test")
    backup_file = src_service.directory / info.filename
    token8 = scratch["token"]
    template = f"kpos_it_tpl_{token8}"
    _run_sql(
        "postgres",
        f'CREATE DATABASE "{template}" TEMPLATE "{scratch["dst"]}"',
    )
    worker = Path(__file__).with_name("_restore_crash_worker.py")
    base = DbParams.from_url(DEV_URL)
    from app.business_backup.service import recover_pending_restore_on_startup

    try:
        for index, point in enumerate(CRASH_POINTS):
            run_db = f"kpos_it_run_{token8}_{index}"
            _run_sql(
                "postgres",
                f'CREATE DATABASE "{run_db}" TEMPLATE "{template}"',
            )
            scenario = tmp_path / f"crash_{index}"
            backup_dir = scenario / "business_backups"
            backup_dir.mkdir(parents=True)
            assets_dir = scenario / "data" / "business_assets"
            assets_dir.mkdir(parents=True)
            (assets_dir / "old-only.txt").write_text("old", encoding="utf-8")
            url = _url_for(base, run_db)
            env = dict(os.environ)
            env["KPOS_CRASH_CONFIG"] = json.dumps(
                {
                    "crash_point": point,
                    "database_url": url,
                    "backup_dir": str(backup_dir),
                    "assets_dir": str(assets_dir),
                    "backup_file": str(backup_file),
                    "password": PASSWORD,
                }
            )
            completed = subprocess.run(
                [sys.executable, str(worker)],
                cwd=str(BACKEND_ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=240,
                check=False,
            )
            assert completed.returncode == 42, (
                point,
                completed.returncode,
                completed.stdout[-400:],
                completed.stderr[-1500:],
            )

            journal = RestoreJournal(backup_dir)
            record = journal.load()
            assert record is not None, point
            if point == "after_state:completed":
                assert record["state"] == "completed", point
            else:
                assert record["state"] not in ("completed", "rolled_back"), (
                    point,
                    record["state"],
                )
            jtoken = record["token"]

            # Simulate a full service restart: the real startup hook uses
            # DATA_DIR for the journal and DATABASE_URL for the gateway.
            monkeypatch.setattr(settings, "DATA_DIR", str(scenario))
            monkeypatch.setattr(settings, "DATABASE_URL", url)
            outcome = recover_pending_restore_on_startup()

            names = _scalar(
                run_db,
                "SELECT string_agg(name, ',' ORDER BY name) FROM customers",
            )
            if point == "after_state:completed":
                assert outcome["status"] == "completed", (point, outcome)
                assert "Source Customer A" in names
                assert "Dest Customer A" not in names
                assert (assets_dir / "images" / "logo.bin").is_file()
                assert not (assets_dir / "old-only.txt").exists()
            else:
                assert outcome["status"] == "rolled_back", (point, outcome)
                assert "Dest Customer A" in names, (point, names)
                assert "Source Customer A" not in names, (point, names)
                assert (assets_dir / "old-only.txt").is_file(), point
                assert not (assets_dir / "images" / "logo.bin").exists(), point
                assert journal.load()["state"] == "rolled_back", point
                names_now = _db_names()
                assert f"kpos_restore_{jtoken}" not in names_now, point
                assert f"kpos_prev_{jtoken}" not in names_now, point

            # Idempotent: a second startup recovery changes nothing.
            dbs_after = _db_names()
            names_after = _scalar(
                run_db,
                "SELECT string_agg(name, ',' ORDER BY name) FROM customers",
            )
            outcome2 = recover_pending_restore_on_startup()
            assert outcome2["status"] == outcome["status"], point
            assert _db_names() == dbs_after, point
            assert (
                _scalar(
                    run_db,
                    "SELECT string_agg(name, ',' ORDER BY name) FROM customers",
                )
                == names_after
            ), point

            _drop_database(run_db)
            for prefix in ("prev", "restore", "failed"):
                _drop_database(f"kpos_{prefix}_{jtoken}")
    finally:
        _drop_database(template)
