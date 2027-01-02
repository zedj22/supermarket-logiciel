"""Machine-wide trial ledger — one Free Trial per PC, across reinstall.

Why this module exists
----------------------
Phase L1 stored the only trial record in ``<LICENSE_STATE_DIR>/trial.state``
(``<DATA_DIR>/license``).  Deleting that directory — which is exactly what
the pre-hardening uninstaller did, and what a local user can do on any
install whose ACLs were stripped — made the next backend start create a
brand-new 10-day trial, indefinitely.

This module keeps a second, independent copy of the trial history on a
**fixed machine-wide path outside the application data root and outside the
installation tree**::

    %ProgramData%\\KlickPOS\\Licensing\\        (Windows, production default)
      hmac.key
      trial-ledger.state

The path does not depend on ``DATA_DIR`` and is never deleted by the
ordinary uninstaller, so uninstall → reinstall, repair, upgrade, data-folder
cleanup or a restored database cannot erase the fact that this PC already
used its trial.

Protection
----------
* ``StateStore`` envelope: atomic write + HMAC-SHA256 with its own
  per-machine key (``hmac.key``), DPAPI machine scope on Windows.  A file
  copied to another PC cannot be unsealed.
* ``machine_id``: SHA-256 of the Windows ``MachineGuid`` (stable across
  reboots, Windows updates, hostname changes and disk maintenance).  A
  ledger that does not match the current machine fails closed.
* The installer creates the directory with a protected DACL (SYSTEM and
  Administrators Full, the service account Modify, no ordinary users).

Honest limitation
-----------------
A local administrator can delete the whole ledger directory (or re-image
the PC).  That is equivalent to destroying all local state and is the same
accepted boundary as the rest of the offline licensing design.
"""

from __future__ import annotations

import hashlib
import os
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from app.core.config import settings
from app.licensing.state_store import (
    StateFileCorruptedError,
    StateStore,
)

__all__ = [
    "LEDGER_STATE_NAME",
    "MachineTrialLedger",
    "current_machine_binding",
    "machine_binding_from_guid",
]

UTC = timezone.utc

#: Envelope name inside the machine ledger directory → ``trial-ledger.state``.
LEDGER_STATE_NAME = "trial-ledger"

#: Payload schema version.
_PAYLOAD_VERSION = 1

#: Exact stored field set — anything else is unreadable state.
_FIELDS = frozenset(
    {
        "v",
        "install_id",
        "first_launch_at",
        "last_seen_at",
        "max_seen_at",
        "trial_days",
        "machine_id",
    }
)

_MACHINE_ID_CONTEXT = b"supermarket-pro/machine-trial-ledger/v1"


def current_machine_binding() -> str:
    """Stable machine binding: SHA-256 of the Windows ``MachineGuid``.

    Deliberately uses only ``MachineGuid`` (not the hostname or the volume
    serial): a computer rename, a disk change or a Windows feature update
    must not invalidate trial history.  Returns ``""`` on a platform where
    the identifier does not exist (development/tests); DPAPI machine scope
    still binds the ledger on Windows.
    """
    if os.name != "nt":
        return ""
    try:
        from app.licensing.fingerprint import (
            HardwareIdentifierUnavailableError,
            WindowsHardwareInfoProvider,
            _normalize,
        )

        guid = _normalize("machine_guid", WindowsHardwareInfoProvider().machine_guid)
    except HardwareIdentifierUnavailableError:
        return ""
    except Exception:
        return ""
    return machine_binding_from_guid(guid)


def machine_binding_from_guid(guid: str) -> str:
    """Hash one normalised MachineGuid into the ledger machine binding."""
    return hashlib.sha256(_MACHINE_ID_CONTEXT + guid.encode("utf-8")).hexdigest()


def _as_utc(moment: datetime) -> datetime:
    if moment.tzinfo is None:
        return moment.replace(tzinfo=UTC)
    return moment.astimezone(UTC)


def _stamp(moment: datetime) -> str:
    return _as_utc(moment).replace(microsecond=0).isoformat()


def _parse_stamp(value: object, field: str) -> datetime:
    if not isinstance(value, str):
        raise StateFileCorruptedError(f"trial-ledger: {field} is missing or not a string")
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError as exc:
        raise StateFileCorruptedError(
            f"trial-ledger: {field} is not an ISO-8601 timestamp"
        ) from exc
    if parsed.tzinfo is None:
        raise StateFileCorruptedError(f"trial-ledger: {field} is timezone-naive")
    return parsed.astimezone(UTC)


class MachineTrialLedger:
    """Per-machine record of the one Free Trial this PC has ever started.

    Parameters
    ----------
    directory:
        Ledger directory (defaults to ``settings.MACHINE_LICENSE_LEDGER_DIR``).
    store:
        Explicit `StateStore` (tests inject a plain store).
    machine_id:
        Override for the current machine binding (tests use two values to
        simulate two different PCs).  ``None`` means "compute it".
    """

    def __init__(
        self,
        directory: str | Path | None = None,
        *,
        store: StateStore | None = None,
        machine_id: str | None = None,
    ) -> None:
        if store is None:
            root = Path(
                directory
                if directory is not None
                else settings.MACHINE_LICENSE_LEDGER_DIR
            )
            if str(root) in ("", "."):
                raise ValueError("machine ledger directory must be a real path")
            self._ensure_directory(root)
            store = StateStore(root)
        self._store = store
        self._machine_id = (
            current_machine_binding() if machine_id is None else machine_id
        )

    @classmethod
    def from_settings(cls, **kwargs: Any) -> MachineTrialLedger:
        return cls(directory=settings.MACHINE_LICENSE_LEDGER_DIR, **kwargs)

    @property
    def directory(self) -> Path:
        return self._store.root

    @property
    def state_path(self) -> Path:
        return self._store.path_for(LEDGER_STATE_NAME)

    @property
    def key_path(self) -> Path:
        return self._store.key_path

    @property
    def machine_id(self) -> str:
        return self._machine_id

    # ------------------------------------------------------------------
    # public API
    # ------------------------------------------------------------------
    def load(self) -> dict[str, Any] | None:
        """Return the validated ledger record, ``None`` when absent.

        Raises `StateFileCorruptedError` when a record exists but cannot be
        trusted (bad HMAC, tampered payload, machine mismatch, bad fields).
        Missing is *not* corrupt — a genuinely new PC has no ledger yet.
        """
        payload = self._store.read(LEDGER_STATE_NAME)
        if payload is None:
            return None
        return self._validate(payload)

    def save(self, record: dict[str, Any]) -> None:
        """Atomically write a validated record."""
        validated = self._validate(record)
        self._store.write(LEDGER_STATE_NAME, validated)

    # ------------------------------------------------------------------
    # internals
    # ------------------------------------------------------------------
    def _validate(self, payload: object) -> dict[str, Any]:
        if not isinstance(payload, dict) or set(payload) != _FIELDS:
            raise StateFileCorruptedError("trial-ledger: payload is not a recognized record")
        if payload.get("v") != _PAYLOAD_VERSION:
            raise StateFileCorruptedError("trial-ledger: unsupported version")

        install_id = payload.get("install_id")
        if not isinstance(install_id, str):
            raise StateFileCorruptedError("trial-ledger: install_id is missing")
        try:
            uuid.UUID(install_id)
        except ValueError as exc:
            raise StateFileCorruptedError("trial-ledger: install_id is not a UUID") from exc

        first = _parse_stamp(payload.get("first_launch_at"), "first_launch_at")
        last = _parse_stamp(payload.get("last_seen_at"), "last_seen_at")
        max_seen = _parse_stamp(payload.get("max_seen_at"), "max_seen_at")
        if not first <= last <= max_seen:
            raise StateFileCorruptedError("trial-ledger: timestamps out of order")

        trial_days = payload.get("trial_days")
        if type(trial_days) is not int or not 1 <= trial_days <= 3650:
            raise StateFileCorruptedError("trial-ledger: trial_days is invalid")

        machine_id = payload.get("machine_id")
        if not isinstance(machine_id, str):
            raise StateFileCorruptedError("trial-ledger: machine_id is missing")
        if machine_id != self._machine_id:
            raise StateFileCorruptedError("trial-ledger: record belongs to another machine")

        return {
            "v": _PAYLOAD_VERSION,
            "install_id": install_id,
            "first_launch_at": _stamp(first),
            "last_seen_at": _stamp(last),
            "max_seen_at": _stamp(max_seen),
            "trial_days": trial_days,
            "machine_id": machine_id,
        }

    @staticmethod
    def _ensure_directory(root: Path) -> None:
        """Create the ledger directory lazily.

        ACLs are applied by the installer (`grant_data_dir_acl.ps1` creates
        ``%ProgramData%/KlickPOS/Licensing`` with a protected DACL before the
        service starts), never by an unprivileged runtime process.
        """
        if not root.is_dir():
            root.mkdir(parents=True, exist_ok=True)


def ledger_record(
    *,
    install_id: str,
    first_launch_at: datetime,
    last_seen_at: datetime,
    max_seen_at: datetime,
    trial_days: int,
    machine_id: str,
) -> dict[str, Any]:
    """Build a ledger payload dict (used by `TrialManager`)."""
    return {
        "v": _PAYLOAD_VERSION,
        "install_id": install_id,
        "first_launch_at": _stamp(first_launch_at),
        "last_seen_at": _stamp(last_seen_at),
        "max_seen_at": _stamp(max_seen_at),
        "trial_days": int(trial_days),
        "machine_id": machine_id,
    }
