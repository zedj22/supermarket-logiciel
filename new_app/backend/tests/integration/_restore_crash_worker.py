"""Subprocess worker for restore crash-injection tests.

Runs ONE real restore against an isolated scratch PostgreSQL database and
kills the process with ``os._exit(42)`` at a requested transition.  The
parent test then starts a fresh service (restart recovery) and verifies
the destination database and business assets are safe.

Configuration is passed as JSON in ``KPOS_CRASH_CONFIG`` (never secrets
from Production; only scratch DB credentials from the test).
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

# Make the backend root importable when this file is run as a script.
_BACKEND_ROOT = Path(__file__).resolve().parents[2]
if str(_BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(_BACKEND_ROOT))

from app.business_backup import crypto
from app.business_backup.gateway import PostgresGateway
from app.business_backup.journal import RestoreJournal
from app.business_backup.service import BusinessBackupService
from app.core.db_dump import DbParams

CRASH_EXIT_CODE = 42


def _crash() -> None:
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(CRASH_EXIT_CODE)


def main() -> int:
    config = json.loads(os.environ["KPOS_CRASH_CONFIG"])
    point = config["crash_point"]
    crypto.DEFAULT_SCRYPT_N = 2**12
    params = DbParams.from_url(config["database_url"])
    gateway = PostgresGateway(params, timeout=180)
    backup_dir = Path(config["backup_dir"])
    assets_dir = Path(config["assets_dir"])
    dbname = params.dbname
    service = BusinessBackupService(
        gateway=gateway,
        backup_dir=backup_dir,
        assets_dir=assets_dir,
    )

    # Crash immediately AFTER a journal state was persisted.
    real_start = RestoreJournal.start
    real_update = RestoreJournal.update

    def start(self, fields):
        result = real_start(self, fields)
        if point == f"after_state:{result.get('state')}":
            _crash()
        return result

    def update(self, state, **fields):
        result = real_update(self, state, **fields)
        if point == f"after_state:{state}":
            _crash()
        return result

    RestoreJournal.start = start  # type: ignore[method-assign]
    RestoreJournal.update = update  # type: ignore[method-assign]

    # Crash around the physical database rename transitions.
    real_rename = gateway.rename_database

    def rename(old, new):
        if old == dbname and new.startswith("kpos_prev_"):
            if point == "after_state:destination_renamed":
                # State already written; crash before the rename call.
                _crash()
            real_rename(old, new)
            if point == "after_destination_rename":
                _crash()
            return
        if old.startswith("kpos_restore_") and new == dbname:
            if point == "after_state:new_database_activated":
                _crash()
            real_rename(old, new)
            if point == "after_activation_rename":
                _crash()
            return
        real_rename(old, new)

    gateway.rename_database = rename  # type: ignore[method-assign]

    # Crash during the business-assets swap (os.replace is used by the
    # journal too, so match the exact asset paths).
    real_replace = os.replace

    def replace(src, dst):
        result = real_replace(src, dst)
        src_s = str(src)
        dst_s = str(dst)
        if str(assets_dir) == src_s and ".previous_" in dst_s:
            if point == "during_assets_old_moved":
                _crash()
        if ".staging_" in src_s and dst_s == str(assets_dir):
            if point == "during_assets_staging_swapped":
                _crash()
        return result

    os.replace = replace  # type: ignore[assignment]

    result = service.restore_file(
        Path(config["backup_file"]),
        password=config["password"],
        confirm=True,
    )
    print(json.dumps({"restored": result.get("restored")}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
