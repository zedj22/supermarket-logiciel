"""Offline restore / inspect tool for ``.kposbackup`` files.

Use this when the backend's database role cannot create an isolated
temporary database (production ``app_user`` without CREATEDB):

1. stop the KlickPOS backend service (maintenance window);
2. run this tool with an administrative PostgreSQL URL and the backup
   file/password;
3. the tool uses the same verified restore engine (isolated temp DB,
   verification, ownership/permission preservation, database-name switch,
   previous DB preserved) and writes the same crash-recovery journal;
4. start the backend service again — startup recovery resolves an
   interrupted restore before serving.

Security notes:

* Prefer ``KPOS_RESTORE_ADMIN_URL`` (environment) or an interactive prompt
  over ``--database-url`` so the admin credential is not visible in the
  process list.  The password can come from ``KPOS_BACKUP_PASSWORD``, an
  interactive prompt, or ``--password-file``; ``--password`` is kept only
  for backwards compatibility.
* Credentials and the backup password are never logged or included in
  output.  Only the verified, password-authenticated ``.kposbackup``
  archive is restored into an internally generated ``kpos_restore_*``
  database; no arbitrary SQL or database name is accepted from the caller.
* After an offline restore the destination's database/schema/table
  ownership and explicit ACLs are re-applied to the restored database.
* The tool uses the same package and never touches license/trial state.

Example::

    set KPOS_RESTORE_ADMIN_URL=postgresql://postgres@127.0.0.1:5432/postgres
    python -m app.business_backup.cli restore ^
        --backup-file D:\\backup\\shop.kposbackup --confirm
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from app.business_backup.gateway import GatewayError, PostgresGateway
from app.business_backup.service import BusinessBackupService
from app.core.db_dump import DbParams
from app.core.exceptions import AppError

ADMIN_URL_ENV = "KPOS_RESTORE_ADMIN_URL"
BACKUP_PASSWORD_ENV = "KPOS_BACKUP_PASSWORD"


def _password(args: argparse.Namespace) -> str:
    if args.password_file:
        path = Path(args.password_file)
        if not path.is_file():
            raise ValueError("password file not found")
        return path.read_text(encoding="utf-8").strip()
    if args.password:
        return args.password
    env_value = os.environ.get(BACKUP_PASSWORD_ENV, "")
    if env_value:
        return env_value
    return getpass.getpass("Backup password: ")


def _database_url(args: argparse.Namespace) -> str:
    if args.database_url:
        return args.database_url
    return os.environ.get(ADMIN_URL_ENV, "").strip()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python -m app.business_backup.cli",
        description="Inspect or safely restore a .kposbackup file.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    for name in ("inspect", "restore"):
        cmd = sub.add_parser(name)
        cmd.add_argument("--backup-file", required=True)
        cmd.add_argument(
            "--database-url",
            default="",
            help=(
                f"Administrative PostgreSQL URL (prefer {ADMIN_URL_ENV} "
                "in the environment; never logged)"
            ),
        )
        cmd.add_argument(
            "--password",
            default="",
            help=(
                "Backup password (prefer --password-file or "
                f"{BACKUP_PASSWORD_ENV}; deprecated: visible in process list)"
            ),
        )
        cmd.add_argument("--password-file", default="")
        cmd.add_argument("--backup-dir", default="")
        cmd.add_argument("--assets-dir", default="")
        if name == "restore":
            cmd.add_argument(
                "--confirm",
                action="store_true",
                help="Required: confirms full replacement of destination data",
            )
    return parser


def _fail(code: str, message: str) -> int:
    print(
        json.dumps({"ok": False, "code": code, "message": message}, indent=2),
        flush=True,
    )
    return 1


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    path = Path(args.backup_file).expanduser()
    if not path.is_file():
        print(f"backup file not found: {path}", file=sys.stderr)
        return 2
    try:
        password = _password(args)
    except (OSError, ValueError) as exc:
        print(f"backup password could not be read: {exc}", file=sys.stderr)
        return 2
    database_url = _database_url(args)
    gateway = None
    if database_url:
        try:
            params = DbParams.from_url(database_url)
        except ValueError:
            print("the database URL is not a valid PostgreSQL URL", file=sys.stderr)
            return 2
        gateway = PostgresGateway(params)
    service = BusinessBackupService(
        gateway=gateway,
        backup_dir=Path(args.backup_dir) if args.backup_dir else None,
        assets_dir=Path(args.assets_dir) if args.assets_dir else None,
    )
    try:
        if args.command == "inspect":
            result = service.inspect_file(path, password=password)
        else:
            result = service.restore_file(
                path, password=password, confirm=bool(args.confirm)
            )
    except AppError as exc:
        return _fail(exc.code or "BACKUP_ERROR", exc.message)
    except GatewayError as exc:
        return _fail("RESTORE_GATEWAY_ERROR", str(exc))
    except Exception as exc:  # noqa: BLE001 - never leak credentials in a traceback
        return _fail(
            "RESTORE_FAILED",
            f"the restore could not complete: {type(exc).__name__}: {str(exc)[:300]}",
        )
    print(json.dumps(result, indent=2, default=str))
    return 0


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
