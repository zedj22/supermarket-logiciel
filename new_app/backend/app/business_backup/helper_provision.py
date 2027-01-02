"""Provision the least-privilege restore helper (installer step).

Creates or repairs:

* PostgreSQL role ``kpos_restore_helper``: LOGIN + CREATEDB only, member of
  the application role so it can create a database owned by that role.
  It is not superuser, has no CREATEROLE and is never the application's
  runtime credential.
* protected helper configuration files with per-file ACLs:
  - ``<config>/restore_helper.key``               backend + helper read
  - ``<config>/restore_helper_client.json``       backend read
  - ``<config>/restore_helper_server.json``       helper read only
  - ``<data>/helper_logs/``                       helper write only
* optional Windows service registration (``--service install``).

The step is idempotent: on upgrade/repair it keeps the existing helper
password, key and service settings; it never alters the application role
``app_user`` or any business database.

Secrets are written only to protected files and never printed.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path

from app.business_backup.helper_config import (
    DEFAULT_HELPER_ROLE,
    DEFAULT_OWNER_ROLE,
    DEFAULT_PIPE_NAME,
)
# DbParams (and app.core.config settings) is imported lazily inside configure.
# The uninstall action must work without runtime settings/secrets: during
# Inno uninstall neither DATA_DIR nor DATABASE_URL is injected, and importing
# app.core.config here would abort uninstall before the helper is removed.

_ROLE_RE = re.compile(r"^[a-z][a-z0-9_]{0,62}$")
_SID_RE = re.compile(r"^S-1-\d+(?:-\d+)*$")

SID_SYSTEM = "*S-1-5-18"
SID_ADMINISTRATORS = "*S-1-5-32-544"
DEFAULT_HELPER_ACCOUNT = r"NT AUTHORITY\LocalService"
DEFAULT_HELPER_SID = "S-1-5-19"
DEFAULT_BACKEND_ACCOUNT = r"NT AUTHORITY\NetworkService"
DEFAULT_BACKEND_SID = "S-1-5-20"


class ProvisionError(RuntimeError):
    pass


def _psql_admin_password(data_dir: Path) -> str:
    path = data_dir / "config" / "pg_admin.env"
    if not path.is_file():
        raise ProvisionError("pg_admin.env is missing")
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("PG_ADMIN_PASSWORD="):
            value = line.split("=", 1)[1].strip()
            if value:
                return value
    raise ProvisionError("PG_ADMIN_PASSWORD is empty")


def _database_url(settings_db_url: str, dbname: str) -> DbParams:
    from app.core.db_dump import DbParams

    base = DbParams.from_url(settings_db_url)
    return DbParams(base.host, base.port, dbname, base.user, base.password)


def _admin_params(data_dir: Path, settings_db_url: str) -> DbParams:
    from app.core.db_dump import DbParams

    base = DbParams.from_url(settings_db_url)
    password = _psql_admin_password(data_dir)
    return DbParams(base.host, base.port, "postgres", "postgres", password)


def _resolve_sid(account: str, fallback: str) -> str:
    if _SID_RE.fullmatch(account):
        return account
    if sys.platform != "win32":
        return fallback
    from app.business_backup import helper_winapi as win

    try:
        return win.account_sid(account)
    except OSError as exc:
        raise ProvisionError(f"cannot resolve account '{account}' to a SID") from exc


def _icacls_file(path: Path, grants: list[str]) -> None:
    if sys.platform != "win32":
        return
    subprocess.run(
        ["icacls", str(path), "/inheritance:r", "/grant:r", *grants],
        check=True,
        capture_output=True,
        text=True,
    )


def _provision_role(
    admin: DbParams,
    helper_role: str,
    owner_role: str,
    existing_password: str | None,
) -> str:
    import psycopg2
    from psycopg2 import sql
    from psycopg2 import errors as pg_errors

    if not _ROLE_RE.fullmatch(helper_role) or not _ROLE_RE.fullmatch(owner_role):
        raise ProvisionError("invalid role name")
    password = existing_password or secrets.token_urlsafe(32)
    conn = psycopg2.connect(
        host=admin.host,
        port=admin.port,
        dbname="postgres",
        user=admin.user,
        password=admin.password,
        connect_timeout=10,
    )
    conn.autocommit = True
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (owner_role,))
            if cur.fetchone() is None:
                raise ProvisionError(
                    f"application role '{owner_role}' does not exist; nothing changed"
                )
            cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (helper_role,))
            exists = cur.fetchone() is not None
            role_ident = sql.Identifier(helper_role)
            if not exists:
                cur.execute(
                    sql.SQL(
                        "CREATE ROLE {} LOGIN CREATEDB NOSUPERUSER NOCREATEROLE "
                        "PASSWORD %s"
                    ).format(role_ident),
                    (password,),
                )
            else:
                # Preserve the existing credential on upgrade/repair unless a
                # new one was explicitly generated for a missing config.
                if existing_password is None:
                    cur.execute(
                        sql.SQL(
                            "ALTER ROLE {} WITH LOGIN CREATEDB NOSUPERUSER "
                            "NOCREATEROLE PASSWORD %s"
                        ).format(role_ident),
                        (password,),
                    )
                else:
                    cur.execute(
                        sql.SQL(
                            "ALTER ROLE {} WITH LOGIN CREATEDB NOSUPERUSER "
                            "NOCREATEROLE"
                        ).format(role_ident)
                    )
            cur.execute(
                sql.SQL("GRANT CONNECT ON DATABASE postgres TO {}").format(
                    role_ident
                )
            )
            cur.execute(
                sql.SQL("GRANT {} TO {}").format(
                    sql.Identifier(owner_role), role_ident
                )
            )
    finally:
        conn.close()
    return password


def _write_json_protected(path: Path, payload: dict, grants: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(
        json.dumps(payload, sort_keys=True, indent=2) + "\n", encoding="utf-8"
    )
    os.replace(tmp, path)
    _icacls_file(path, grants)


def configure(
    *,
    data_dir: Path,
    database_url: str,
    pipe_name: str = DEFAULT_PIPE_NAME,
    owner_role: str = DEFAULT_OWNER_ROLE,
    helper_role: str = DEFAULT_HELPER_ROLE,
    helper_account: str = DEFAULT_HELPER_ACCOUNT,
    backend_account: str = DEFAULT_BACKEND_ACCOUNT,
    backend_exe: str,
    helper_exe: str,
    pg_port: int | None = None,
) -> dict:
    """Create/repair the helper role and protected config files."""
    from app.core.db_dump import DbParams

    data_dir = Path(data_dir)
    config_dir = data_dir / "config"
    logs_dir = data_dir / "helper_logs"
    config_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    client_path = config_dir / "restore_helper_client.json"
    server_path = config_dir / "restore_helper_server.json"
    key_path = config_dir / "restore_helper.key"

    # Keep existing key/password on upgrade so both sides stay in sync.
    key_hex = None
    if key_path.is_file():
        candidate = key_path.read_text(encoding="utf-8").strip()
        if re.fullmatch(r"[0-9a-f]{64}", candidate):
            key_hex = candidate
    key_needs_write = key_hex is None
    if key_hex is None:
        key_hex = secrets.token_hex(32)

    existing_password = None
    if server_path.is_file():
        try:
            existing = json.loads(server_path.read_text(encoding="utf-8"))
            value = (existing.get("db") or {}).get("password")
            if isinstance(value, str) and value:
                existing_password = value
        except (OSError, ValueError):
            existing_password = None

    admin = _admin_params(data_dir, database_url)
    password = _provision_role(admin, helper_role, owner_role, existing_password)

    helper_sid = _resolve_sid(helper_account, DEFAULT_HELPER_SID)
    backend_sid = _resolve_sid(backend_account, DEFAULT_BACKEND_SID)
    if helper_sid == backend_sid:
        raise ProvisionError(
            "helper and backend must not share the same Windows identity"
        )

    base = DbParams.from_url(database_url)
    port = pg_port or base.port
    destination_database = base.dbname
    if not re.fullmatch(r"[a-z][a-z0-9_]{0,62}", destination_database):
        raise ProvisionError("destination database name is invalid")

    if key_needs_write:
        key_path.write_text(key_hex + "\n", encoding="utf-8")
    _icacls_file(
        key_path,
        [
            f"{SID_SYSTEM}:F",
            f"{SID_ADMINISTRATORS}:F",
            f"*{backend_sid}:R",
            f"*{helper_sid}:R",
        ],
    )

    _write_json_protected(
        client_path,
        {
            "pipe_name": pipe_name,
            "key_file": str(key_path.resolve()),
            "server_exe": str(Path(helper_exe).resolve()),
            "timeout_seconds": 20,
        },
        [
            f"{SID_SYSTEM}:F",
            f"{SID_ADMINISTRATORS}:F",
            f"*{backend_sid}:R",
            f"*{helper_sid}:R",
        ],
    )

    audit_path = logs_dir / "restore_helper_audit.jsonl"
    _write_json_protected(
        server_path,
        {
            "pipe_name": pipe_name,
            "client_key_file": str(key_path.resolve()),
            "client_sid": backend_sid,
            "client_exe": str(Path(backend_exe).resolve()),
            "owner_role": owner_role,
            "destination_database": destination_database,
            "audit_log": str(audit_path.resolve()),
            "request_timeout_seconds": 15,
            "db": {
                "host": base.host,
                "port": port,
                "dbname": "postgres",
                "user": helper_role,
                "password": password,
            },
        },
        [
            f"{SID_SYSTEM}:F",
            f"{SID_ADMINISTRATORS}:F",
            f"*{helper_sid}:R",
        ],
    )

    # Audit directory: helper writes, administrators read; backend has no
    # access needed and gets none beyond the inherited data-root contract.
    if sys.platform == "win32":
        subprocess.run(
            [
                "icacls",
                str(logs_dir),
                "/inheritance:r",
                "/grant:r",
                f"{SID_SYSTEM}:(OI)(CI)F",
                f"{SID_ADMINISTRATORS}:(OI)(CI)F",
                f"*{helper_sid}:(OI)(CI)M",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        if audit_path.exists():
            _icacls_file(
                audit_path,
                [
                    f"{SID_SYSTEM}:F",
                    f"{SID_ADMINISTRATORS}:F",
                    f"*{helper_sid}:M",
                ],
            )

    return {
        "helper_role": helper_role,
        "owner_role": owner_role,
        "pipe_name": pipe_name,
        "client_config": str(client_path),
        "server_config": str(server_path),
    }


def _winsw(action: str, install_dir: Path, exe_name: str) -> int:
    exe = install_dir / exe_name
    if not exe.is_file():
        return 0
    try:
        # Do not decode wrapper output: WinSW may emit localized bytes that
        # are not valid in the process ANSI code page.  Decoding must never
        # turn a successful service stop/uninstall into an exception.
        completed = subprocess.run(
            [str(exe), action],
            cwd=str(install_dir),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=120,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return 1
    return completed.returncode


def install_service(
    *,
    install_dir: Path,
    exe_name: str = "KlickPOSRestoreHelper.exe",
    wrapper_source: Path | None = None,
    xml_script: Path | None = None,
    data_dir: Path | None = None,
    pg_service: str = "",
    helper_account: str = DEFAULT_HELPER_ACCOUNT,
    python_exe: str = "",
) -> None:
    """Register/upgrade/repair the helper Windows service.

    Idempotent: stops, unregisters and registers again with the current
    configuration.  Never throws for service state problems that do not
    affect data; the caller logs and keeps the POS available.
    """
    install_dir = Path(install_dir)
    exe = install_dir / exe_name
    if wrapper_source and not exe.exists():
        shutil.copy2(wrapper_source, exe)
    if not exe.is_file():
        raise ProvisionError("helper service wrapper is missing")
    if xml_script and data_dir is not None:
        xml_out = install_dir / "KlickPOSRestoreHelper.xml"
        cmd = [
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(xml_script),
            "-OutFile",
            str(xml_out),
            "-InstallDir",
            str(install_dir),
            "-DataDir",
            str(data_dir),
            "-PythonExe",
            python_exe or sys.executable,
            "-ServiceAccount",
            helper_account,
        ]
        if pg_service:
            cmd += ["-PgService", pg_service]
        completed = subprocess.run(
            cmd, capture_output=True, text=True, timeout=120, check=False
        )
        if completed.returncode != 0:
            raise ProvisionError("helper service XML could not be rendered")
    _winsw("stop", install_dir, exe_name)
    _winsw("uninstall", install_dir, exe_name)
    if _winsw("install", install_dir, exe_name) != 0:
        raise ProvisionError("helper service could not be registered")
    _winsw("start", install_dir, exe_name)


def uninstall_service(install_dir: Path, exe_name: str = "KlickPOSRestoreHelper.exe") -> None:
    install_dir = Path(install_dir)
    _winsw("stop", install_dir, exe_name)
    uninstall_rc = _winsw("uninstall", install_dir, exe_name)
    service_name = Path(exe_name).stem
    # Best-effort idempotent cleanup if the wrapper could not unregister the
    # service (for example a wrapper file already removed or locked).
    for action in ("stop", "delete"):
        try:
            subprocess.run(
                ["sc.exe", action, service_name],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=30,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        if action == "stop":
            # Give the service control manager a moment to stop the wrapper
            # and release the executable image.
            for _ in range(40):
                probe = subprocess.run(
                    ["sc.exe", "query", service_name],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=10,
                    check=False,
                )
                if probe.returncode != 0:
                    break
                time.sleep(0.25)
    exe = install_dir / exe_name
    xml = install_dir / "KlickPOSRestoreHelper.xml"
    for path in (exe, xml):
        for _ in range(40):
            try:
                if path.is_file():
                    path.unlink()
                break
            except FileNotFoundError:
                break
            except OSError:
                time.sleep(0.25)
    if uninstall_rc not in (0, 1060) and exe.is_file():
        # The service is gone, but the wrapper file is still present.  This
        # is a cleanup warning, not a reason to fail uninstall.
        return


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.business_backup.helper_provision"
    )
    parser.add_argument("--action", choices=["configure", "uninstall"], default="configure")
    parser.add_argument("--data-dir", required=True)
    parser.add_argument("--install-dir", default="")
    parser.add_argument("--database-url", default="")
    parser.add_argument("--backend-exe", default="")
    parser.add_argument("--helper-exe", default="")
    parser.add_argument("--pg-port", type=int, default=0)
    parser.add_argument("--pg-service", default="")
    parser.add_argument("--helper-account", default=DEFAULT_HELPER_ACCOUNT)
    parser.add_argument("--backend-account", default=DEFAULT_BACKEND_ACCOUNT)
    parser.add_argument("--pipe-name", default=DEFAULT_PIPE_NAME)
    parser.add_argument("--wrapper-source", default="")
    parser.add_argument("--xml-script", default="")
    args = parser.parse_args(argv)
    try:
        if args.action == "uninstall":
            uninstall_service(Path(args.install_dir or "."))
            print(json.dumps({"ok": True, "action": "uninstall"}))
            return 0
        database_url = args.database_url or os.environ.get("DATABASE_URL", "")
        if not database_url:
            env_path = Path(args.data_dir) / "config" / ".env"
            if env_path.is_file():
                for line in env_path.read_text(encoding="utf-8").splitlines():
                    if line.startswith("DATABASE_URL="):
                        database_url = line.split("=", 1)[1].strip()
                        break
        if not database_url:
            raise ProvisionError("database URL is required")
        result = configure(
            data_dir=Path(args.data_dir),
            database_url=database_url,
            pipe_name=args.pipe_name,
            helper_account=args.helper_account,
            backend_account=args.backend_account,
            backend_exe=args.backend_exe,
            helper_exe=args.helper_exe,
            pg_port=args.pg_port or None,
        )
        if args.install_dir:
            install_service(
                install_dir=Path(args.install_dir),
                wrapper_source=Path(args.wrapper_source) if args.wrapper_source else None,
                xml_script=Path(args.xml_script) if args.xml_script else None,
                data_dir=Path(args.data_dir),
                pg_service=args.pg_service,
                helper_account=args.helper_account,
            )
        print(json.dumps({"ok": True, **result}))
        return 0
    except Exception as exc:  # noqa: BLE001 - no secrets in output
        print(
            json.dumps(
                {"ok": False, "error": f"{type(exc).__name__}: {str(exc)[:300]}"}
            ),
            file=sys.stderr,
        )
        return 1


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
