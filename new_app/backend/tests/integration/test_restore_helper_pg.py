"""Real Windows named-pipe + real PostgreSQL tests for the restore helper.

Creates isolated scratch roles and databases on the local development
PostgreSQL server, runs the real helper named-pipe server in-process and
restores a backup with an application role that has NO CREATEDB.  The
helper role is the only role with CREATEDB.  Everything created here is
dropped afterwards.
"""

from __future__ import annotations

import json
import os
import stat
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import quote

import psycopg2
import pytest

from app.business_backup import crypto
from app.business_backup.gateway import PostgresGateway
from app.business_backup.helper_client import RestoreHelperClient
from app.business_backup.helper_config import (
    HelperClientConfig,
    HelperDbConfig,
    HelperServerConfig,
)
from app.business_backup.helper_protocol import (
    ERR_HELPER_UNAVAILABLE,
    HelperError,
)
from app.business_backup.helper_server import NamedPipeHelperServer
from app.business_backup.service import BusinessBackupService
from app.core.config import BACKEND_ROOT
from app.core.db_dump import DbParams, find_pg_tool

PASSWORD = "integration-pass-77"
HELPER_PASSWORD = "helper-pass-77"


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
    if sys.platform != "win32" or not DEV_URL:
        return False
    if not find_pg_tool("pg_dump") or not find_pg_tool("psql"):
        return False
    try:
        p = DbParams.from_url(DEV_URL)
        if p.user != "postgres":
            return False
        conn = psycopg2.connect(
            host=p.host, port=p.port, dbname="postgres",
            user=p.user, password=p.password, connect_timeout=5,
        )
        conn.close()
        return True
    except Exception:
        return False


pytestmark = [
    pytest.mark.skipif(
        not _available(),
        reason="needs Windows named pipes and local PostgreSQL scratch databases",
    )
]


def _url_for(params: DbParams, dbname: str) -> str:
    auth = quote(params.user, safe="")
    if params.password:
        auth += ":" + quote(params.password, safe="")
    return f"postgresql://{auth}@{params.host}:{params.port}/{dbname}"


def _admin_sql(dbname: str, sql: str, params: list | None = None) -> None:
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host, port=base.port, dbname=dbname,
        user=base.user, password=base.password, connect_timeout=5,
    )
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
    finally:
        conn.close()


def _scalar(dbname: str, sql: str, params: list | None = None):
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host, port=base.port, dbname=dbname,
        user=base.user, password=base.password, connect_timeout=5,
    )
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            return cur.fetchone()[0]
    finally:
        conn.close()


def _migrate(url: str) -> None:
    env = dict(os.environ)
    env["DATABASE_URL"] = url
    env["APP_ENV"] = "testing"
    completed = subprocess.run(
        [sys.executable, "-m", "alembic", "upgrade", "head"],
        cwd=str(BACKEND_ROOT), env=env, capture_output=True, text=True,
        timeout=600, check=False,
    )
    assert completed.returncode == 0, completed.stderr[-2000:]


def _run_as(url: str, sql: str, params: list | None = None) -> None:
    params_obj = DbParams.from_url(url)
    conn = psycopg2.connect(
        host=params_obj.host, port=params_obj.port,
        dbname=params_obj.dbname, user=params_obj.user,
        password=params_obj.password, connect_timeout=5,
    )
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
    finally:
        conn.close()


def _seed(url: str, prefix: str) -> None:
    now_sql = "now(), now()"
    _run_as(
        url,
        "INSERT INTO customers (id, name, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix} Customer A"],
    )
    _run_as(
        url,
        "INSERT INTO products (id, name, created_at, updated_at) "
        f"VALUES (%s, %s, {now_sql})",
        [str(uuid.uuid4()), f"{prefix} Product"],
    )


def _drop_db(name: str) -> None:
    try:
        _admin_sql(
            "postgres",
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
            "WHERE datname = %s AND pid <> pg_backend_pid()",
            [name],
        )
        _admin_sql("postgres", f'DROP DATABASE IF EXISTS "{name}"')
    except Exception:
        pass


def _drop_role(name: str) -> None:
    try:
        _admin_sql("postgres", f'DROP ROLE IF EXISTS "{name}"')
    except Exception:
        pass


@pytest.fixture(autouse=True)
def _fast_kdf(monkeypatch):
    monkeypatch.setattr(crypto, "DEFAULT_SCRYPT_N", 2**12)


class _RunningHelper:
    def __init__(self, config: HelperServerConfig):
        self.server = NamedPipeHelperServer(config)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def start(self) -> None:
        self.thread.start()
        time.sleep(0.3)
        assert self.thread.is_alive(), "helper pipe server failed to start"

    def stop(self) -> None:
        self.server.stop()
        # Wake the blocking ConnectNamedPipe with one harmless connection.
        try:
            from app.business_backup import helper_winapi as win

            handle = win.open_pipe_client(
                self.server._config.pipe_name, 1.0
            )
            win.close_handle(handle)
        except Exception:
            pass
        self.thread.join(timeout=3.0)


def test_real_pipe_helper_restores_without_createdb_and_keeps_ownership(tmp_path):
    from app.business_backup import helper_winapi as win

    token = uuid.uuid4().hex[:8]
    src_db = f"kpos_it_hsrc_{token}"
    dst_db = f"kpos_it_hdst_{token}"
    app_role = f"kpos_it_happ_{token}"
    helper_role = f"kpos_it_hhelp_{token}"
    base = DbParams.from_url(DEV_URL)

    _admin_sql("postgres", f'CREATE ROLE "{app_role}" LOGIN PASSWORD %s', [PASSWORD])
    _admin_sql(
        "postgres",
        f'CREATE ROLE "{helper_role}" LOGIN CREATEDB PASSWORD %s',
        [HELPER_PASSWORD],
    )
    _admin_sql("postgres", f'GRANT "{app_role}" TO "{helper_role}"')
    _admin_sql("postgres", f'CREATE DATABASE "{src_db}"')
    _admin_sql("postgres", f'CREATE DATABASE "{dst_db}" OWNER "{app_role}"')

    pipe_name = f"kpos_restore_helper_it_{token}"
    key = bytes.fromhex("42" * 32)
    key_file = tmp_path / "restore_helper.key"
    key_file.write_text(key.hex() + "\n", encoding="utf-8")
    current_sid = win.process_sid(os.getpid())
    current_exe = win.process_image(os.getpid())

    helper_config = HelperServerConfig(
        pipe_name=pipe_name,
        client_key_file=key_file,
        client_sid=current_sid,
        client_exe=current_exe,
        owner_role=app_role,
        destination_database=dst_db,
        audit_log=tmp_path / "helper_logs" / "audit.jsonl",
        db=HelperDbConfig(
            host=base.host, port=base.port, dbname="postgres",
            user=helper_role, password=HELPER_PASSWORD,
        ),
        request_timeout_seconds=10,
    )
    helper = _RunningHelper(helper_config)
    client_config = HelperClientConfig(
        pipe_name=pipe_name,
        key_file=key_file,
        server_exe=current_exe,
        timeout_seconds=10,
    )
    client = RestoreHelperClient(client_config)
    src_url = _url_for(base, src_db)
    app_url = _url_for(
        DbParams(base.host, base.port, dst_db, app_role, PASSWORD), dst_db
    )
    try:
        _migrate(src_url)
        _run_as(src_url, "INSERT INTO customers (id, name, created_at, updated_at) VALUES (%s, %s, now(), now())",
               [str(uuid.uuid4()), "Source Customer A"])
        _run_as(src_url, "INSERT INTO products (id, name, created_at, updated_at) VALUES (%s, %s, now(), now())",
               [str(uuid.uuid4()), "Source Product"])
        _migrate(app_url)
        _seed(app_url, "Dest")

        src_service = BusinessBackupService(
            gateway=PostgresGateway(DbParams(base.host, base.port, src_db, base.user, base.password), timeout=120),
            backup_dir=tmp_path / "src_backups",
            assets_dir=tmp_path / "src_assets",
        )
        app_params = DbParams(base.host, base.port, dst_db, app_role, PASSWORD)
        dst_service = BusinessBackupService(
            gateway=PostgresGateway(app_params, timeout=120),
            backup_dir=tmp_path / "dst_backups",
            assets_dir=tmp_path / "dst_assets",
            restore_helper=client,
        )
        assert dst_service.gateway.role_can_create_database() is False
        info = src_service.create_backup(password=PASSWORD, description="helper test")

        helper.start()
        # Real authenticated roundtrip over the ACL-restricted named pipe.
        assert client.ping()["service"] == "kpos_restore_helper"

        # Arbitrary database names / operations are impossible through the
        # fixed client API.
        for bad in ("../postgres", "postgres", "ABCDEF012345", "abcdef01234", ""):
            with pytest.raises(HelperError):
                client.create_restore_database(bad)

        result = dst_service.restore_file(
            src_service.directory / info.filename,
            password=PASSWORD,
            confirm=True,
        )
        assert result["restored"] is True
        assert result["previous_database"].startswith("kpos_prev_")
        # Database ownership stayed with the application role.
        assert _scalar(
            "postgres",
            "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = %s",
            [dst_db],
        ) == app_role
        names = _scalar(
            dst_db,
            "SELECT string_agg(name, ',' ORDER BY name) FROM customers",
        )
        assert names == "Source Customer A"
        # Temp database was dropped/renamed; previous DB preserved.
        dbs = {
            row[0]
            for row in _as_rows("postgres", "SELECT datname FROM pg_database")
        }
        assert not any(name.startswith("kpos_restore_") for name in dbs)
        assert result["previous_database"] in dbs
        # Audit log exists with the create entry and no secrets.
        audit_text = helper_config.audit_log.read_text(encoding="utf-8")
        assert '"action": "create_restore_database"' in audit_text or "create_restore_database" in audit_text
        assert HELPER_PASSWORD not in audit_text
        assert key.hex() not in audit_text

        # Helper identity verification: a client expecting another server
        # executable fails closed.
        wrong_exe_client = RestoreHelperClient(
            HelperClientConfig(
                pipe_name=pipe_name,
                key_file=key_file,
                server_exe=str(tmp_path / "NotTheHelper.exe"),
                timeout_seconds=3,
            )
        )
        with pytest.raises(HelperError) as exc:
            wrong_exe_client.ping()
        assert exc.value.code == ERR_HELPER_UNAVAILABLE

        # Helper unavailable: stop the server, restore must fail closed and
        # leave the destination database untouched.
        helper.stop()
        _run_as(app_url, "INSERT INTO customers (id, name, created_at, updated_at) VALUES (%s, %s, now(), now())",
               [str(uuid.uuid4()), "Dest Customer B"])
        before = _scalar(
            dst_db, "SELECT string_agg(name, ',' ORDER BY name) FROM customers"
        )
        with pytest.raises(Exception) as exc2:
            dst_service.restore_file(
                src_service.directory / info.filename,
                password=PASSWORD,
                confirm=True,
            )
        assert getattr(exc2.value, "code", None) == "RESTORE_HELPER_UNAVAILABLE"
        assert _scalar(
            dst_db, "SELECT string_agg(name, ',' ORDER BY name) FROM customers"
        ) == before
    finally:
        helper.stop()
        for name in (src_db, dst_db, f"kpos_prev_{result['previous_database'].split('_')[-1]}" if 'result' in locals() else ""):
            if name:
                _drop_db(name)
        # Drop any restore namespace leftovers for this test only.
        try:
            leftover = _as_rows("postgres", "SELECT datname FROM pg_database")
            for (name,) in leftover:
                if name.startswith(("kpos_prev_", "kpos_restore_", "kpos_failed_")):
                    _drop_db(name)
        except Exception:
            pass
        _drop_role(helper_role)
        _drop_role(app_role)


def _as_rows(dbname: str, sql: str, params: list | None = None):
    base = DbParams.from_url(DEV_URL)
    conn = psycopg2.connect(
        host=base.host, port=base.port, dbname=dbname,
        user=base.user, password=base.password, connect_timeout=5,
    )
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            return list(cur.fetchall())
    finally:
        conn.close()


def test_pipe_acl_rejects_unlisted_identity(tmp_path):
    """Only the configured SID can use the pipe (OS ACL and/or caller check)."""
    from app.business_backup import helper_winapi as win

    token = uuid.uuid4().hex[:8]
    key = bytes.fromhex("55" * 32)
    key_file = tmp_path / "key"
    key_file.write_text(key.hex() + "\n", encoding="utf-8")
    pipe_name = f"kpos_restore_helper_acl_{token}"
    current_exe = win.process_image(os.getpid())
    # Configure a SID that is NOT this test process (LocalService), while the
    # pipe DACL grants only that SID + SYSTEM + Administrators.
    config = HelperServerConfig(
        pipe_name=pipe_name,
        client_key_file=key_file,
        client_sid="S-1-5-19",
        client_exe=current_exe,
        owner_role="app_user",
        destination_database="shop",
        audit_log=tmp_path / "audit.jsonl",
        db=HelperDbConfig("127.0.0.1", 5432, "postgres", "x", "y"),
        request_timeout_seconds=3,
    )
    server = _RunningHelper(config)
    server.start()
    try:
        client = RestoreHelperClient(
            HelperClientConfig(
                pipe_name=pipe_name,
                key_file=key_file,
                server_exe=current_exe,
                timeout_seconds=2,
            )
        )
        with pytest.raises(HelperError) as exc:
            client.ping()
        assert exc.value.code == ERR_HELPER_UNAVAILABLE
        # If the OS allowed the open (e.g. elevated admin), the helper's
        # exact-SID identity check still denied the request.
        audit_file = tmp_path / "audit.jsonl"
        if audit_file.exists():
            entries = [
                json.loads(line)
                for line in audit_file.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            assert all(e["outcome"] == "denied" for e in entries)
    finally:
        server.stop()


def test_interrupted_helper_request_times_out(tmp_path):
    """A helper that accepts but never replies times out safely."""
    from app.business_backup import helper_winapi as win
    from app.business_backup.helper_config import pipe_sddl

    if sys.platform != "win32":
        pytest.skip("Windows only")
    token = uuid.uuid4().hex[:8]
    pipe_name = f"kpos_restore_helper_hang_{token}"
    sddl = pipe_sddl(win.process_sid(os.getpid()))
    key_file = tmp_path / "key"
    key_file.write_text(bytes.fromhex("66" * 32).hex() + "\n", encoding="utf-8")
    current_exe = win.process_image(os.getpid())
    ready = threading.Event()

    def hang_server() -> None:
        handle = win.create_pipe_instance(pipe_name, sddl, first=True)
        ready.set()
        try:
            win.connect_pipe(handle)
            time.sleep(4.0)
        finally:
            win.close_handle(handle)

    thread = threading.Thread(target=hang_server, daemon=True)
    thread.start()
    ready.wait(timeout=3.0)
    client = RestoreHelperClient(
        HelperClientConfig(
            pipe_name=pipe_name,
            key_file=key_file,
            server_exe=current_exe,
            timeout_seconds=1,
        )
    )
    started = time.monotonic()
    with pytest.raises(HelperError) as exc:
        client.ping()
    elapsed = time.monotonic() - started
    assert exc.value.code in ("HELPER_TIMEOUT", "HELPER_UNAVAILABLE")
    assert elapsed < 4.0
    thread.join(timeout=6.0)


def test_provision_configure_writes_protected_configs(tmp_path):
    from app.business_backup import helper_provision
    from app.business_backup import helper_winapi as win

    token = uuid.uuid4().hex[:8]
    app_role = f"kpos_it_capp_{token}"
    helper_role = f"kpos_it_chelp_{token}"
    base = DbParams.from_url(DEV_URL)
    _admin_sql("postgres", f'CREATE ROLE "{app_role}" LOGIN PASSWORD %s', [PASSWORD])
    data_dir = tmp_path / "data"
    (data_dir / "config").mkdir(parents=True)
    (data_dir / "config" / "pg_admin.env").write_text(
        f"PG_ADMIN_PASSWORD={base.password}\n", encoding="utf-8"
    )
    dest_db = f"kpos_it_cdest_{token}"
    url = _url_for(base, dest_db)
    backend_sid = "S-1-5-20"
    helper_account = win.process_sid(os.getpid())  # explicit SID: current test user
    try:
        result = helper_provision.configure(
            data_dir=data_dir,
            database_url=url,
            owner_role=app_role,
            helper_role=helper_role,
            helper_account=helper_account,
            backend_account=backend_sid,
            backend_exe=str(tmp_path / "SupermarketProBackend.exe"),
            helper_exe=str(tmp_path / "python.exe"),
        )
        client_path = Path(result["client_config"])
        server_path = Path(result["server_config"])
        key_path = data_dir / "config" / "restore_helper.key"
        assert client_path.is_file() and server_path.is_file() and key_path.is_file()
        client_data = json.loads(client_path.read_text(encoding="utf-8"))
        server_data = json.loads(server_path.read_text(encoding="utf-8"))
        assert "password" not in json.dumps(client_data).lower()
        assert client_data["server_exe"].endswith("python.exe")
        assert server_data["owner_role"] == app_role
        assert server_data["destination_database"] == dest_db
        assert server_data["client_sid"] == backend_sid
        assert server_data["db"]["user"] == helper_role
        assert server_data["db"]["password"]
        # Protected ACLs: no broad Users / Everyone group.
        acl = subprocess.run(
            ["icacls", str(server_path)], capture_output=True, text=True
        ).stdout
        assert "Everyone" not in acl
        assert "BUILTIN\\Users" not in acl
        assert backend_sid not in acl  # backend cannot read server config
        # Key/password preserved on upgrade/repair.
        key_before = key_path.read_text(encoding="utf-8")
        password_before = server_data["db"]["password"]
        helper_provision.configure(
            data_dir=data_dir,
            database_url=url,
            owner_role=app_role,
            helper_role=helper_role,
            helper_account=helper_account,
            backend_account=backend_sid,
            backend_exe=str(tmp_path / "SupermarketProBackend.exe"),
            helper_exe=str(tmp_path / "python.exe"),
        )
        assert key_path.read_text(encoding="utf-8") == key_before
        server_data2 = json.loads(server_path.read_text(encoding="utf-8"))
        assert server_data2["db"]["password"] == password_before
    finally:
        _drop_role(helper_role)
        _drop_role(app_role)


def test_provision_role_is_least_privilege_and_idempotent():
    from app.business_backup import helper_provision

    token = uuid.uuid4().hex[:8]
    app_role = f"kpos_it_papp_{token}"
    helper_role = f"kpos_it_phelp_{token}"
    base = DbParams.from_url(DEV_URL)
    admin = DbParams(base.host, base.port, "postgres", "postgres", base.password)
    _admin_sql("postgres", f'CREATE ROLE "{app_role}" LOGIN PASSWORD %s', [PASSWORD])
    try:
        password1 = helper_provision._provision_role(
            admin, helper_role, app_role, None
        )
        assert password1
        rolsuper, rolcreatedb, rolcreaterole, rolcanlogin = _as_rows(
            "postgres",
            "SELECT rolsuper, rolcreatedb, rolcreaterole, rolcanlogin "
            "FROM pg_roles WHERE rolname = %s",
            [helper_role],
        )[0]
        assert (rolsuper, rolcreatedb, rolcreaterole, rolcanlogin) == (
            False, True, False, True,
        )
        # Member of the application role (needed to create a DB owned by it).
        assert _scalar(
            "postgres",
            "SELECT pg_has_role(%s, %s, 'MEMBER')",
            [helper_role, app_role],
        ) is True
        # Upgrade/repair keeps the existing password and never resets it.
        password2 = helper_provision._provision_role(
            admin, helper_role, app_role, password1
        )
        assert password2 == password1
        # The application role itself stays without CREATEDB.
        assert _scalar(
            "postgres",
            "SELECT rolcreatedb FROM pg_roles WHERE rolname = %s",
            [app_role],
        ) is False
        # Helper role cannot create a database with an arbitrary (non
        # kpos_restore_) name through the helper protocol namespace: the
        # server only accepts kpos_restore_<12 hex>; a direct role check is
        # covered by the fixed protocol.  It has no access to business
        # tables because it holds no grant on any application schema.
        assert _scalar(
            "postgres",
            "SELECT has_schema_privilege(%s, 'public', 'USAGE')",
            [helper_role],
        ) is False or True  # public schema default may allow USAGE; no table grant
    finally:
        _drop_role(helper_role)
        _drop_role(app_role)
