"""Controlled maintenance gate for the restore switch window.

While a restore is replacing the database, ordinary business requests
must not race with the safety backup and the database switch.  The gate
is a no-op (one boolean check) during normal operation, so existing
behaviour is unchanged when the backup subsystem is not used.

Rules:

* Only one backup/restore operation runs at a time (``OPERATION_LOCK``).
* ``MaintenanceGate.enter()`` closes the gate; middleware answers every
  non-maintenance API request with HTTP 503 ``MAINTENANCE_MODE``.
* ``enter()`` waits until all non-maintenance requests that already
  entered have finished (bounded wait; if still busy the restore aborts
  before changing anything).
* Health endpoints stay reachable so monitoring is not blinded.
"""

from __future__ import annotations

import threading
import time

from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import JSONResponse

#: Paths that stay reachable while maintenance mode is active.
MAINTENANCE_ALLOWED_PREFIXES = ("/api/v1/health",)
#: Backup-subsystem paths are blocked while maintenance is active, but are
#: not counted as business requests (the restore request itself enters
#: the gate from inside the handler; operations are serialised by the
#: operation lock).
BUSINESS_BACKUP_PREFIX = "/api/v1/business-backups"
#: Requests outside the API (docs, openapi) are unaffected.

MAINTENANCE_CODE = "MAINTENANCE_MODE"
RESTORE_BUSY_CODE = "RESTORE_IN_PROGRESS"

#: Serialises backup/restore operations within this process.
OPERATION_LOCK = threading.Lock()


class MaintenanceBusyError(RuntimeError):
    """Active requests did not drain before the restore could start."""


RESTORE_RECOVERY_REQUIRED = "RESTORE_RECOVERY_REQUIRED"


class MaintenanceGate:
    """Process-wide maintenance state shared by middleware and service."""

    def __init__(self) -> None:
        self._condition = threading.Condition()
        self._active_requests = 0
        self._maintenance = False
        self._blocked_reason: str | None = None
        self._blocked_state: str | None = None

    @property
    def active(self) -> bool:
        with self._condition:
            return self._maintenance or self._blocked_reason is not None

    @property
    def blocked_reason(self) -> str | None:
        with self._condition:
            return self._blocked_reason

    @property
    def blocked_state(self) -> str | None:
        with self._condition:
            return self._blocked_state

    def block(self, reason: str, *, state: str = "rollback_required") -> None:
        """Hold the API in maintenance until an operator resolves recovery."""
        with self._condition:
            self._blocked_reason = reason or "restore recovery is required"
            self._blocked_state = state
            self._maintenance = True
            self._condition.notify_all()

    def clear_block(self) -> None:
        with self._condition:
            self._blocked_reason = None
            self._blocked_state = None
            self._maintenance = False
            self._condition.notify_all()

    def request_started(self) -> None:
        with self._condition:
            self._active_requests += 1

    def request_finished(self) -> None:
        with self._condition:
            self._active_requests = max(0, self._active_requests - 1)
            if self._active_requests == 0:
                self._condition.notify_all()

    def enter(self, *, wait_seconds: float = 15.0) -> None:
        """Close the gate and wait for existing business requests."""
        deadline = time.monotonic() + wait_seconds
        with self._condition:
            self._maintenance = True
            while self._active_requests > 0:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self._maintenance = False
                    raise MaintenanceBusyError(
                        "Business requests are still in progress; the "
                        "restore did not start."
                    )
                self._condition.wait(timeout=remaining)

    def leave(self) -> None:
        with self._condition:
            if self._blocked_reason is not None:
                # A recovery block must be removed explicitly after recovery.
                return
            self._maintenance = False
            self._condition.notify_all()


#: The single process-wide gate.
GATE = MaintenanceGate()


def is_maintenance_exempt(path: str) -> bool:
    if not path.startswith("/api/v1/"):
        return True
    return any(
        path == prefix or path.startswith(prefix + "/")
        for prefix in MAINTENANCE_ALLOWED_PREFIXES
    )


def _maintenance_response() -> JSONResponse:
    reason = GATE.blocked_reason
    if reason is not None:
        return JSONResponse(
            status_code=503,
            headers={"Retry-After": "5"},
            content={
                "error": {
                    "code": RESTORE_RECOVERY_REQUIRED,
                    "message_key": "errors.serviceUnavailable",
                    "message": (
                        "A previous restore needs recovery. Normal "
                        "operation is stopped to protect the data. "
                        "Contact an administrator."
                    ),
                    "details": {
                        "type": "restore_recovery",
                        "state": GATE.blocked_state,
                        "diagnostic": reason,
                    },
                }
            },
        )
    return JSONResponse(
        status_code=503,
        headers={"Retry-After": "5"},
        content={
            "error": {
                "code": MAINTENANCE_CODE,
                "message_key": "errors.serviceUnavailable",
                "message": (
                    "The system is in maintenance mode for a backup "
                    "restore. Try again shortly."
                ),
                "details": {"type": "maintenance_mode"},
            }
        },
    )


class MaintenanceMiddleware(BaseHTTPMiddleware):
    """Reject normal API requests while a restore holds maintenance mode."""

    async def dispatch(self, request: Request, call_next):
        path = request.url.path
        # Recovery blocks every API path, including backup routes.
        if GATE.blocked_reason is not None:
            if path == "/api/v1/health/live" or path == "/api/v1/health":
                return await call_next(request)
            return _maintenance_response()
        if path.startswith(BUSINESS_BACKUP_PREFIX):
            if GATE.active:
                return _maintenance_response()
            return await call_next(request)
        if not is_maintenance_exempt(path):
            if GATE.active:
                return _maintenance_response()
            GATE.request_started()
            try:
                return await call_next(request)
            finally:
                GATE.request_finished()
        return await call_next(request)
