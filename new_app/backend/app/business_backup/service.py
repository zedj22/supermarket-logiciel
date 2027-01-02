"""Complete business backup and safe cross-PC restore service.

Isolation rules implemented here:

* **Backup is read-only** against business data: one consistent
  ``pg_dump`` snapshot shared with the row-count/fingerprint reads.
  Credential tables (``auth_sessions``, ``devices``) are schema-only.
* **Restore never edits the live data in place.**  It verifies the
  package, takes a verified safety backup of the destination, restores
  into a new isolated temporary database, verifies schema, tables,
  counts, fingerprints, foreign keys, sequences and assets, and only
  then switches the database name under a controlled maintenance gate.
  Any failure leaves the destination database in place.
* **License independence**: no hardware fingerprint, license state,
  activation token or secret is read or written.  License/trial state
  lives outside PostgreSQL and is never touched, so a restore works the
  same whether the source PC was activated or not.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import struct
import threading
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

import structlog

from app.core.config import BACKEND_ROOT, settings
from app.core.exceptions import BusinessRuleError, NotFoundError, ValidationError

from . import format as backup_format
from .catalog import (
    EXCLUDED_DATA_TABLES,
    PREVIEW_TABLES,
    REQUIRED_TABLES,
)
from .crypto import CORRUPT_ARCHIVE, validate_password
from .gateway import GatewayError, PostgresGateway
from .helper_client import load_configured_client
from .helper_protocol import (
    ERR_HELPER_UNAVAILABLE as HELPER_UNAVAILABLE_CODE,
    HelperError,
)
from .journal import (
    ASSETS_SWAP_STARTED,
    ASSETS_SWAPPED,
    COMPLETED,
    DESTINATION_RENAMED,
    NEW_DATABASE_ACTIVATED,
    POST_SWITCH_STATES,
    POST_SWITCH_VERIFIED,
    PREFLIGHT_COMPLETED,
    PRE_SWITCH_STATES,
    RESTORE_JOURNAL_INVALID,
    ROLLBACK_REQUIRED,
    ROLLED_BACK,
    SAFETY_BACKUP_CREATED,
    TEMPORARY_DATABASE_RESTORED,
    TEMPORARY_DATABASE_VERIFIED,
    TERMINAL_STATES,
    RestoreJournal,
    validate_restore_token,
)
from .maintenance import GATE, OPERATION_LOCK, MaintenanceGate

logger = structlog.get_logger(__name__)

BACKUP_EXTENSION = ".kposbackup"
BACKUP_TYPE = "kpos_full_business_backup"
MAX_DESCRIPTION_LENGTH = 500
ID_PREFIX = "kpos_"

#: Stable refusal codes.
RESTORE_CONFIRMATION_REQUIRED = "RESTORE_CONFIRMATION_REQUIRED"
RESTORE_PRIVILEGE_REQUIRED = "RESTORE_PRIVILEGE_REQUIRED"
RESTORE_HELPER_UNAVAILABLE = "RESTORE_HELPER_UNAVAILABLE"
RESTORE_IN_PROGRESS = "RESTORE_IN_PROGRESS"
RESTORE_BUSY = "RESTORE_BUSY"
RESTORE_ACTIVE_TRANSACTIONS = "RESTORE_ACTIVE_TRANSACTIONS"
RESTORE_VERIFICATION_FAILED = "RESTORE_VERIFICATION_FAILED"
RESTORE_SWITCH_FAILED = "RESTORE_SWITCH_FAILED"
RESTORE_POST_SWITCH_FAILED = "RESTORE_POST_SWITCH_FAILED"
RESTORE_ASSETS_FAILED = "RESTORE_ASSETS_FAILED"
RESTORE_SAFETY_BACKUP_FAILED = "RESTORE_SAFETY_BACKUP_FAILED"
RESTORE_SCHEMA_UNSUPPORTED = "BACKUP_SCHEMA_UNSUPPORTED"
RESTORE_ROLLBACK_REQUIRED = "RESTORE_ROLLBACK_REQUIRED"
RESTORE_RECOVERY_REQUIRED = "RESTORE_RECOVERY_REQUIRED"
RESTORE_OWNERSHIP_FAILED = "RESTORE_OWNERSHIP_FAILED"
BACKUP_FAILED = "BACKUP_FAILED"


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _iso(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).isoformat()


def _clean_description(value: str | None) -> str:
    text = (value or "").strip()
    if len(text) > MAX_DESCRIPTION_LENGTH:
        raise ValidationError(
            f"The description must be at most {MAX_DESCRIPTION_LENGTH} "
            "characters.",
            details={"field": "description", "max_length": MAX_DESCRIPTION_LENGTH},
        )
    return text


def _preview_counts(tables: dict) -> dict:
    counts: dict[str, int | None] = {}
    for table, key in PREVIEW_TABLES:
        entry = tables.get(table)
        counts[key] = (
            int(entry["rows"])
            if isinstance(entry, dict) and entry.get("rows") is not None
            else (0 if entry is None else None)
        )
    return counts


@dataclass
class BusinessBackupInfo:
    id: int
    filename: str
    size: int
    created_at: str
    kind: str
    description: str
    app_version: str | None
    schema_revision: str | None
    backup_format_version: int
    encrypted: bool = True
    sha256: str | None = None
    asset_count: int = 0
    business_name: str = ""
    counts: dict = field(default_factory=dict)

    def as_dict(self) -> dict:
        return {
            "id": self.id,
            "filename": self.filename,
            "size": self.size,
            "created_at": self.created_at,
            "kind": self.kind,
            "description": self.description,
            "app_version": self.app_version,
            "schema_revision": self.schema_revision,
            "backup_format_version": self.backup_format_version,
            "encrypted": self.encrypted,
            "sha256": self.sha256,
            "asset_count": self.asset_count,
            "business_name": self.business_name,
            "counts": self.counts,
        }


class BusinessBackupService:
    """Filesystem catalogue + PostgreSQL gateway for ``.kposbackup``."""

    def __init__(
        self,
        *,
        gateway: PostgresGateway | None = None,
        backup_dir: Path | None = None,
        assets_dir: Path | None = None,
        audit_sink: Callable[[str, dict], None] | None = None,
        prepare_switch: Callable[[], None] | None = None,
        gate: MaintenanceGate = GATE,
        lock: threading.Lock = OPERATION_LOCK,
        restore_helper: object | None = None,
    ) -> None:
        self._gateway = gateway
        self._backup_dir = backup_dir
        self._assets_dir = assets_dir
        self._audit_sink = audit_sink
        self._prepare_switch = prepare_switch
        self._gate = gate
        self._lock = lock
        self._restore_helper = restore_helper

    # -- locations & dependencies -----------------------------------------

    @staticmethod
    def _runtime_root() -> Path:
        raw = (getattr(settings, "DATA_DIR", "") or "").strip()
        return Path(raw) if raw else Path(BACKEND_ROOT)

    @property
    def gateway(self) -> PostgresGateway:
        if self._gateway is None:
            self._gateway = PostgresGateway()
        return self._gateway

    @property
    def directory(self) -> Path:
        if self._backup_dir is not None:
            path = Path(self._backup_dir)
            if not path.is_absolute():
                path = self._runtime_root() / path
            return path
        return self._runtime_root() / "business_backups"

    @property
    def assets_directory(self) -> Path:
        if self._assets_dir is not None:
            path = Path(self._assets_dir)
            if not path.is_absolute():
                path = self._runtime_root() / path
            return path
        return self._runtime_root() / "data" / "business_assets"

    @property
    def restore_journal(self) -> RestoreJournal:
        return RestoreJournal(self.directory)

    # -- catalogue ---------------------------------------------------------

    def _read_info(self, path: Path) -> BusinessBackupInfo | None:
        try:
            header = backup_format.inspect_header(path)
        except ValidationError:
            return None
        if header.get("backup_type") != BACKUP_TYPE:
            return None
        try:
            return BusinessBackupInfo(
                id=int(header["id"]),
                filename=path.name,
                size=path.stat().st_size,
                created_at=str(header.get("created_at") or ""),
                kind=str(header.get("kind") or "backup"),
                description=str(header.get("description") or ""),
                app_version=header.get("app_version"),
                schema_revision=header.get("schema_revision"),
                backup_format_version=int(
                    header.get("format_version") or 1
                ),
                encrypted=bool(header.get("encrypted")),
                sha256=header.get("file_sha256"),
                asset_count=int(header.get("asset_count") or 0),
                business_name=str(header.get("business_name") or ""),
                counts=dict(header.get("counts") or {}),
            )
        except (KeyError, TypeError, ValueError):
            return None

    def list_backups(self) -> list[BusinessBackupInfo]:
        directory = self.directory
        if not directory.is_dir():
            return []
        entries = []
        for path in sorted(directory.glob(f"*{BACKUP_EXTENSION}")):
            info = self._read_info(path)
            if info is not None:
                entries.append(info)
        entries.sort(key=lambda entry: entry.id, reverse=True)
        return entries

    def _next_id(self) -> int:
        ids = [entry.id for entry in self.list_backups()]
        if self.directory.is_dir():
            for path in self.directory.glob(f"*{BACKUP_EXTENSION}"):
                try:
                    header = backup_format.inspect_header(path)
                    ids.append(int(header.get("id") or 0))
                except (ValidationError, TypeError, ValueError):
                    continue
        return max(ids, default=0) + 1

    def get_path(self, backup_id: int) -> tuple[Path, BusinessBackupInfo]:
        for entry in self.list_backups():
            if entry.id == backup_id:
                return self.directory / entry.filename, entry
        raise NotFoundError(f"backup {backup_id} does not exist")

    # -- assets ------------------------------------------------------------

    def _collect_assets(self) -> list[tuple[str, Path]]:
        root = self.assets_directory
        if not root.is_dir():
            return []
        entries: list[tuple[str, Path]] = []
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames[:] = sorted(
                name
                for name in dirnames
                if not os.path.islink(os.path.join(dirpath, name))
            )
            for name in sorted(filenames):
                full = Path(dirpath) / name
                if full.is_symlink() or not full.is_file():
                    continue
                rel = full.relative_to(root).as_posix()
                entries.append((rel, full))
        return entries

    # -- create ------------------------------------------------------------

    def _build_backup_file(
        self,
        *,
        password: str,
        description: str,
        kind: str,
        destination_dir: Path,
    ) -> tuple[dict, Path]:
        backup_id = self._next_id()
        now = _utc_now()
        created = _iso(now)
        work = backup_format.new_work_dir()
        try:
            dump_path = work / "database.sql"
            snapshot = self.gateway.dump_database(
                dump_path, excluded_tables=EXCLUDED_DATA_TABLES
            )
            assets = self._collect_assets()
            tables = snapshot.get("tables") or {}
            business_name = self.gateway.business_name() or settings.STORE_NAME
            inner_manifest = {
                "app_version": settings.VERSION,
                "created_at": created,
                "source_timezone": settings.STORE_TIMEZONE,
                "business_name": business_name,
                "schema_revision": snapshot.get("schema_revision"),
                "pg_dump_version": snapshot.get("pg_dump_version"),
                "tables": tables,
                "excluded_data_tables": list(EXCLUDED_DATA_TABLES),
                "description": description,
                "kind": kind,
            }
            inner_zip = work / "inner.zip"
            completed = backup_format.build_inner_archive(
                inner_zip,
                dump_path=dump_path,
                manifest=inner_manifest,
                assets=assets,
            )
            counts = _preview_counts(tables)
            header_manifest = {
                "backup_type": BACKUP_TYPE,
                "backup_format_version": 1,
                "id": backup_id,
                "kind": kind,
                "description": description,
                "app_version": settings.VERSION,
                "schema_revision": snapshot.get("schema_revision"),
                "created_at": created,
                "source_timezone": settings.STORE_TIMEZONE,
                "business_name": business_name,
                "components": [
                    "database",
                    "business_assets",
                    "data_manifest",
                ],
                "counts": counts,
                "asset_count": completed.get("asset_count", 0),
            }
            suffix = "safety" if kind == "safety" else "backup"
            stem = f"kpos_{suffix}_{now:%Y%m%d_%H%M%S}_{backup_id}"
            final_path = destination_dir / f"{stem}{BACKUP_EXTENSION}"
            counter = 2
            while final_path.exists():
                final_path = destination_dir / f"{stem}_{counter}{BACKUP_EXTENSION}"
                counter += 1
            destination_dir.mkdir(parents=True, exist_ok=True)
            header = backup_format.write_backup_file(
                inner_zip,
                final_path,
                password=password,
                header_manifest=header_manifest,
            )
            # Integrity verification: decrypt and re-check every checksum
            verify_dir = backup_format.new_work_dir()
            try:
                opened = backup_format.open_backup_file(
                    final_path, password, verify_dir
                )
                if opened.manifest.get("database", {}).get("sha256") != (
                    completed["database"]["sha256"]
                ):
                    raise ValidationError(
                        "The backup integrity verification failed.",
                        code=BACKUP_FAILED,
                    )
            except Exception:
                final_path.unlink(missing_ok=True)
                raise
            finally:
                shutil.rmtree(verify_dir, ignore_errors=True)
            return header, final_path
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def create_backup(
        self,
        *,
        password: str,
        description: str = "",
        actor_id: str | None = None,
    ) -> BusinessBackupInfo:
        """Create one complete, encrypted, integrity-verified backup."""
        validate_password(password)
        description = _clean_description(description)
        if not self._lock.acquire(blocking=False):
            raise BusinessRuleError(
                "Another backup or restore operation is already running.",
                code=RESTORE_IN_PROGRESS,
            )
        try:
            header, path = self._build_backup_file(
                password=password,
                description=description,
                kind="backup",
                destination_dir=self.directory,
            )
            info = self._read_info(path)
            if info is None:
                path.unlink(missing_ok=True)
                raise ValidationError(
                    "The backup file could not be recorded.",
                    code=BACKUP_FAILED,
                )
            self._audit(
                "backup",
                {
                    "id": info.id,
                    "filename": info.filename,
                    "size": info.size,
                    "kind": "backup",
                    "description": description,
                    "actor_id": actor_id,
                    "schema_revision": header.get("schema_revision"),
                },
                rollback=lambda: path.unlink(missing_ok=True),
            )
            logger.info(
                "business_backup_created",
                id=info.id,
                filename=info.filename,
                size=info.size,
            )
            return info
        finally:
            self._lock.release()

    def _audit(
        self,
        action: str,
        details: dict,
        *,
        rollback: Callable[[], None] | None = None,
    ) -> None:
        if self._audit_sink is None:
            return
        try:
            self._audit_sink(action, details)
        except Exception as exc:  # noqa: BLE001
            logger.error("business_backup_audit_failed", action=action, error=str(exc))
            if rollback is not None:
                rollback()
                raise BusinessRuleError(
                    "The backup could not be recorded in the audit log.",
                    code=BACKUP_FAILED,
                ) from exc
            # After a successful restore the data is already replaced;
            # never report the restore itself as failed for an audit row.

    def _audit_best_effort(self, action: str, details: dict) -> None:
        if self._audit_sink is None:
            return
        try:
            self._audit_sink(action, details)
        except Exception as exc:  # noqa: BLE001
            logger.error(
                "business_backup_audit_failed", action=action, error=str(exc)
            )

    # -- inspect -----------------------------------------------------------

    def inspect_file(
        self,
        path: Path,
        *,
        password: str | None = None,
    ) -> dict:
        """Preview a ``.kposbackup`` file.

        Without a password only the plaintext manifest is returned.
        With a password the whole package is authenticated, decrypted and
        every checksum is verified before the preview is reported.
        """
        header = backup_format.inspect_header(path)
        if header.get("backup_type") != BACKUP_TYPE:
            raise ValidationError(
                "This file is not a KlickPOS business backup.",
                code=CORRUPT_ARCHIVE,
            )
        current_revision = None
        try:
            current_revision = self.gateway.current_revision()
        except Exception:  # noqa: BLE001 - preview must not need the DB
            current_revision = None
        backup_revision = header.get("schema_revision")
        compatible: bool | None = None
        migration_required = False
        warnings: list[str] = []
        if backup_revision and current_revision:
            if backup_revision == current_revision:
                compatible = True
            else:
                compatible = self.gateway.revision_is_ancestor(
                    str(backup_revision), str(current_revision)
                )
                migration_required = bool(compatible)
                if not compatible:
                    warnings.append(
                        "The backup schema revision is newer or not "
                        "compatible with this application version."
                    )
        elif not backup_revision:
            warnings.append(
                "The backup does not record a schema revision."
            )
        elif not current_revision:
            warnings.append(
                "The destination database schema revision could not be read."
            )

        result: dict = {
            "filename": path.name,
            "size": path.stat().st_size,
            "password_required": password is None,
            "password_verified": False,
            "valid": False,
            "format_version": header.get("format_version"),
            "app_version": header.get("app_version"),
            "schema_revision": backup_revision,
            "current_schema_revision": current_revision,
            "schema_compatible": compatible,
            "migration_required": migration_required,
            "created_at": header.get("created_at"),
            "source_timezone": header.get("source_timezone"),
            "business_name": header.get("business_name") or "",
            "description": header.get("description") or "",
            "kind": header.get("kind") or "backup",
            "asset_count": header.get("asset_count") or 0,
            "counts": header.get("counts") or {},
            "encrypted": bool(header.get("encrypted")),
            "warnings": warnings,
        }
        if password is None:
            return result
        if not password:
            raise ValidationError(
                "The backup password is required.", code="BACKUP_PASSWORD_REQUIRED"
            )
        work = backup_format.new_work_dir()
        try:
            opened = backup_format.open_backup_file(path, password, work)
            result["password_verified"] = True
            result["valid"] = True
            result["business_name"] = (
                opened.business_name or result["business_name"]
            )
            result["asset_count"] = len(opened.assets)
            result["description"] = str(
                opened.manifest.get("description") or ""
            )
            result["kind"] = str(opened.manifest.get("kind") or "backup")
            result["tables"] = {
                name: {
                    "rows": entry.get("rows"),
                    "included": entry.get("data_included", True),
                }
                for name, entry in sorted(
                    (opened.manifest.get("tables") or {}).items()
                )
            }
            result["counts"] = _preview_counts(
                opened.manifest.get("tables") or {}
            )
            result["excluded_data_tables"] = list(
                opened.manifest.get("excluded_data_tables") or []
            )
            result["source_timezone"] = (
                opened.manifest.get("source_timezone")
                or result["source_timezone"]
            )
            result["app_version"] = (
                opened.manifest.get("app_version") or result["app_version"]
            )
            result["created_at"] = (
                opened.manifest.get("created_at") or result["created_at"]
            )
        finally:
            shutil.rmtree(work, ignore_errors=True)
        return result

    # -- restore -----------------------------------------------------------

    def restore_file(
        self,
        path: Path,
        *,
        password: str,
        confirm: bool = False,
        actor_id: str | None = None,
    ) -> dict:
        """Safely replace the destination business data from a backup."""
        if not confirm:
            raise BusinessRuleError(
                "Restoring replaces the entire business database. Confirm "
                "explicitly after reviewing the backup summary.",
                details={"required_field": "confirm"},
                code=RESTORE_CONFIRMATION_REQUIRED,
            )
        if not password:
            raise ValidationError(
                "The backup password is required.",
                code="BACKUP_PASSWORD_REQUIRED",
            )
        gateway = self.gateway
        dbname = gateway.params.dbname
        restore_helper = None
        if not gateway.role_can_create_database():
            restore_helper = self._resolve_restore_helper()
            if restore_helper is None:
                raise BusinessRuleError(
                    "The database account used by the backend cannot create "
                    "the isolated temporary database needed for a safe "
                    "restore. Ask an administrator to run the offline "
                    "restore tool with a maintenance PostgreSQL account, "
                    "enable the local restore helper, or grant CREATEDB to "
                    "the application role. Nothing was changed.",
                    details={"required_privilege": "CREATEDB"},
                    code=RESTORE_PRIVILEGE_REQUIRED,
                )
            try:
                ping_result = restore_helper.ping()
                helper_dest = (
                    ping_result.get("destination_database")
                    if isinstance(ping_result, dict)
                    else None
                )
                if helper_dest not in (None, "", dbname):
                    raise HelperError(HELPER_UNAVAILABLE_CODE)
            except Exception as exc:  # noqa: BLE001 - fail closed
                raise BusinessRuleError(
                    "The local restore helper is unavailable or its "
                    "identity could not be verified. Nothing was changed.",
                    details={"helper": "unavailable"},
                    code=RESTORE_HELPER_UNAVAILABLE,
                ) from exc

        work = backup_format.new_work_dir()
        try:
            # Fail fast on a wrong password / damaged file BEFORE maintenance.
            opened = backup_format.open_backup_file(path, password, work)
            current_revision = gateway.current_revision(dbname)
            backup_revision = opened.schema_revision
            migration_required = False
            if not backup_revision:
                if current_revision:
                    raise ValidationError(
                        "The backup does not record its schema revision, so "
                        "compatibility cannot be verified.",
                        code=RESTORE_SCHEMA_UNSUPPORTED,
                    )
            elif backup_revision != current_revision:
                if not current_revision:
                    raise ValidationError(
                        "The destination schema revision could not be read.",
                        code=RESTORE_SCHEMA_UNSUPPORTED,
                    )
                if not gateway.revision_is_ancestor(
                    backup_revision, current_revision
                ):
                    raise ValidationError(
                        "This backup was created by a newer or incompatible "
                        "application schema and cannot be restored by this "
                        "build.",
                        details={
                            "backup_revision": backup_revision,
                            "current_revision": current_revision,
                        },
                        code=RESTORE_SCHEMA_UNSUPPORTED,
                    )
                migration_required = True

            if not self._lock.acquire(blocking=False):
                raise BusinessRuleError(
                    "Another backup or restore operation is already running.",
                    code=RESTORE_IN_PROGRESS,
                )
            try:
                try:
                    self._gate.enter(wait_seconds=15.0)
                except Exception as exc:  # noqa: BLE001
                    raise BusinessRuleError(
                        "Active business requests did not finish; the restore "
                        "did not start. Nothing was changed.",
                        code=RESTORE_BUSY,
                    ) from exc
                try:
                    return self._restore_under_maintenance(
                        gateway=gateway,
                        dbname=dbname,
                        opened=opened,
                        password=password,
                        work=work,
                        migration_required=migration_required,
                        current_revision=current_revision,
                        actor_id=actor_id,
                        backup_filename=path.name,
                        restore_helper=restore_helper,
                    )
                finally:
                    self._gate.leave()
            finally:
                self._lock.release()
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def _restore_under_maintenance(
        self,
        *,
        gateway: PostgresGateway,
        dbname: str,
        opened: backup_format.OpenedBackup,
        password: str,
        work: Path,
        migration_required: bool,
        current_revision: str | None,
        actor_id: str | None,
        backup_filename: str,
        restore_helper: object | None = None,
    ) -> dict:
        if not gateway.wait_for_no_active_transactions(dbname, wait_seconds=10.0):
            raise BusinessRuleError(
                "A business transaction is still in progress; the restore "
                "did not start. Nothing was changed.",
                code=RESTORE_ACTIVE_TRANSACTIONS,
            )

        token = uuid.uuid4().hex[:12]
        temp_db = f"kpos_restore_{token}"
        previous_db = f"kpos_prev_{token}"
        failed_db = f"kpos_failed_{token}"
        expected_tables = opened.manifest.get("tables") or {}
        compare_fingerprints = not migration_required
        assets_dir = self.assets_directory
        previous_assets_candidate = assets_dir.with_name(
            f"{assets_dir.name}.previous_{token}"
        )
        staging_assets_candidate = assets_dir.with_name(
            f"{assets_dir.name}.staging_{token}"
        )
        assets_had_previous = assets_dir.exists()

        journal = self.restore_journal
        active_record = journal.load()
        if active_record is not None and active_record.get("state") not in TERMINAL_STATES:
            raise BusinessRuleError(
                "A previous restore journal is still active; recovery must "
                "complete before a new restore can start. Nothing was changed.",
                code=RESTORE_RECOVERY_REQUIRED,
            )

        journal.start(
            {
                "state": PREFLIGHT_COMPLETED,
                "backup_filename": backup_filename,
                "destination_db": dbname,
                "temp_db": temp_db,
                "previous_db": previous_db,
                "failed_db": failed_db,
                "token": token,
                "schema_revision": current_revision,
                "migration_required": migration_required,
                "expected_tables": expected_tables,
                "assets_dir": str(assets_dir.resolve()),
                "assets_had_previous": assets_had_previous,
                "previous_assets_dir": str(previous_assets_candidate.resolve()),
                "staging_assets_dir": str(staging_assets_candidate.resolve()),
            }
        )

        safety_path: Path | None = None
        temp_created = False
        try:
            # 0. Preserve database ownership and explicit permissions.
            try:
                ownership = gateway.capture_ownership(dbname)
            except Exception as exc:  # noqa: BLE001
                raise BusinessRuleError(
                    "The destination database ownership and permissions could "
                    "not be read, so the restore was cancelled. Nothing was "
                    "changed.",
                    details={"reason": str(exc)[:400]},
                    code=RESTORE_OWNERSHIP_FAILED,
                ) from exc

            # 1. Verified safety backup of the destination (before anything
            # changes).
            try:
                safety_header, safety_path = self._build_backup_file(
                    password=password,
                    description=(
                        "Safety backup of the destination before restore at "
                        f"{_iso(_utc_now())}"
                    ),
                    kind="safety",
                    destination_dir=self.directory,
                )
            except Exception as exc:  # noqa: BLE001
                raise BusinessRuleError(
                    "A safety backup of the current database could not be "
                    "taken, so the restore was cancelled. Nothing was changed.",
                    code=RESTORE_SAFETY_BACKUP_FAILED,
                ) from exc
            safety_verify_dir = backup_format.new_work_dir()
            try:
                safety_opened = backup_format.open_backup_file(
                    safety_path, password, safety_verify_dir
                )
                safety_ok = bool(
                    safety_opened.manifest.get("database", {}).get("sha256")
                )
                if not safety_ok:
                    raise ValidationError(
                        "The safety backup failed verification.",
                        code=RESTORE_SAFETY_BACKUP_FAILED,
                    )
            except Exception as exc:  # noqa: BLE001
                safety_path.unlink(missing_ok=True)
                raise BusinessRuleError(
                    "The safety backup of the destination failed verification, "
                    "so the restore was cancelled. Nothing was changed.",
                    code=RESTORE_SAFETY_BACKUP_FAILED,
                ) from exc
            finally:
                shutil.rmtree(safety_verify_dir, ignore_errors=True)
            journal.update(
                SAFETY_BACKUP_CREATED,
                safety_backup_id=int(safety_header["id"]),
                safety_backup_filename=safety_path.name,
            )

            # 2. Isolated temporary database.
            try:
                if restore_helper is not None:
                    create_result = restore_helper.create_restore_database(token)
                    expected_owner = str(
                        (ownership.get("database") or {}).get("owner") or ""
                    )
                    if str(create_result.get("database") or "") != temp_db:
                        raise HelperError(HELPER_UNAVAILABLE_CODE)
                    if expected_owner and create_result.get("owner") not in (
                        None,
                        expected_owner,
                    ):
                        raise HelperError(HELPER_UNAVAILABLE_CODE)
                else:
                    gateway.create_database(temp_db)
                temp_created = True
                gateway.restore_dump(temp_db, opened.dump_path)
                if migration_required:
                    gateway.migrate_database(temp_db)
                journal.update(TEMPORARY_DATABASE_RESTORED)
                verification = gateway.verify_database(
                    temp_db,
                    expected_tables=expected_tables,
                    required_tables=REQUIRED_TABLES,
                    compare_fingerprints=compare_fingerprints,
                )
            except HelperError as exc:
                raise BusinessRuleError(
                    "The local restore helper could not create the isolated "
                    "temporary database. The destination was not changed.",
                    details={"helper_error": exc.code},
                    code=RESTORE_HELPER_UNAVAILABLE,
                ) from exc
            except Exception as exc:  # noqa: BLE001
                raise BusinessRuleError(
                    "The backup could not be restored into the isolated "
                    "database and verified. The destination was not changed.",
                    details={"reason": str(exc)[:600]},
                    code=RESTORE_VERIFICATION_FAILED,
                ) from exc
            problems = self._verification_problems(
                verification,
                expected_revision=current_revision,
                migration_required=migration_required,
            )
            if problems:
                raise BusinessRuleError(
                    "The restored data failed integrity verification. The "
                    "destination was not changed.",
                    details={"problems": problems},
                    code=RESTORE_VERIFICATION_FAILED,
                )
            journal.update(TEMPORARY_DATABASE_VERIFIED)

            # 2b. Re-apply captured owners/ACLs to the verified temp DB, so
            # the application role keeps its exact access after the switch.
            try:
                gateway.apply_ownership(temp_db, ownership)
            except Exception as exc:  # noqa: BLE001
                raise BusinessRuleError(
                    "The destination database ownership and permissions could "
                    "not be preserved on the restored database. The "
                    "destination was not changed.",
                    details={"reason": str(exc)[:400]},
                    code=RESTORE_OWNERSHIP_FAILED,
                ) from exc

            # 3. Switch under maintenance: old -> previous, temp -> live.
            if not gateway.wait_for_no_active_transactions(
                dbname, wait_seconds=5.0
            ):
                raise BusinessRuleError(
                    "A business transaction started during the restore; the "
                    "switch was cancelled and the destination was not changed.",
                    code=RESTORE_ACTIVE_TRANSACTIONS,
                )
            journal.update(DESTINATION_RENAMED)
            try:
                gateway.terminate_connections(dbname)
                self._call_prepare_switch()
                self._rename_database(gateway, dbname, previous_db, restore_helper)
            except Exception as exc:  # noqa: BLE001
                raise BusinessRuleError(
                    "The database switch could not start; the destination "
                    "was not changed.",
                    details={"reason": str(exc)[:600]},
                    code=RESTORE_SWITCH_FAILED,
                ) from exc
            journal.update(NEW_DATABASE_ACTIVATED)
            try:
                self._rename_database(gateway, temp_db, dbname, restore_helper)
                temp_created = False
            except Exception as exc:  # noqa: BLE001
                # Put the original database back immediately.
                rollback_ok = self._rollback_switch(
                    gateway, dbname, previous_db, failed_db, restore_helper
                )
                raise BusinessRuleError(
                    "The database switch failed. "
                    + (
                        "The original destination database was restored."
                        if rollback_ok
                        else "CRITICAL: the original database could not be "
                        f"renamed back automatically; it is preserved as "
                        f"{previous_db}."
                    ),
                    details={"reason": str(exc)[:600]},
                    code=(
                        RESTORE_SWITCH_FAILED
                        if rollback_ok
                        else RESTORE_ROLLBACK_REQUIRED
                    ),
                ) from exc
            self._call_prepare_switch()

            # 4. Post-switch verification (new database is live).
            try:
                post = gateway.verify_database(
                    dbname,
                    expected_tables=expected_tables,
                    required_tables=REQUIRED_TABLES,
                    compare_fingerprints=compare_fingerprints,
                )
            except Exception as exc:  # noqa: BLE001
                post = {"connected": False, "error": str(exc)[:400]}
            post_problems = (
                ["database did not answer after the switch"]
                if not post.get("connected")
                else self._verification_problems(
                    post,
                    expected_revision=current_revision,
                    migration_required=migration_required,
                )
            )
            if post_problems:
                rollback_ok = self._rollback_post_switch(
                    gateway, dbname, previous_db, failed_db, restore_helper
                )
                if rollback_ok:
                    journal.update(
                        ROLLED_BACK,
                        diagnostic="post-switch verification failed; original database restored",
                    )
                else:
                    journal.update(
                        ROLLBACK_REQUIRED,
                        diagnostic="post-switch verification failed and automatic rollback failed; original preserved as " + previous_db,
                    )
                raise BusinessRuleError(
                    "The restored database failed the post-switch check. "
                    + (
                        "The original destination database was restored."
                        if rollback_ok
                        else "CRITICAL: the original database is preserved as "
                        f"{previous_db}; restore it manually."
                    ),
                    details={"problems": post_problems},
                    code=(
                        RESTORE_POST_SWITCH_FAILED
                        if rollback_ok
                        else RESTORE_ROLLBACK_REQUIRED
                    ),
                )
            journal.update(POST_SWITCH_VERIFIED)

            # 5. Replace business assets (previous ones kept aside).
            assets_previous = None
            journal.update(ASSETS_SWAP_STARTED)
            try:
                assets_previous = self._install_assets(
                    assets_dir,
                    opened,
                    token,
                    previous=previous_assets_candidate,
                    staging=staging_assets_candidate,
                )
            except Exception as exc:  # noqa: BLE001
                # _install_assets already put the previous asset directory
                # back when its own swap failed; undo the database switch.
                db_rollback = self._rollback_post_switch(
                    gateway, dbname, previous_db, failed_db, restore_helper
                )
                if db_rollback:
                    journal.update(
                        ROLLED_BACK,
                        diagnostic="business assets restore failed; original database restored",
                    )
                else:
                    journal.update(
                        ROLLBACK_REQUIRED,
                        diagnostic="business assets restore failed and automatic rollback failed; original preserved as " + previous_db,
                    )
                raise BusinessRuleError(
                    "Restoring the business files failed, so the restore was "
                    "rolled back. Nothing was changed.",
                    details={
                        "reason": str(exc)[:400],
                        "database_rollback_ok": db_rollback,
                    },
                    code=(
                        RESTORE_ASSETS_FAILED
                        if db_rollback
                        else RESTORE_ROLLBACK_REQUIRED
                    ),
                ) from exc
            journal.update(
                ASSETS_SWAPPED,
                previous_assets_directory=(
                    assets_previous.name if assets_previous else None
                ),
            )
            self._call_prepare_switch()

            result = {
                "restored": True,
                "backup_filename": backup_filename,
                "schema_revision": current_revision,
                "migration_applied": migration_required,
                "safety_backup_id": int(safety_header["id"]),
                "safety_backup_filename": safety_path.name,
                "previous_database": previous_db,
                "previous_assets_directory": (
                    assets_previous.name if assets_previous else None
                ),
                "assets_restored": len(opened.assets),
                "counts": _preview_counts(
                    (post.get("tables") or {})
                ),
                "verification": {
                    "tables_checked": len(post.get("tables") or {}),
                    "foreign_key_violations": 0,
                    "sequence_mismatches": 0,
                    "count_mismatches": 0,
                    "fingerprint_mismatches": 0,
                },
            }
            journal.update(COMPLETED)
            self._audit_best_effort(
                "restore",
                {
                    "actor_id": actor_id,
                    "previous_database": previous_db,
                    "safety_backup_id": int(safety_header["id"]),
                    "safety_backup_filename": safety_path.name,
                    "schema_revision": current_revision,
                    "migration_applied": migration_required,
                    "assets_restored": len(opened.assets),
                    "business_name": opened.business_name,
                },
            )
            logger.info(
                "business_restore_done",
                previous_database=previous_db,
                safety_backup=safety_path.name,
            )
            return result
        except Exception as exc:
            self._journal_after_error(journal, gateway, temp_db, exc)
            raise
        finally:
            if temp_created:
                try:
                    gateway.drop_database(temp_db)
                except Exception as exc:  # noqa: BLE001
                    logger.warning(
                        "restore_temp_database_cleanup_failed",
                        database=temp_db,
                        error=str(exc),
                    )

    def _journal_after_error(
        self,
        journal: RestoreJournal,
        gateway: PostgresGateway,
        temp_db: str,
        exc: Exception,
    ) -> None:
        """Make sure an ordinary failed restore leaves a terminal journal."""
        try:
            record = journal.load()
        except Exception:  # noqa: BLE001
            logger.error("restore_journal_unreadable_after_error", error=str(exc)[:300])
            return
        if record is None or record.get("state") in TERMINAL_STATES:
            return
        state = record.get("state")
        diagnostic = f"{type(exc).__name__}: {str(exc)[:400]}"
        try:
            if state in PRE_SWITCH_STATES:
                try:
                    if gateway.database_exists(record.get("temp_db")):
                        gateway.drop_database(record["temp_db"])
                except Exception:  # noqa: BLE001
                    pass
                journal.update(
                    ROLLED_BACK,
                    diagnostic=f"restore failed before activation ({diagnostic})",
                    rolled_back_from=state,
                )
            elif state == DESTINATION_RENAMED:
                dbname = record["destination_db"]
                prev_db = record["previous_db"]
                temp_db = record["temp_db"]
                dest = gateway.database_exists(dbname)
                prev = gateway.database_exists(prev_db)
                if dest and not prev:
                    if gateway.database_exists(temp_db):
                        gateway.drop_database(temp_db)
                    journal.update(
                        ROLLED_BACK,
                        diagnostic=f"restore failed before activation ({diagnostic})",
                        rolled_back_from=state,
                    )
                elif not dest and prev:
                    self._call_prepare_switch()
                    self._rename_database(gateway, prev_db, dbname)
                    if gateway.database_exists(temp_db):
                        gateway.drop_database(temp_db)
                    self._call_prepare_switch()
                    journal.update(
                        ROLLED_BACK,
                        diagnostic=f"restore failed during the switch; original database restored ({diagnostic})",
                        rolled_back_from=state,
                    )
                else:
                    journal.update(
                        ROLLBACK_REQUIRED,
                        diagnostic=f"restore failed with an ambiguous database layout ({diagnostic})",
                    )
            elif state != ROLLBACK_REQUIRED:
                journal.update(
                    ROLLBACK_REQUIRED,
                    diagnostic=f"restore failed after activation ({diagnostic})",
                )
        except Exception as journal_exc:  # noqa: BLE001
            logger.error(
                "restore_journal_update_failed_after_error",
                error=str(journal_exc)[:300],
            )

    def _verification_problems(
        self,
        report: dict,
        *,
        expected_revision: str | None,
        migration_required: bool,
    ) -> list[str]:
        problems: list[str] = []
        if not report.get("connected"):
            problems.append("database is not reachable")
        if report.get("missing_tables"):
            problems.append(
                "missing tables: " + ", ".join(report["missing_tables"][:20])
            )
        revision = report.get("schema_revision")
        if expected_revision is not None and revision != expected_revision:
            problems.append(
                f"schema revision is {revision!r}, expected {expected_revision!r}"
            )
        for key in ("count_mismatches", "foreign_key_violations"):
            items = report.get(key) or []
            if items:
                problems.append(
                    f"{key}: {json.dumps(items[:5], default=str)}"
                )
        if not migration_required and report.get("fingerprint_mismatches"):
            problems.append(
                "fingerprint_mismatches: "
                + json.dumps(report["fingerprint_mismatches"][:5], default=str)
            )
        if report.get("sequence_mismatches"):
            problems.append(
                "sequence_mismatches: "
                + json.dumps(report["sequence_mismatches"][:5], default=str)
            )
        return problems

    def _resolve_restore_helper(self):
        """Return the configured helper client, or ``None`` when disabled."""
        if self._restore_helper is not None:
            return self._restore_helper
        try:
            client = load_configured_client(settings)
        except HelperError as exc:
            raise BusinessRuleError(
                "The local restore helper is unavailable or its identity "
                "could not be verified. Nothing was changed.",
                details={"helper": "unavailable"},
                code=RESTORE_HELPER_UNAVAILABLE,
            ) from exc
        return client

    def _rename_database(
        self,
        gateway: PostgresGateway,
        old: str,
        new: str,
        restore_helper: object | None = None,
    ):
        """Rename a restore-namespace database, through the helper if needed.

        PostgreSQL requires CREATEDB to rename a database.  When the
        application role lacks it, the fixed, token-derived switch steps
        are performed by the least-privilege helper.  Otherwise the
        normal gateway call is unchanged.
        """
        helper = restore_helper
        if helper is None and not gateway.role_can_create_database():
            helper = self._resolve_restore_helper()
        if helper is not None:
            return helper.rename_for_restore(old, new, gateway.params.dbname)
        return gateway.rename_database(old, new)

    def _call_prepare_switch(self) -> None:
        if self._prepare_switch is not None:
            try:
                self._prepare_switch()
            except Exception as exc:  # noqa: BLE001
                logger.warning("restore_prepare_switch_failed", error=str(exc))

    def _rollback_switch(
        self,
        gateway: PostgresGateway,
        dbname: str,
        previous_db: str,
        failed_db: str,
        restore_helper: object | None = None,
    ) -> bool:
        """Undo ``dbname -> previous_db`` when the second rename failed."""
        try:
            self._call_prepare_switch()
            gateway.terminate_connections(dbname)
            if gateway.database_exists(dbname):
                self._rename_database(gateway, dbname, failed_db, restore_helper)
            self._rename_database(gateway, previous_db, dbname, restore_helper)
            self._call_prepare_switch()
            try:
                gateway.drop_database(failed_db)
            except Exception:  # noqa: BLE001
                pass
            return True
        except Exception as exc:  # noqa: BLE001
            logger.error("restore_switch_rollback_failed", error=str(exc))
            return False

    def _rollback_post_switch(
        self,
        gateway: PostgresGateway,
        dbname: str,
        previous_db: str,
        failed_db: str,
        restore_helper: object | None = None,
    ) -> bool:
        """Revert a completed switch when post-switch checks failed."""
        try:
            self._call_prepare_switch()
            gateway.terminate_connections(dbname)
            self._rename_database(gateway, dbname, failed_db, restore_helper)
            self._rename_database(gateway, previous_db, dbname, restore_helper)
            self._call_prepare_switch()
            try:
                gateway.drop_database(failed_db)
            except Exception:  # noqa: BLE001
                pass
            return True
        except Exception as exc:  # noqa: BLE001
            logger.error("restore_post_switch_rollback_failed", error=str(exc))
            return False

    def _install_assets(
        self,
        assets_dir: Path,
        opened: backup_format.OpenedBackup,
        token: str,
        *,
        previous: Path | None = None,
        staging: Path | None = None,
    ) -> Path | None:
        """Replace the business assets directory; return the old path."""
        parent = assets_dir.parent
        parent.mkdir(parents=True, exist_ok=True)
        previous_candidate = previous or assets_dir.with_name(
            f"{assets_dir.name}.previous_{token}"
        )
        staging_path = staging or assets_dir.with_name(
            f"{assets_dir.name}.staging_{token}"
        )
        previous = None
        if assets_dir.exists():
            if previous_candidate.exists():
                raise BusinessRuleError(
                    "A previous business assets directory already exists for "
                    "this restore token.",
                    code=RESTORE_ASSETS_FAILED,
                )
            previous = previous_candidate
            os.replace(assets_dir, previous)
        staging = staging_path
        try:
            staging.mkdir(parents=True, exist_ok=False)
            for rel, source in opened.assets.items():
                target = staging / Path(*rel.split("/"))
                resolved = target.resolve()
                if staging.resolve() not in resolved.parents:
                    raise ValidationError(
                        "The backup contains an unsafe asset path.",
                        code=CORRUPT_ARCHIVE,
                    )
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, target)
            os.replace(staging, assets_dir)
            return previous
        except Exception:
            if staging.exists():
                shutil.rmtree(staging, ignore_errors=True)
            if previous is not None and not assets_dir.exists():
                try:
                    os.replace(previous, assets_dir)
                except OSError:
                    pass
            raise

    # -- crash recovery ----------------------------------------------------

    def _journal_names_problem(self, record: dict, gateway: PostgresGateway) -> str | None:
        token = record.get("token")
        try:
            validate_restore_token(token)
        except Exception:  # noqa: BLE001
            return "invalid restore token in journal"
        expected = {
            "destination_db": gateway.params.dbname,
            "temp_db": f"kpos_restore_{token}",
            "previous_db": f"kpos_prev_{token}",
            "failed_db": f"kpos_failed_{token}",
        }
        for key, value in expected.items():
            if record.get(key) != value:
                return f"journal field {key} is not in the restore namespace"
        return None

    def _journal_asset_paths(
        self, record: dict
    ) -> tuple[Path, Path, Path, bool] | None:
        """Validated asset paths from the journal, or ``None`` if unsafe."""
        token = record.get("token")
        if not isinstance(token, str):
            return None
        try:
            validate_restore_token(token)
        except Exception:  # noqa: BLE001
            return None
        raw_dir = record.get("assets_dir")
        if not isinstance(raw_dir, str) or not raw_dir:
            return None
        assets_dir = Path(raw_dir)
        try:
            if assets_dir.resolve() != self.assets_directory.resolve():
                return None
        except OSError:
            return None
        expected_previous = assets_dir.with_name(
            f"{assets_dir.name}.previous_{token}"
        )
        expected_staging = assets_dir.with_name(
            f"{assets_dir.name}.staging_{token}"
        )
        for key, expected in (
            ("previous_assets_dir", expected_previous),
            ("staging_assets_dir", expected_staging),
        ):
            raw = record.get(key)
            if not isinstance(raw, str) or not raw:
                return None
            candidate = Path(raw)
            if candidate.name != expected.name or candidate.parent != assets_dir.parent:
                return None
        return assets_dir, expected_previous, expected_staging, bool(
            record.get("assets_had_previous")
        )

    def _assets_recovery_problem(self, record: dict, state: str) -> str | None:
        """Read-only ambiguity check for the assets swap before recovery."""
        if state not in (ASSETS_SWAP_STARTED, ASSETS_SWAPPED):
            return None
        paths = self._journal_asset_paths(record)
        if paths is None:
            return "journal asset paths are invalid or outside the configured assets directory"
        assets_dir, previous, staging, had_previous = paths
        if had_previous:
            if previous.exists():
                return None
            if (
                state == ASSETS_SWAP_STARTED
                and assets_dir.exists()
                and not staging.exists()
            ):
                return None  # old assets were never moved
            return "previous business assets directory is missing; state is ambiguous"
        if state == ASSETS_SWAPPED and not assets_dir.exists():
            return "restored business assets directory is missing; state is ambiguous"
        return None

    def _rollback_assets_for_recovery(self, record: dict, state: str) -> tuple[bool, str | None]:
        """Restore the pre-restore assets directory; idempotent."""
        if record.get("assets_rolled_back"):
            return True, None
        if state not in (ASSETS_SWAP_STARTED, ASSETS_SWAPPED):
            return True, None
        paths = self._journal_asset_paths(record)
        if paths is None:
            return False, "journal asset paths are invalid; assets were not touched"
        assets_dir, previous, staging, had_previous = paths
        journal = self.restore_journal
        if had_previous:
            if previous.exists():
                if assets_dir.exists():
                    shutil.rmtree(assets_dir)
                os.replace(previous, assets_dir)
                if staging.exists():
                    shutil.rmtree(staging, ignore_errors=True)
                journal.update_fields(assets_rolled_back=True)
                return True, None
            if assets_dir.exists():
                if state == ASSETS_SWAPPED:
                    # The initial precheck only allows this after recovery
                    # already moved previous -> assets before a crash.
                    if record.get("recovery_started") and not staging.exists():
                        journal.update_fields(assets_rolled_back=True)
                        return True, None
                    return False, "previous business assets directory is missing"
                if not staging.exists():
                    journal.update_fields(assets_rolled_back=True)
                    return True, None  # old assets were never moved
                return False, "previous business assets directory is missing while staging exists"
            return False, "business assets directory and its previous copy are both missing"
        # Destination originally had no business assets directory.
        if state == ASSETS_SWAPPED and not assets_dir.exists():
            if record.get("recovery_started"):
                journal.update_fields(assets_rolled_back=True)
                return True, None
            return False, "restored business assets directory is missing"
        if assets_dir.exists():
            shutil.rmtree(assets_dir)
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
        journal.update_fields(assets_rolled_back=True)
        return True, None

    def _recover_post_switch_db(
        self, gateway: PostgresGateway, record: dict, state: str
    ) -> tuple[str, str | None]:
        """Return ("ok", note) or ("ambiguous", diagnostic) for DB state."""
        dbname = record["destination_db"]
        temp_db = record["temp_db"]
        previous_db = record["previous_db"]
        failed_db = record["failed_db"]
        exists = gateway.database_exists
        dest = exists(dbname)
        prev = exists(previous_db)
        temp = exists(temp_db)
        failed = exists(failed_db)
        started = bool(record.get("recovery_started"))
        if started and dest and not prev:
            # A previous recovery already renamed the original back.
            if temp:
                gateway.drop_database(temp_db)
            self.restore_journal.update_fields(db_rolled_back=True)
            return "ok", "original database already restored"
        if started and prev and not dest:
            # Rollback crashed after dest -> failed, before prev -> dest.
            self._call_prepare_switch()
            self._rename_database(gateway, previous_db, dbname)
            if temp:
                gateway.drop_database(temp_db)
            self._call_prepare_switch()
            self.restore_journal.update_fields(db_rolled_back=True)
            return "ok", "original database restored"
        if dest and prev and not temp:
            # New database is live; preserve it as failed copy and restore prev.
            if failed:
                return (
                    "ambiguous",
                    "destination, previous and failed databases all exist; "
                    "state is ambiguous",
                )
            self._call_prepare_switch()
            gateway.terminate_connections(dbname)
            self._rename_database(gateway, dbname, failed_db)
            try:
                self._rename_database(gateway, previous_db, dbname)
            except Exception as exc:  # noqa: BLE001
                return (
                    "ambiguous",
                    "original database is preserved as "
                    f"{previous_db}, but it could not be renamed back: "
                    f"{str(exc)[:250]}",
                )
            self._call_prepare_switch()
            self.restore_journal.update_fields(db_rolled_back=True)
            return "ok", "original database restored; failed new database preserved as " + failed_db
        if not dest and prev and (temp or failed or not failed):
            self._call_prepare_switch()
            self._rename_database(gateway, previous_db, dbname)
            if temp:
                gateway.drop_database(temp_db)
            self._call_prepare_switch()
            self.restore_journal.update_fields(db_rolled_back=True)
            return "ok", "original database restored"
        return (
            "ambiguous",
            "unexpected database layout during recovery: "
            f"destination={dest}, previous={prev}, temp={temp}, failed={failed}",
        )

    def recover_pending_restore(self) -> dict:
        """Run once at startup: resolve an interrupted restore safely."""
        journal = self.restore_journal
        try:
            record = journal.load()
        except Exception as exc:  # noqa: BLE001
            diag = f"restore journal cannot be read: {str(exc)[:300]}"
            self._gate.block(diag, state=ROLLBACK_REQUIRED)
            logger.error("restore_recovery_blocked", diagnostic=diag)
            return {"status": "blocked", "state": ROLLBACK_REQUIRED, "diagnostic": diag}
        if record is None:
            return {"status": "none", "diagnostic": None}
        state = record["state"]
        if state == COMPLETED:
            return {"status": "completed", "diagnostic": record.get("diagnostic")}
        if state == ROLLED_BACK:
            return {"status": "rolled_back", "diagnostic": record.get("diagnostic")}
        if state == ROLLBACK_REQUIRED:
            diag = record.get("diagnostic") or (
                "ambiguous restore state requires manual recovery; both "
                "databases and asset copies are preserved"
            )
            self._gate.block(diag, state=ROLLBACK_REQUIRED)
            logger.error(
                "restore_recovery_blocked", state=state, diagnostic=diag
            )
            return {"status": "blocked", "state": state, "diagnostic": diag}
        if not self._lock.acquire(blocking=False):
            diag = "another backup or restore operation is running during restore recovery"
            self._gate.block(diag, state=state)
            return {"status": "blocked", "state": state, "diagnostic": diag}
        try:
            try:
                gateway = self.gateway
            except Exception as exc:  # noqa: BLE001
                diag = (
                    "restore recovery cannot open the database gateway: "
                    f"{str(exc)[:300]}; journal kept, retry after fixing the connection"
                )
                self._gate.block(diag, state=state)
                logger.error("restore_recovery_blocked", state=state, diagnostic=diag)
                return {"status": "blocked", "state": state, "diagnostic": diag}
            problem = self._journal_names_problem(record, gateway)
            if problem is None:
                problem = self._assets_recovery_problem(record, state)
            if problem is None and state in POST_SWITCH_STATES:
                # Read-only feasibility check before touching anything.
                exists = gateway.database_exists
                dest = exists(record["destination_db"])
                prev = exists(record["previous_db"])
                temp = exists(record["temp_db"])
                failed = exists(record["failed_db"])
                started = bool(record.get("recovery_started"))
                feasible = (
                    (started and dest and not prev)
                    or (started and prev and not dest)
                    or (dest and prev and not temp and not failed)
                    or (not dest and prev)
                )
                if not feasible:
                    problem = (
                        "unexpected database layout during recovery: "
                        f"destination={dest}, previous={prev}, "
                        f"temp={temp}, failed={failed}"
                    )
            if problem is not None:
                journal.update(ROLLBACK_REQUIRED, diagnostic=problem)
                self._gate.block(problem, state=ROLLBACK_REQUIRED)
                logger.error(
                    "restore_recovery_blocked", state=state, diagnostic=problem
                )
                return {
                    "status": "blocked",
                    "state": ROLLBACK_REQUIRED,
                    "diagnostic": problem,
                }

            # Mark that recovery has started so a crash during recovery is
            # resolved idempotently on the next start.
            record = journal.update_fields(
                recovery_started=True,
                recovery_for_state=record.get("recovery_for_state") or state,
            )

            if state in PRE_SWITCH_STATES:
                if not gateway.database_exists(record["destination_db"]):
                    diag = "destination database is missing before the switch; state is ambiguous"
                    journal.update(ROLLBACK_REQUIRED, diagnostic=diag)
                    self._gate.block(diag, state=ROLLBACK_REQUIRED)
                    return {"status": "blocked", "state": ROLLBACK_REQUIRED, "diagnostic": diag}
                if gateway.database_exists(record["temp_db"]):
                    gateway.drop_database(record["temp_db"])
                ok, note = True, f"restore stopped before activation ({state}); temporary database removed"
            elif state == DESTINATION_RENAMED:
                dbname = record["destination_db"]
                prev_db = record["previous_db"]
                temp_db = record["temp_db"]
                dest = gateway.database_exists(dbname)
                prev = gateway.database_exists(prev_db)
                temp = gateway.database_exists(temp_db)
                if dest and not prev:
                    if temp:
                        gateway.drop_database(temp_db)
                    ok, note = True, "restore stopped before activation; destination was untouched"
                elif not dest and prev:
                    self._call_prepare_switch()
                    self._rename_database(gateway, prev_db, dbname)
                    if temp:
                        gateway.drop_database(temp_db)
                    self._call_prepare_switch()
                    ok, note = True, "restore stopped during the switch; original database restored"
                else:
                    ok, note = False, (
                        "database layout is ambiguous during switch recovery: "
                        f"destination={dest}, previous={prev}, temp={temp}"
                    )
            else:
                # Post-switch states: roll back assets first (read-only check
                # already passed), then roll back the database.
                assets_ok, assets_problem = self._rollback_assets_for_recovery(
                    record, state
                )
                if not assets_ok:
                    ok, note = False, assets_problem or "business assets rollback failed"
                else:
                    db_status, db_note = self._recover_post_switch_db(
                        gateway, record, state
                    )
                    ok = db_status == "ok"
                    note = db_note or ""
                    if ok:
                        note = (
                            "interrupted restore rolled back: "
                            + note
                            + "; original business assets restored"
                        )
            if not ok:
                diag = note or "restore recovery state is ambiguous"
                journal.update(ROLLBACK_REQUIRED, diagnostic=diag)
                self._gate.block(diag, state=ROLLBACK_REQUIRED)
                logger.error(
                    "restore_recovery_blocked", state=state, diagnostic=diag
                )
                return {"status": "blocked", "state": ROLLBACK_REQUIRED, "diagnostic": diag}
            journal.update(
                ROLLED_BACK,
                diagnostic=note,
                rolled_back_from=state,
            )
            self._gate.clear_block()
            logger.warning(
                "restore_recovery_rolled_back",
                previous_state=state,
                diagnostic=note,
            )
            return {"status": "rolled_back", "diagnostic": note}
        except Exception as exc:  # noqa: BLE001
            diag = f"restore recovery failed: {str(exc)[:400]}"
            try:
                journal.update(ROLLBACK_REQUIRED, diagnostic=diag)
            except Exception:  # noqa: BLE001
                logger.error("restore_recovery_journal_write_failed", error=str(exc)[:300])
            self._gate.block(diag, state=ROLLBACK_REQUIRED)
            logger.error(
                "restore_recovery_blocked", state=state, diagnostic=diag
            )
            return {"status": "blocked", "state": ROLLBACK_REQUIRED, "diagnostic": diag}
        finally:
            self._lock.release()


def recover_pending_restore_on_startup() -> dict:
    """Startup hook: resolve an interrupted restore before serving requests."""
    service = BusinessBackupService()
    try:
        if not service.restore_journal.exists():
            return {"status": "none", "diagnostic": None}
    except OSError as exc:
        diag = f"restore journal path is not accessible: {str(exc)[:200]}"
        GATE.block(diag, state=ROLLBACK_REQUIRED)
        return {"status": "blocked", "state": ROLLBACK_REQUIRED, "diagnostic": diag}
    return service.recover_pending_restore()
