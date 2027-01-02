"""Complete business backup & cross-PC restore API (``.kposbackup``).

Additive, isolated routes under ``/api/v1/business-backups``.  The
existing ``/api/v1/backups`` routes and services are unchanged.

Authorization: ``backup_restore`` (admin), the same permission the
existing backup surface uses.  Router-level rate limit, device guard and
license guard apply to these routes exactly like every other ``/api/v1``
route — no licensing rule is changed or bypassed by this module.
"""

from __future__ import annotations

import json
import tempfile
import uuid
from pathlib import Path

from fastapi import APIRouter, Depends, File, Form, Path as PathParam, UploadFile, status
from fastapi.responses import Response
from sqlalchemy.orm import Session

from app.api.dependencies import require_permission
from app.business_backup.service import BusinessBackupService
from app.core.exceptions import ValidationError
from app.db.engine import dispose_engine_pool, get_session_factory
from app.db.session import get_db
from app.models.audit import AuditLog
from app.models.enums import AuditAction, PermissionScope
from app.models.user import User
from app.schemas.business_backup import (
    BusinessBackupCreateRequest,
    BusinessBackupInfo,
    BusinessBackupInspectResponse,
    BusinessBackupListResponse,
    BusinessBackupRestoreResponse,
)

router = APIRouter()

_MIN_BACKUP_ID = 1
#: Hard cap for uploaded backup files (streamed to a temp file, never
#: buffered in memory).
MAX_BACKUP_UPLOAD_BYTES = 4 * 1024 * 1024 * 1024


def _audit_sink(action: str, details: dict) -> None:
    """Write one audit row with a fresh session (post-switch safe)."""
    factory = get_session_factory()
    session: Session = factory()
    try:
        actor_raw = details.get("actor_id")
        actor_id = None
        if action == "backup" and actor_raw:
            try:
                actor_id = uuid.UUID(str(actor_raw))
            except ValueError:
                actor_id = None
        session.add(
            AuditLog(
                user_id=actor_id,
                action=(
                    AuditAction.RESTORE.value
                    if action == "restore"
                    else AuditAction.BACKUP.value
                ),
                entity_type="business_backup",
                details=str(details.get("filename") or details.get("safety_backup_filename") or ""),
                after_state=json.dumps(details, default=str),
            )
        )
        session.commit()
    except Exception:
        session.rollback()
        raise
    finally:
        session.close()


def _prepare_switch() -> None:
    """Drop every pooled connection before/after a database switch."""
    dispose_engine_pool()


def _service() -> BusinessBackupService:
    return BusinessBackupService(
        audit_sink=_audit_sink,
        prepare_switch=_prepare_switch,
    )


def _safe_upload_name(filename: str | None) -> str:
    name = Path(filename or "backup.kposbackup").name
    return name or "backup.kposbackup"


def _stream_upload_to_temp(file: UploadFile) -> Path:
    handle = tempfile.NamedTemporaryFile(
        prefix="kpos_upload_", suffix=".kposbackup", delete=False
    )
    path = Path(handle.name)
    total = 0
    try:
        with handle:
            while True:
                chunk = file.file.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_BACKUP_UPLOAD_BYTES:
                    raise ValidationError(
                        "The uploaded backup exceeds the size limit.",
                        details={"limit": MAX_BACKUP_UPLOAD_BYTES},
                        code="BACKUP_UPLOAD_TOO_LARGE",
                    )
                handle.write(chunk)
        if total == 0:
            raise ValidationError(
                "The uploaded file is empty.", code="BACKUP_UPLOAD_EMPTY"
            )
        return path
    except Exception:
        path.unlink(missing_ok=True)
        raise


@router.get(
    "",
    response_model=BusinessBackupListResponse,
    summary="List complete business backups",
    tags=["business-backups"],
)
def list_business_backups(
    user: User = Depends(require_permission(PermissionScope.BACKUP_RESTORE)),
    service: BusinessBackupService = Depends(_service),
) -> BusinessBackupListResponse:
    items = [BusinessBackupInfo(**info.as_dict()) for info in service.list_backups()]
    return BusinessBackupListResponse(items=items, count=len(items))


@router.post(
    "",
    response_model=BusinessBackupInfo,
    status_code=status.HTTP_201_CREATED,
    summary="Create a complete encrypted business backup",
    tags=["business-backups"],
)
def create_business_backup(
    body: BusinessBackupCreateRequest,
    user: User = Depends(require_permission(PermissionScope.BACKUP_RESTORE)),
    service: BusinessBackupService = Depends(_service),
) -> BusinessBackupInfo:
    info = service.create_backup(
        password=body.password,
        description=body.description,
        actor_id=str(user.id),
    )
    return BusinessBackupInfo(**info.as_dict())


@router.get(
    "/{backup_id}/download",
    summary="Download a .kposbackup file",
    tags=["business-backups"],
    response_class=Response,
)
def download_business_backup(
    backup_id: int = PathParam(ge=_MIN_BACKUP_ID),
    user: User = Depends(require_permission(PermissionScope.BACKUP_RESTORE)),
    service: BusinessBackupService = Depends(_service),
) -> Response:
    path, _info = service.get_path(backup_id)
    return Response(
        content=path.read_bytes(),
        media_type="application/octet-stream",
        headers={
            "Content-Disposition": f'attachment; filename="{path.name}"',
            "X-Content-Type-Options": "nosniff",
        },
    )


@router.post(
    "/inspect",
    response_model=BusinessBackupInspectResponse,
    summary="Verify and preview a .kposbackup file",
    tags=["business-backups"],
)
def inspect_business_backup(
    file: UploadFile = File(...),
    password: str | None = Form(default=None),
    user: User = Depends(require_permission(PermissionScope.BACKUP_RESTORE)),
    service: BusinessBackupService = Depends(_service),
) -> BusinessBackupInspectResponse:
    original_name = _safe_upload_name(file.filename)
    path = _stream_upload_to_temp(file)
    try:
        result = service.inspect_file(
            path, password=password if password is not None else None
        )
        result["filename"] = original_name
        return BusinessBackupInspectResponse(**result)
    finally:
        path.unlink(missing_ok=True)


@router.post(
    "/restore",
    response_model=BusinessBackupRestoreResponse,
    summary="Safely restore business data from a .kposbackup file",
    tags=["business-backups"],
)
def restore_business_backup(
    file: UploadFile = File(...),
    password: str = Form(...),
    confirm: bool = Form(default=False),
    user: User = Depends(require_permission(PermissionScope.BACKUP_RESTORE)),
    db: Session = Depends(get_db),
    service: BusinessBackupService = Depends(_service),
) -> BusinessBackupRestoreResponse:
    original_name = _safe_upload_name(file.filename)
    actor_id = str(user.id)
    path = _stream_upload_to_temp(file)
    try:
        # The request-scoped session used to authenticate this call would
        # otherwise stay "idle in transaction" on the destination database
        # for the whole request and trip the active-transaction guard.  It is
        # the same cached dependency session as the one in get_current_user;
        # close it before the restore preflight so only business work counts.
        db.close()
        result = service.restore_file(
            path,
            password=password,
            confirm=confirm,
            actor_id=actor_id,
        )
        result["backup_filename"] = original_name
        return BusinessBackupRestoreResponse(**result)
    finally:
        path.unlink(missing_ok=True)
