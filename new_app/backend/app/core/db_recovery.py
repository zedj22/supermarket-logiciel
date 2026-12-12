"""Automatic PostgreSQL service recovery (supervised watchdog).

Scope and safety:

* the watchdog acts ONLY on a service proven to be this installation's own
  PostgreSQL: the name, the ``ImagePath`` data directory (``-D``) and the
  configured port must all match.  Any mismatch is reported as
  ``unmanaged`` and no SCM write is ever attempted (decision D2);
* it never runs in development unless ``DEV_RECOVERY_LAB=1``, the service
  name is supplied through the process environment, the name starts with
  ``klickpos-lab-`` and the API is not on the production port 8000;
* "recovered" requires a real ``SELECT 1`` with the application credentials
  — never ``SERVICE_RUNNING``;
* pending SCM states are waited on with a bounded timeout derived from the
  service's own wait hint.  ``StartServiceW`` is never issued while the SCM
  is stopping or starting;
* the attempt budget is 5 starts per 10 minutes with a growing cooldown;
  only genuine budget exhaustion latches the terminal ``recovery_limit``
  state.  A cooldown is not a failure;
* the ``/health`` payload keeps two counts apart: ``recovery.attempts`` is
  the number of starts issued for the **current** outage (0 when healthy),
  ``last_outage.attempts`` is what the last closed outage consumed.  The
  stop reason is recorded at detection (``detected_*``: SCM state and
  ``win32_exit_code``) and never overwritten by the closing state
  (``final_*``), so a crash that recovered still reports why it crashed.

Every decision uses numeric SCM states and Win32 error codes.  ``sc.exe`` and
service descriptions are localized on French Windows and are never parsed.
"""

from __future__ import annotations

import asyncio
import ctypes
import os
import re
import sys
import time
from collections import deque
from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import Enum
from pathlib import Path
from typing import Callable

import structlog

from app.core.config import settings

logger = structlog.get_logger(__name__)

# ── Win32 service states (SERVICE_STATUS.dwCurrentState) ────────────────
SERVICE_STOPPED = 1
SERVICE_START_PENDING = 2
SERVICE_STOP_PENDING = 3
SERVICE_RUNNING = 4
SERVICE_CONTINUE_PENDING = 5
SERVICE_PAUSE_PENDING = 6
SERVICE_PAUSED = 7

PENDING_STATES = frozenset(
    {
        SERVICE_START_PENDING,
        SERVICE_STOP_PENDING,
        SERVICE_CONTINUE_PENDING,
        SERVICE_PAUSE_PENDING,
    }
)

STATE_NAMES = {
    SERVICE_STOPPED: "stopped",
    SERVICE_START_PENDING: "start_pending",
    SERVICE_STOP_PENDING: "stop_pending",
    SERVICE_RUNNING: "running",
    SERVICE_CONTINUE_PENDING: "continue_pending",
    SERVICE_PAUSE_PENDING: "pause_pending",
    SERVICE_PAUSED: "paused",
}

# ── Win32 error codes (language-independent) ─────────────────────────────
ERROR_ACCESS_DENIED = 5
ERROR_SERVICE_ALREADY_RUNNING = 1056
ERROR_SERVICE_DISABLED = 1058
ERROR_SERVICE_DOES_NOT_EXIST = 1060
ERROR_SERVICE_NOT_ACTIVE = 1062
ERROR_SERVICE_REQUEST_TIMEOUT = 1053

SERVICE_QUERY_STATUS = 0x0004
SERVICE_START = 0x0010
SC_MANAGER_CONNECT = 0x0001
SC_STATUS_PROCESS_INFO = 0

MANAGED_SERVICE_PREFIX = "postgresql-supermarketpro-"
LAB_SERVICE_PREFIX = "klickpos-lab-"

#: Hard ceiling for one SCM call, so a wedged Service Control Manager can
#: never pin a worker thread (or the loop) forever.
SCM_CALL_TIMEOUT_SECONDS = 5.0

#: Bounds for waiting on START_PENDING / STOP_PENDING.  The service's own
#: ``dwWaitHint`` is used when present, clamped into this window.
PENDING_WAIT_MIN_SECONDS = 5.0
PENDING_WAIT_MAX_SECONDS = 30.0


class RecoveryOutcome(str, Enum):
    """Result of one ``StartServiceW`` call."""

    STARTED = "started"
    ALREADY_RUNNING = "already_running"
    PENDING = "pending"
    DISABLED = "disabled"
    DENIED = "denied"
    NOT_FOUND = "not_found"
    TIMEOUT = "timeout"
    FAILED = "failed"


# ---------------------------------------------------------------------------
# Observable status (read by /health, never written by a request)
# ---------------------------------------------------------------------------


@dataclass
class RecoverySnapshot:
    """The single source of truth for the recovery indicator.

    Field contract (also documented in ``docs/RECOVERY_MANUAL_TEST.md``):

    ``attempts``
        ``StartServiceW`` calls issued during the **current** outage.  It is
        ``0`` while the database is healthy and while a new outage has not
        needed a start yet; it never carries the previous outage's count.

    ``last_outage.attempts``
        The number of start attempts the **last completed outage** consumed,
        frozen when that outage closes.  The two counters therefore always
        agree while an outage is open (``attempts == last_outage.attempts``
        is true of the record being written), and ``recovery.attempts``
        returns to ``0`` after a successful recovery while
        ``last_outage.attempts`` keeps the evidence.

    ``last_outage.detected_*``
        Why the service stopped: the first stable SCM sample of the outage
        (state, ``win32_exit_code``, ``service_exit_code``), refined from a
        pending state to the real STOPPED exit code but never updated after
        the watchdog's own start attempt.

    ``last_outage.final_*``
        The SCM state and exit codes observed when the outage record closed
        (``running`` / ``0`` after a recovery).  Kept separate so a
        ``detected_win32_exit_code`` of 1066 is never overwritten by the
        successful start.
    """

    #: unknown | unmanaged | healthy | degraded | cooldown | recovering |
    #: start_timeout | running_not_ready | failed | disabled | scm_unavailable
    state: str = "unknown"
    attempts: int = 0
    last_error: str | None = None
    service: str | None = None
    #: Last completed outage (no secrets, no driver text).
    last_outage: dict[str, object] | None = None

    def as_dict(self) -> dict[str, object]:
        return {
            "state": self.state,
            "attempts": self.attempts,
            "last_error": self.last_error,
            "last_outage": self.last_outage,
        }


_snapshot = RecoverySnapshot()


def get_recovery_snapshot() -> dict[str, object]:
    return _snapshot.as_dict()


def _set_state(state: str, **extra: object) -> None:
    _snapshot.state = state
    for key, value in extra.items():
        setattr(_snapshot, key, value)


def _utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


# ---------------------------------------------------------------------------
# Bounded attempt policy (pure, testable without Windows)
# ---------------------------------------------------------------------------


class RecoveryLimiter:
    """Single-flight, cooldown and budget for recovery attempts."""

    def __init__(
        self,
        *,
        max_attempts: int = 5,
        window_seconds: float = 600.0,
        cooldown_seconds: float = 30.0,
        max_cooldown_seconds: float = 60.0,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.max_attempts = max_attempts
        self.window_seconds = window_seconds
        self.cooldown_seconds = cooldown_seconds
        self.max_cooldown_seconds = max_cooldown_seconds
        self._clock = clock
        self._attempts: deque[float] = deque()

    def _prune(self, now: float) -> None:
        while self._attempts and now - self._attempts[0] >= self.window_seconds:
            self._attempts.popleft()

    def _cooldown(self) -> float:
        exponent = max(0, len(self._attempts) - 1)
        return min(self.max_cooldown_seconds, self.cooldown_seconds * (2**exponent))

    def allow(self) -> bool:
        """True when an attempt may be issued now (cooldown OR budget)."""
        now = self._clock()
        self._prune(now)
        if len(self._attempts) >= self.max_attempts:
            return False
        if self._attempts and now - self._attempts[-1] < self._cooldown():
            return False
        return True

    @property
    def exhausted(self) -> bool:
        """True only when the attempt budget for the window is really spent."""
        self._prune(self._clock())
        return len(self._attempts) >= self.max_attempts

    def record(self) -> None:
        self._attempts.append(self._clock())

    def reset(self) -> None:
        self._attempts.clear()

    @property
    def attempts(self) -> int:
        self._prune(self._clock())
        return len(self._attempts)


# ---------------------------------------------------------------------------
# Win32 service control (ctypes — no dependency, no localized text)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ServiceStatus:
    """One ``QueryServiceStatusEx`` answer."""

    state: int
    win32_exit_code: int = 0
    service_exit_code: int = 0
    checkpoint: int = 0
    wait_hint_ms: int = 0
    pid: int = 0

    @property
    def state_name(self) -> str:
        return STATE_NAMES.get(self.state, f"unknown({self.state})")

    def as_log(self) -> dict[str, object]:
        return {
            "scm_state": self.state,
            "scm_state_name": self.state_name,
            "win32_exit_code": self.win32_exit_code,
            "service_exit_code": self.service_exit_code,
            "checkpoint": self.checkpoint,
            "wait_hint_ms": self.wait_hint_ms,
            "pid": self.pid,
        }


class WindowsServiceControl:
    """Query and start one service through the Service Control Manager."""

    def __init__(self, service_name: str) -> None:
        self.service_name = service_name

    # -- helpers ---------------------------------------------------------

    @staticmethod
    def _api():
        import ctypes
        from ctypes import wintypes

        advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
        advapi32.OpenSCManagerW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.LPCWSTR,
            wintypes.DWORD,
        ]
        advapi32.OpenSCManagerW.restype = wintypes.HANDLE
        advapi32.OpenServiceW.argtypes = [
            wintypes.HANDLE,
            wintypes.LPCWSTR,
            wintypes.DWORD,
        ]
        advapi32.OpenServiceW.restype = wintypes.HANDLE
        advapi32.CloseServiceHandle.argtypes = [wintypes.HANDLE]
        advapi32.CloseServiceHandle.restype = wintypes.BOOL
        advapi32.StartServiceW.argtypes = [
            wintypes.HANDLE,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.LPCWSTR),
        ]
        advapi32.StartServiceW.restype = wintypes.BOOL
        advapi32.QueryServiceStatusEx.argtypes = [
            wintypes.HANDLE,
            ctypes.c_int,
            ctypes.c_void_p,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
        ]
        advapi32.QueryServiceStatusEx.restype = wintypes.BOOL
        return ctypes, wintypes, advapi32

    def _open_service(self, ctypes, wintypes, advapi32, access: int):
        manager = advapi32.OpenSCManagerW(None, None, SC_MANAGER_CONNECT)
        if not manager:
            return None, None
        service = advapi32.OpenServiceW(manager, self.service_name, access)
        return manager, service

    # -- public API ------------------------------------------------------

    def query_status(self) -> ServiceStatus | None:
        """Current status including exit codes, or ``None``.

        On a French Windows this is the only reliable source: the ``sc query``
        text and the service description are localized, the DWORDs are not.
        """
        if sys.platform != "win32":  # pragma: no cover - Windows-only path
            return None
        ctypes, wintypes, advapi32 = self._api()

        class SERVICE_STATUS_PROCESS(ctypes.Structure):
            _fields_ = [
                ("dwServiceType", wintypes.DWORD),
                ("dwCurrentState", wintypes.DWORD),
                ("dwControlsAccepted", wintypes.DWORD),
                ("dwWin32ExitCode", wintypes.DWORD),
                ("dwServiceSpecificExitCode", wintypes.DWORD),
                ("dwCheckPoint", wintypes.DWORD),
                ("dwWaitHint", wintypes.DWORD),
                ("dwProcessId", wintypes.DWORD),
                ("dwServiceFlags", wintypes.DWORD),
            ]

        manager, service = self._open_service(
            ctypes, wintypes, advapi32, SERVICE_QUERY_STATUS
        )
        try:
            if not service:
                return None
            status = SERVICE_STATUS_PROCESS()
            needed = wintypes.DWORD(0)
            ok = advapi32.QueryServiceStatusEx(
                service,
                SC_STATUS_PROCESS_INFO,
                ctypes.byref(status),
                ctypes.sizeof(status),
                ctypes.byref(needed),
            )
            if not ok:
                return None
            return ServiceStatus(
                state=int(status.dwCurrentState),
                win32_exit_code=int(status.dwWin32ExitCode),
                service_exit_code=int(status.dwServiceSpecificExitCode),
                checkpoint=int(status.dwCheckPoint),
                wait_hint_ms=int(status.dwWaitHint),
                pid=int(status.dwProcessId),
            )
        finally:
            if service:
                advapi32.CloseServiceHandle(service)
            if manager:
                advapi32.CloseServiceHandle(manager)

    def query_state(self) -> int | None:
        """Just ``dwCurrentState`` (compatibility helper)."""
        status = self.query_status()
        return None if status is None else status.state

    def start(self) -> RecoveryOutcome:
        """Ask the SCM to start the service. Never raises."""
        if sys.platform != "win32":  # pragma: no cover - Windows-only path
            return RecoveryOutcome.FAILED
        ctypes, wintypes, advapi32 = self._api()
        manager, service = self._open_service(
            ctypes, wintypes, advapi32, SERVICE_START | SERVICE_QUERY_STATUS
        )
        try:
            if not manager:
                return RecoveryOutcome.DENIED
            if not service:
                error = ctypes.get_last_error()
                if error == ERROR_SERVICE_DOES_NOT_EXIST:
                    return RecoveryOutcome.NOT_FOUND
                return RecoveryOutcome.DENIED
            if advapi32.StartServiceW(service, 0, None):
                return RecoveryOutcome.STARTED
            error = ctypes.get_last_error()
            if error == ERROR_SERVICE_ALREADY_RUNNING:
                return RecoveryOutcome.ALREADY_RUNNING
            if error == ERROR_SERVICE_DISABLED:
                return RecoveryOutcome.DISABLED
            if error == ERROR_ACCESS_DENIED:
                return RecoveryOutcome.DENIED
            if error == ERROR_SERVICE_DOES_NOT_EXIST:
                return RecoveryOutcome.NOT_FOUND
            if error in (ERROR_SERVICE_NOT_ACTIVE, ERROR_SERVICE_REQUEST_TIMEOUT):
                return RecoveryOutcome.PENDING
            logger.warning("pg_service_start_failed", winerror=error)
            return RecoveryOutcome.FAILED
        finally:
            if service:
                advapi32.CloseServiceHandle(service)
            if manager:
                advapi32.CloseServiceHandle(manager)


# ---------------------------------------------------------------------------
# Ownership (name + ImagePath -D + port) — never guess a shared server
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class OwnershipExpectation:
    service_name: str
    data_dir: str | None
    port: int | None


def _database_port() -> int | None:
    if settings.PG_PORT:
        return int(settings.PG_PORT)
    try:
        from urllib.parse import urlsplit

        parts = urlsplit(settings.DATABASE_URL or "")
        return parts.port
    except Exception:  # pragma: no cover - defensive
        return None


def build_ownership_expectation(service_name: str) -> OwnershipExpectation:
    data_dir = (settings.PG_DATA_DIR or "").strip()
    if not data_dir and settings.DATA_DIR:
        data_dir = str(Path(settings.DATA_DIR) / "postgres" / "data")
    return OwnershipExpectation(
        service_name=service_name,
        data_dir=data_dir or None,
        port=_database_port(),
    )


def _service_image_path(service_name: str) -> str | None:
    """Read ImagePath from the registry (locale-independent, read-only)."""
    if sys.platform != "win32":
        return None
    try:
        import winreg

        key_path = rf"SYSTEM\CurrentControlSet\Services\{service_name}"
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, key_path) as key:
            value, _ = winreg.QueryValueEx(key, "ImagePath")
            return str(value)
    except OSError:
        return None


_DATA_DIR_QUOTED = re.compile(r'(?:"-D"|-D)\s+"([^"]+)"', re.IGNORECASE)
_DATA_DIR_BARE = re.compile(r"(?:^|\s)-D\s+(\S+)", re.IGNORECASE)
_DATA_DIR_JOINED = re.compile(r"(?:^|\s)-D(\S+)", re.IGNORECASE)


def _data_dir_from_image_path(image_path: str) -> str | None:
    """Extract the ``-D`` value from a pg_ctl/manual service command line.

    Quoted paths (with spaces) win over the bare token, and the ``-D<path>``
    joined form is accepted because ``pg_ctl`` tolerates both.
    """
    for pattern in (_DATA_DIR_QUOTED, _DATA_DIR_BARE, _DATA_DIR_JOINED):
        match = pattern.search(image_path)
        if match:
            return match.group(1).strip('"')
    return None


def _port_from_data_dir(data_dir: str) -> int | None:
    """Read ``port`` from postgresql.conf — a plain file read, no service I/O."""
    conf = Path(data_dir) / "postgresql.conf"
    try:
        for raw in conf.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.split("#", 1)[0].strip()
            if not line.lower().startswith("port"):
                continue
            _, _, value = line.partition("=")
            value = value.strip().strip("'\"")
            if value.isdigit():
                return int(value)
    except OSError:
        return None
    return None


def verify_service_ownership(
    expectation: OwnershipExpectation,
    *,
    image_path_reader: Callable[[str], str | None] | None = None,
    port_reader: Callable[[str], int | None] | None = None,
) -> tuple[bool, str]:
    """Prove the service is this installation's PostgreSQL.

    Returns ``(ok, reason)``.  ``reason`` is a stable code, never localized
    text: ``owned`` | ``service_name_missing`` | ``image_path_unavailable`` |
    ``data_dir_unexpected`` | ``data_dir_mismatch`` | ``port_mismatch``.
    """
    name = (expectation.service_name or "").strip()
    if not name:
        return False, "service_name_missing"
    if not expectation.data_dir:
        # No expected data directory means ownership cannot be proven; the
        # safe answer is "not ours".
        return False, "data_dir_unexpected"

    image_path = (image_path_reader or _service_image_path)(name)
    if not image_path:
        return False, "image_path_unavailable"
    actual_data_dir = _data_dir_from_image_path(image_path)
    if not actual_data_dir:
        return False, "data_dir_unexpected"
    if os.path.normcase(os.path.normpath(actual_data_dir)) != os.path.normcase(
        os.path.normpath(expectation.data_dir)
    ):
        return False, "data_dir_mismatch"

    if expectation.port:
        actual_port = (port_reader or _port_from_data_dir)(actual_data_dir)
        if actual_port is not None and actual_port != expectation.port:
            return False, "port_mismatch"
    return True, "owned"


# ---------------------------------------------------------------------------
# Service resolution
# ---------------------------------------------------------------------------


def _list_service_names() -> list[str]:
    if sys.platform != "win32":
        return []
    try:
        import winreg

        names: list[str] = []
        with winreg.OpenKey(
            winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Services"
        ) as key:
            index = 0
            while True:
                try:
                    names.append(winreg.EnumKey(key, index))
                except OSError:
                    break
                index += 1
        return names
    except OSError as exc:  # pragma: no cover - defensive
        logger.debug("pg_service_list_failed", error=str(exc))
        return []


def resolve_managed_service() -> str | None:
    """The PostgreSQL service this install OWNS, or ``None``.

    ``PG_SERVICE_NAME`` is authoritative; without it only the installer's
    unique naming convention is accepted.  A PostgreSQL service installed by
    someone else is treated as externally managed and is never selected.
    """
    explicit = (settings.PG_SERVICE_NAME or "").strip()
    if explicit:
        return explicit
    managed = [
        name
        for name in _list_service_names()
        if name.lower().startswith(MANAGED_SERVICE_PREFIX)
    ]
    if len(managed) == 1:
        return managed[0]
    if len(managed) > 1:
        logger.warning(
            "pg_recovery_ambiguous_service",
            candidates=sorted(managed),
            hint="set PG_SERVICE_NAME to the Klick POS owned service",
        )
    return None


# ---------------------------------------------------------------------------
# Watchdog
# ---------------------------------------------------------------------------


@dataclass
class DatabaseWatchdog:
    """Polls the database, starts the owned service, verifies real readiness."""

    service_name: str
    probe: Callable[[], bool]
    control: WindowsServiceControl
    limiter: RecoveryLimiter = field(default_factory=RecoveryLimiter)
    unhealthy_interval: float = 2.0
    healthy_interval: float = 10.0
    ready_timeout: float = 60.0
    ready_poll: float = 0.5
    #: Test hook: override the wait hint for pending SCM states.
    pending_wait_seconds: float | None = None
    sleep: Callable[[float], "asyncio.Future"] = asyncio.sleep
    on_recovered: Callable[[], None] | None = None
    scm_call_timeout: float = SCM_CALL_TIMEOUT_SECONDS

    _task: "asyncio.Task | None" = None
    _stopping: bool = False
    _latched: bool = False
    _outage: dict[str, object] | None = None
    _outage_started_monotonic: float = 0.0

    # -- lifecycle -------------------------------------------------------

    def start(self) -> None:
        if self._task is None:
            _set_state("degraded", service=self.service_name)
            self._task = asyncio.create_task(self._run(), name="pg-db-recovery")

    async def stop(self) -> None:
        self._stopping = True
        if self._task is not None:
            self._task.cancel()
            try:
                await self._task
            except (asyncio.CancelledError, Exception):
                pass
            self._task = None

    # -- helpers ---------------------------------------------------------

    async def _scm(self, fn: Callable[[], object]) -> object | None:
        """Run one SCM call off the loop, with a hard timeout."""
        try:
            return await asyncio.wait_for(
                asyncio.to_thread(fn), timeout=self.scm_call_timeout
            )
        except asyncio.TimeoutError:
            logger.error("pg_scm_call_timeout", call=getattr(fn, "__name__", "scm"))
            return None
        except Exception as exc:  # pragma: no cover - defensive
            logger.error("pg_scm_call_failed", error=type(exc).__name__)
            return None

    async def _status(self) -> ServiceStatus | None:
        result = await self._scm(self.control.query_status)
        return result if isinstance(result, ServiceStatus) else None

    def _pending_timeout(self, status: ServiceStatus) -> float:
        if self.pending_wait_seconds is not None:
            return self.pending_wait_seconds
        return min(
            PENDING_WAIT_MAX_SECONDS,
            max(PENDING_WAIT_MIN_SECONDS, status.wait_hint_ms / 1000.0 or 10.0),
        )

    async def _wait_for_state(self, target: int, timeout: float) -> bool:
        """Poll the SCM until [target] (or a terminal state) within [timeout]."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            status = await self._status()
            if status is None:
                return False
            if status.state == target:
                return True
            if status.state == SERVICE_STOPPED:
                return False
            await self.sleep(0.4)
        return False

    # -- outage bookkeeping ----------------------------------------------

    @staticmethod
    def _stop_reason(status: ServiceStatus | None) -> dict[str, object]:
        """Why the service stopped — numeric SCM answer, never localized."""
        return {
            "detected_scm_state": None if status is None else status.state,
            "detected_scm_state_name": (
                None if status is None else status.state_name
            ),
            "detected_win32_exit_code": (
                None if status is None else status.win32_exit_code
            ),
            "detected_service_exit_code": (
                None if status is None else status.service_exit_code
            ),
        }

    @staticmethod
    def _final_state(status: ServiceStatus | None) -> dict[str, object]:
        """The SCM answer when the outage record closes (recovery result)."""
        return {
            "final_scm_state": None if status is None else status.state,
            "final_scm_state_name": None if status is None else status.state_name,
            "final_win32_exit_code": (
                None if status is None else status.win32_exit_code
            ),
            "final_service_exit_code": (
                None if status is None else status.service_exit_code
            ),
        }

    def _open_outage(self, status: ServiceStatus | None) -> None:
        self._outage_started_monotonic = time.monotonic()
        self._outage = {
            "detected_at": _utc_now(),
            "attempts": 0,
            "outcome": "open",
            **self._stop_reason(status),
            **self._final_state(status),
        }
        # `attempts` counts the current outage only.
        _snapshot.attempts = 0
        logger.warning("pg_outage_detected", **(status.as_log() if status else {}))

    def _observe(self, status: ServiceStatus | None) -> None:
        """Record/refine the stop reason *before* any start attempt.

        The first sample of a crashed service can still be STOP_PENDING with
        a zero exit code; ``dwWin32ExitCode`` only becomes authoritative once
        the SCM reaches STOPPED.  Refreshing stops as soon as the watchdog
        has issued a start, so the record always describes the outage and
        never the watchdog's own recovery.
        """
        if self._outage is None:
            self._open_outage(status)
            return
        if status is None:
            return
        if int(self._outage.get("attempts") or 0) != 0:
            return
        if status.state != SERVICE_STOPPED:
            return
        self._outage.update(self._stop_reason(status))

    def _close_outage(self, outcome: str, status: ServiceStatus | None = None) -> None:
        if self._outage is None:
            return
        self._outage.update(self._final_state(status))
        self._outage["outcome"] = outcome
        self._outage["ended_at"] = _utc_now()
        self._outage["duration_seconds"] = round(
            time.monotonic() - self._outage_started_monotonic, 1
        )
        _snapshot.last_outage = dict(self._outage)
        self._outage = None

    # -- loop ------------------------------------------------------------

    async def _run(self) -> None:
        while not self._stopping:
            try:
                healthy = await asyncio.to_thread(self.probe)
            except Exception as exc:  # a probe failure is an outage, not a crash
                logger.debug("db_probe_failed", error=str(exc))
                healthy = False

            if healthy:
                self._on_healthy()
                await self.sleep(self.healthy_interval)
                continue

            if _snapshot.state in ("unknown", "healthy"):
                _set_state("degraded", service=self.service_name)
            if self._outage is None:
                self._open_outage(await self._status())

            if not self._latched:
                try:
                    await self._attempt_recovery()
                except Exception as exc:  # never kill the watchdog
                    logger.error("db_recovery_attempt_failed", error=str(exc))
                    _set_state("failed", last_error=type(exc).__name__)
                    self._latched = True
                    self._close_outage("error")

            await self.sleep(self.unhealthy_interval)

    def _on_healthy(self) -> None:
        was_outage = self._outage is not None
        if _snapshot.state != "healthy" or _snapshot.attempts:
            logger.info(
                "db_recovery_healthy",
                service=self.service_name,
                attempts=self.limiter.attempts,
            )
        # `attempts` describes the current outage only; `last_outage.attempts`
        # keeps the count of the outage that just ended.
        _set_state("healthy", last_error=None, attempts=0)
        if was_outage:
            self._close_outage("recovered")
        self.limiter.reset()
        self._latched = False

    async def _attempt_recovery(self) -> None:
        status = await self._status()
        if status is None:
            _set_state("scm_unavailable", last_error="scm_unavailable")
            logger.error("pg_scm_unavailable", service=self.service_name)
            return

        self._observe(status)
        logger.info("pg_scm_state", service=self.service_name, **status.as_log())

        if status.state in PENDING_STATES:
            _set_state("recovering", service=self.service_name)
            timeout = self._pending_timeout(status)
            if await self._wait_for_state(SERVICE_RUNNING, timeout):
                status = await self._status() or status
            else:
                _set_state("start_timeout", last_error="start_timeout")
                logger.warning(
                    "pg_service_pending_timeout",
                    service=self.service_name,
                    timeout_seconds=timeout,
                    **(status.as_log()),
                )
                self._close_outage("start_timeout", await self._status())
                return

        if status.state == SERVICE_STOPPED:
            if self.limiter.exhausted:
                self._latch("failed", "recovery_limit")
                self._close_outage("recovery_limit", status)
                return

            if not self.limiter.allow():
                _set_state("degraded", last_error="cooldown")
                logger.info(
                    "pg_recovery_cooldown",
                    service=self.service_name,
                    attempts=self.limiter.attempts,
                    max_attempts=self.limiter.max_attempts,
                )
                return

            self.limiter.record()
            assert self._outage is not None
            self._outage["attempts"] = int(self._outage.get("attempts") or 0) + 1
            _set_state(
                "recovering",
                service=self.service_name,
                attempts=int(self._outage["attempts"]),
                last_error=None,
            )
            logger.warning(
                "pg_recovery_attempt",
                service=self.service_name,
                attempt=self.limiter.attempts,
            )
            outcome = await self._scm(self.control.start)
            if not isinstance(outcome, RecoveryOutcome):
                outcome = RecoveryOutcome.FAILED

            if outcome is RecoveryOutcome.DISABLED:
                self._latch("disabled", "service_disabled")
                logger.error(
                    "pg_service_disabled",
                    service=self.service_name,
                    hint="the service is disabled; an administrator must enable it",
                )
                self._close_outage("service_disabled", status)
                return
            if outcome is RecoveryOutcome.DENIED:
                self._latch("failed", "access_denied")
                logger.error(
                    "pg_recovery_denied",
                    service=self.service_name,
                    hint=(
                        "the service account lacks SERVICE_START on this service; "
                        "apply the recovery ACE (installer or lab helper)"
                    ),
                )
                self._close_outage("access_denied", status)
                return
            if outcome is RecoveryOutcome.NOT_FOUND:
                self._latch("failed", "service_not_found")
                logger.error("pg_recovery_service_missing", service=self.service_name)
                self._close_outage("service_not_found", status)
                return
            if outcome is RecoveryOutcome.TIMEOUT:
                _set_state("start_timeout", last_error="start_timeout")
                self._close_outage("start_timeout", status)
                return
            if outcome is RecoveryOutcome.FAILED:
                _set_state("degraded", last_error="start_failed")
                logger.error(
                    "pg_recovery_start_failed",
                    service=self.service_name,
                    attempt=self.limiter.attempts,
                )
                return

            # STARTED / ALREADY_RUNNING / PENDING: wait for the SCM to settle,
            # bounded by the wait hint, before asking the database anything.
            timeout = self._pending_timeout(status)
            reached = await self._wait_for_state(SERVICE_RUNNING, timeout)
            status = await self._status() or status
            if not reached:
                _set_state("start_timeout", last_error="start_timeout")
                logger.warning(
                    "pg_service_pending_timeout",
                    service=self.service_name,
                    timeout_seconds=timeout,
                    **status.as_log(),
                )
                self._close_outage("start_timeout", status)
                return

        # The service is running; only a real connection with the
        # application credentials proves readiness.
        ready = await self._wait_until_ready()
        if ready:
            _set_state("healthy", last_error=None, attempts=0)
            logger.info("db_recovery_ready", service=self.service_name)
            self.limiter.reset()
            self._latched = False
            self._dispose_pool()
            self._close_outage("recovered", await self._status())
            if self.on_recovered is not None:
                self.on_recovered()
            return

        status = await self._status()
        _set_state("running_not_ready", last_error="not_ready")
        logger.warning(
            "db_recovery_not_ready",
            service=self.service_name,
            **(status.as_log() if status else {}),
        )
        self._close_outage("running_not_ready", status)

    def _latch(self, state: str, reason: str) -> None:
        if not self._latched:
            logger.error(
                "pg_recovery_terminal_state",
                state=state,
                reason=reason,
                service=self.service_name,
                attempts=self.limiter.attempts,
            )
        _set_state(state, last_error=reason)
        self._latched = True

    async def _wait_until_ready(self) -> bool:
        deadline = time.monotonic() + self.ready_timeout
        while time.monotonic() < deadline:
            if await asyncio.to_thread(self.probe):
                return True
            await self.sleep(self.ready_poll)
        return False

    @staticmethod
    def _dispose_pool() -> None:
        try:
            from app.db.engine import dispose_engine_pool

            dispose_engine_pool()
        except Exception as exc:  # pragma: no cover - defensive
            logger.debug("db_pool_dispose_failed", error=str(exc))


# ---------------------------------------------------------------------------
# Factory used by the application lifespan
# ---------------------------------------------------------------------------


def _probe_database() -> bool:
    """One real connection check (``SELECT 1``) — never the service state."""
    from sqlalchemy import text

    from app.db.engine import get_engine

    try:
        with get_engine().connect() as connection:
            connection.execute(text("SELECT 1"))
        return True
    except Exception:
        return False


def _dev_lab_decision() -> tuple[bool, str]:
    """Whether the watchdog may run outside production (lab only).

    Deliberately reads the PROCESS environment, not ``.env``: a stray entry
    in a configuration file can never enable service control on a developer
    machine.  All four conditions are required.
    """
    if settings.APP_ENV == "production":
        return True, "production"
    if settings.APP_ENV != "development":
        return False, "environment"
    if (os.environ.get("DEV_RECOVERY_LAB") or "").strip() != "1":
        return False, "lab_flag_missing"
    env_service = (os.environ.get("PG_SERVICE_NAME") or "").strip()
    if not env_service:
        return False, "service_not_from_environment"
    if not env_service.lower().startswith(LAB_SERVICE_PREFIX):
        return False, "not_a_lab_service"
    if int(settings.PORT) == 8000:
        return False, "production_port"
    return True, "development_lab"


def start_watchdog() -> DatabaseWatchdog | None:
    """Start the watchdog, or explain (in ``/health``) why it stays inert."""
    if sys.platform != "win32":
        _set_state("unmanaged", last_error="not_windows")
        return None

    allowed, mode = _dev_lab_decision()
    if not allowed:
        _set_state("unmanaged", last_error=mode)
        logger.info("db_recovery_inactive", reason=mode)
        return None

    if (settings.DATABASE_URL or "").startswith("sqlite"):
        _set_state("unmanaged", last_error="sqlite")
        return None

    service = resolve_managed_service()
    if not service:
        _set_state("unmanaged", last_error="no_owned_service")
        logger.info(
            "db_recovery_inactive",
            reason="no_owned_service",
            hint=(
                "no Klick POS-owned PostgreSQL service is configured; "
                "externally managed databases are never started by the API"
            ),
        )
        return None

    expectation = build_ownership_expectation(service)
    owned, reason = verify_service_ownership(expectation)
    if not owned:
        _set_state("unmanaged", last_error=reason)
        logger.error(
            "pg_recovery_ownership_refused",
            service=service,
            reason=reason,
            expected_data_dir=expectation.data_dir,
            expected_port=expectation.port,
        )
        return None

    if mode == "development_lab":
        logger.warning(
            "dev_recovery_lab_mode",
            service=service,
            port=settings.PORT,
            data_dir=expectation.data_dir,
            hint="development lab only — never for a customer installation",
        )

    watchdog = DatabaseWatchdog(
        service_name=service,
        probe=_probe_database,
        control=WindowsServiceControl(service),
    )
    watchdog.start()
    logger.info("db_recovery_watchdog_started", service=service, mode=mode)
    return watchdog
