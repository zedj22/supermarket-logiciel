"""Persistent, crash-safe journal for the restore switch window.

A restore replaces the live database and business-assets directory in a
short window that PostgreSQL cannot wrap in one transaction.  The journal
records the exact step that was reached, on disk, before every
irreversible action.  After a process crash or service restart the startup
recovery reads the journal and the real PostgreSQL/filesystem state and
either:

* rolls the destination back to its preserved original database and
  assets (idempotent), or
* stops safely in ``rollback_required`` when the state is ambiguous —
  preserving both databases and both asset directories.

The journal never stores passwords, encryption keys or database
credentials.  Writes are atomic (temporary file + fsync + replace).
"""

from __future__ import annotations

import json
import os
import re
import uuid
from datetime import datetime, timezone
from pathlib import Path

from app.core.exceptions import BusinessRuleError

JOURNAL_FILENAME = "restore_journal.json"

#: Explicit states.  The first block is the required documented lifecycle;
#: ``assets_swap_started`` / ``assets_swapped`` apply the same protection
#: to the business-assets directory swap.
PREFLIGHT_COMPLETED = "preflight_completed"
SAFETY_BACKUP_CREATED = "safety_backup_created"
TEMPORARY_DATABASE_RESTORED = "temporary_database_restored"
TEMPORARY_DATABASE_VERIFIED = "temporary_database_verified"
DESTINATION_RENAMED = "destination_renamed"
NEW_DATABASE_ACTIVATED = "new_database_activated"
POST_SWITCH_VERIFIED = "post_switch_verified"
ASSETS_SWAP_STARTED = "assets_swap_started"
ASSETS_SWAPPED = "assets_swapped"
COMPLETED = "completed"
ROLLBACK_REQUIRED = "rollback_required"
ROLLED_BACK = "rolled_back"

RESTORE_STATES = frozenset(
    {
        PREFLIGHT_COMPLETED,
        SAFETY_BACKUP_CREATED,
        TEMPORARY_DATABASE_RESTORED,
        TEMPORARY_DATABASE_VERIFIED,
        DESTINATION_RENAMED,
        NEW_DATABASE_ACTIVATED,
        POST_SWITCH_VERIFIED,
        ASSETS_SWAP_STARTED,
        ASSETS_SWAPPED,
        COMPLETED,
        ROLLBACK_REQUIRED,
        ROLLED_BACK,
    }
)

#: States before the destination database name was touched.
PRE_SWITCH_STATES = frozenset(
    {
        PREFLIGHT_COMPLETED,
        SAFETY_BACKUP_CREATED,
        TEMPORARY_DATABASE_RESTORED,
        TEMPORARY_DATABASE_VERIFIED,
    }
)

#: States in which the new database may already be live.
POST_SWITCH_STATES = frozenset(
    {
        NEW_DATABASE_ACTIVATED,
        POST_SWITCH_VERIFIED,
        ASSETS_SWAP_STARTED,
        ASSETS_SWAPPED,
    }
)

TERMINAL_STATES = frozenset({COMPLETED, ROLLED_BACK})

RESTORE_JOURNAL_INVALID = "RESTORE_JOURNAL_INVALID"
_TOKEN_RE = re.compile(r"^[0-9a-f]{12}$")


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _iso(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).isoformat()


def validate_restore_token(token: str) -> str:
    if not isinstance(token, str) or not _TOKEN_RE.fullmatch(token):
        raise BusinessRuleError(
            "The restore journal contains an invalid restore token.",
            code=RESTORE_JOURNAL_INVALID,
        )
    return token


class RestoreJournal:
    """Atomic JSON journal stored beside the backup files."""

    def __init__(self, directory: Path) -> None:
        self._directory = Path(directory)

    @property
    def path(self) -> Path:
        return self._directory / JOURNAL_FILENAME

    def exists(self) -> bool:
        return self.path.is_file()

    def load(self) -> dict | None:
        if not self.path.exists():
            return None
        try:
            raw = self.path.read_text(encoding="utf-8")
            record = json.loads(raw)
        except (OSError, ValueError) as exc:
            raise BusinessRuleError(
                "The restore journal exists but cannot be read.",
                details={"reason": str(exc)[:300]},
                code=RESTORE_JOURNAL_INVALID,
            ) from exc
        if not isinstance(record, dict):
            raise BusinessRuleError(
                "The restore journal is malformed.", code=RESTORE_JOURNAL_INVALID
            )
        state = record.get("state")
        if state not in RESTORE_STATES:
            raise BusinessRuleError(
                f"The restore journal has an unknown state: {state!r}",
                code=RESTORE_JOURNAL_INVALID,
            )
        if not isinstance(record.get("restore_id"), str) or not record["restore_id"]:
            raise BusinessRuleError(
                "The restore journal has no restore id.",
                code=RESTORE_JOURNAL_INVALID,
            )
        return record

    def start(self, fields: dict) -> dict:
        """Begin a new journal, replacing any terminal previous record."""
        now = _iso(_utc_now())
        record = {
            "restore_id": uuid.uuid4().hex,
            "created_at": now,
            "updated_at": now,
            **fields,
        }
        self._validate_for_write(record)
        self._write(record)
        return record

    def update(self, state: str, **fields) -> dict:
        current = self.load()
        if current is None:
            raise BusinessRuleError(
                "The restore journal is missing; cannot record restore progress.",
                code=RESTORE_JOURNAL_INVALID,
            )
        current.update(fields)
        current["state"] = state
        current["updated_at"] = _iso(_utc_now())
        self._validate_for_write(current)
        self._write(current)
        return current

    def update_fields(self, **fields) -> dict:
        """Update fields while keeping the current state unchanged."""
        current = self.load()
        if current is None:
            raise BusinessRuleError(
                "The restore journal is missing; cannot record restore progress.",
                code=RESTORE_JOURNAL_INVALID,
            )
        current.update(fields)
        current["updated_at"] = _iso(_utc_now())
        self._validate_for_write(current)
        self._write(current)
        return current

    @staticmethod
    def _validate_for_write(record: dict) -> None:
        if record.get("state") not in RESTORE_STATES:
            raise BusinessRuleError(
                "Invalid restore journal state.", code=RESTORE_JOURNAL_INVALID
            )
        if not isinstance(record.get("restore_id"), str) or not record["restore_id"]:
            raise BusinessRuleError(
                "Invalid restore journal id.", code=RESTORE_JOURNAL_INVALID
            )

    def _write(self, record: dict) -> None:
        self._directory.mkdir(parents=True, exist_ok=True)
        temp = self.path.with_name(f".{JOURNAL_FILENAME}.{os.getpid()}.tmp")
        payload = json.dumps(record, sort_keys=True, indent=2, ensure_ascii=False)
        try:
            with temp.open("w", encoding="utf-8", newline="\n") as handle:
                handle.write(payload)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temp, self.path)
        finally:
            if temp.exists():
                try:
                    temp.unlink()
                except OSError:
                    pass
        self._fsync_directory()

    def _fsync_directory(self) -> None:
        """Best effort directory fsync; not supported on Windows."""
        try:
            fd = os.open(str(self._directory), os.O_RDONLY)
        except OSError:
            return
        try:
            os.fsync(fd)
        except OSError:
            pass
        finally:
            os.close(fd)
