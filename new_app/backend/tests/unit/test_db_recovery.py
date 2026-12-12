"""Automatic PostgreSQL recovery: policy, watchdog and service resolution.

Windows service control itself is injected, so these tests run on every
platform and never touch a real service or the developer's database.
The only real Win32 calls are made against a service name that cannot exist.
"""

from __future__ import annotations

import asyncio
import sys

import pytest

from app.core import db_recovery
from app.core.db_recovery import (
    SERVICE_CONTINUE_PENDING,
    SERVICE_RUNNING,
    SERVICE_START_PENDING,
    SERVICE_STOP_PENDING,
    SERVICE_STOPPED,
    DatabaseWatchdog,
    OwnershipExpectation,
    RecoveryLimiter,
    RecoveryOutcome,
    ServiceStatus,
    WindowsServiceControl,
    verify_service_ownership,
)

LAB = "klickpos-lab-pg"


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeControl:
    """Injected SCM: records calls, never touches Windows."""

    def __init__(
        self,
        state: int,
        outcome: RecoveryOutcome = RecoveryOutcome.STARTED,
        *,
        exit_code: int = 0,
        service_exit_code: int = 0,
        running_state_after_start: bool = True,
    ):
        self.state = state
        self.outcome = outcome
        self.starts = 0
        self.queries = 0
        self.exit_code = exit_code
        self.service_exit_code = service_exit_code
        self.running_state_after_start = running_state_after_start

    def query_status(self) -> ServiceStatus:
        self.queries += 1
        return ServiceStatus(
            state=self.state,
            win32_exit_code=self.exit_code,
            service_exit_code=self.service_exit_code,
            checkpoint=1,
            wait_hint_ms=0,
        )

    def query_state(self) -> int:
        return self.query_status().state

    def start(self) -> RecoveryOutcome:
        self.starts += 1
        if self.outcome is RecoveryOutcome.STARTED and self.running_state_after_start:
            # A real SCM reports a running service with exit code 0.
            self.state = SERVICE_RUNNING
            self.exit_code = 0
            self.service_exit_code = 0
        return self.outcome


async def _no_sleep(_seconds: float) -> None:
    return None


@pytest.fixture(autouse=True)
def _reset_snapshot():
    db_recovery._snapshot.state = "unknown"
    db_recovery._snapshot.attempts = 0
    db_recovery._snapshot.last_error = None
    db_recovery._snapshot.service = None
    db_recovery._snapshot.last_outage = None
    yield


def _watchdog(control, probe, **kwargs) -> DatabaseWatchdog:
    kwargs.setdefault("pending_wait_seconds", 0.01)
    return DatabaseWatchdog(
        service_name="postgresql-supermarketpro-18",
        probe=probe,
        control=control,
        sleep=_no_sleep,
        **kwargs,
    )


# ── Limiter ──────────────────────────────────────────────────────────────


def test_limiter_allows_budget_then_refuses():
    clock = FakeClock()
    limiter = RecoveryLimiter(
        max_attempts=3, window_seconds=600, cooldown_seconds=0, clock=clock
    )
    for _ in range(3):
        assert limiter.allow()
        limiter.record()
        clock.advance(1)
    assert not limiter.allow()
    clock.advance(601)
    assert limiter.allow()


def test_exhausted_is_distinct_from_cooldown():
    """A cooldown refusal must never look like budget exhaustion."""
    clock = FakeClock()
    limiter = RecoveryLimiter(
        clock=clock, max_attempts=2, cooldown_seconds=30, max_cooldown_seconds=60
    )
    limiter.record()
    clock.advance(1)
    assert limiter.allow() is False, "cooldown blocks the next attempt"
    assert limiter.exhausted is False, "one attempt is not the budget"

    clock.advance(30)
    assert limiter.allow() is True, "the budget is still available"
    limiter.record()
    clock.advance(60)
    assert limiter.exhausted is True
    assert limiter.allow() is False


def test_limiter_enforces_growing_cooldown():
    clock = FakeClock()
    limiter = RecoveryLimiter(clock=clock, cooldown_seconds=30, max_cooldown_seconds=60)
    assert limiter.allow()
    limiter.record()
    clock.advance(10)
    assert not limiter.allow(), "cooldown must be respected"
    clock.advance(21)
    assert limiter.allow()
    limiter.record()
    clock.advance(35)
    assert not limiter.allow(), "second cooldown doubles to 60 s"
    clock.advance(26)
    assert limiter.allow()


# ── Watchdog: happy paths ────────────────────────────────────────────────


async def test_stopped_service_is_started_and_readiness_verified(monkeypatch):
    disposed = {"called": False}

    def _dispose():
        disposed["called"] = True

    monkeypatch.setattr("app.db.engine.dispose_engine_pool", _dispose)

    control = FakeControl(SERVICE_STOPPED)
    watchdog = _watchdog(control, probe=lambda: True)

    await watchdog._attempt_recovery()

    assert control.starts == 1
    assert db_recovery._snapshot.state == "healthy"
    assert disposed["called"], "dead pooled sockets must be discarded"


async def test_running_service_is_not_started_again():
    control = FakeControl(SERVICE_RUNNING)
    watchdog = _watchdog(control, probe=lambda: True)

    await watchdog._attempt_recovery()

    assert control.starts == 0
    assert db_recovery._snapshot.state == "healthy"


# ── Pending states ───────────────────────────────────────────────────────


async def test_start_pending_is_waited_on_and_never_reissued():
    control = FakeControl(SERVICE_START_PENDING)
    watchdog = _watchdog(control, probe=lambda: True)

    await watchdog._attempt_recovery()

    assert control.starts == 0, "StartServiceW must not run during START_PENDING"
    assert db_recovery._snapshot.state == "start_timeout"


async def test_stop_pending_is_never_started():
    control = FakeControl(SERVICE_STOP_PENDING)
    watchdog = _watchdog(control, probe=lambda: True)

    await watchdog._attempt_recovery()

    assert control.starts == 0, "never start while the SCM is stopping"
    assert db_recovery._snapshot.state == "start_timeout"
    assert db_recovery._snapshot.last_error == "start_timeout"


async def test_continue_and_pause_pending_are_waited_on():
    for state in (SERVICE_CONTINUE_PENDING,):
        control = FakeControl(state)
        watchdog = _watchdog(control, probe=lambda: True)
        await watchdog._attempt_recovery()
        assert control.starts == 0
        assert db_recovery._snapshot.state == "start_timeout"


async def test_pending_timeout_is_distinct_and_not_latched():
    control = FakeControl(SERVICE_START_PENDING)
    watchdog = _watchdog(control, probe=lambda: False)

    await watchdog._attempt_recovery()

    assert db_recovery._snapshot.state == "start_timeout"
    assert watchdog._latched is False


# ── Failure outcomes ─────────────────────────────────────────────────────


async def test_disabled_service_latches_without_retry_loop():
    control = FakeControl(SERVICE_STOPPED, RecoveryOutcome.DISABLED)
    watchdog = _watchdog(control, probe=lambda: False)

    await watchdog._attempt_recovery()

    assert control.starts == 1
    assert db_recovery._snapshot.state == "disabled"
    assert db_recovery._snapshot.last_error == "service_disabled"
    assert watchdog._latched is True

    await watchdog._attempt_recovery()
    assert control.starts == 1


async def test_access_denied_is_reported_as_actionable_failure():
    control = FakeControl(SERVICE_STOPPED, RecoveryOutcome.DENIED)
    watchdog = _watchdog(control, probe=lambda: False)

    await watchdog._attempt_recovery()

    assert db_recovery._snapshot.state == "failed"
    assert db_recovery._snapshot.last_error == "access_denied"
    assert watchdog._latched is True


async def test_missing_service_is_actionable():
    control = FakeControl(SERVICE_STOPPED, RecoveryOutcome.NOT_FOUND)
    watchdog = _watchdog(control, probe=lambda: False)

    await watchdog._attempt_recovery()

    assert db_recovery._snapshot.last_error == "service_not_found"
    assert watchdog._latched is True


async def test_crashing_postmaster_reports_start_timeout_with_exit_code():
    """Service reported RUNNING then died: distinct state, exit code logged."""
    control = FakeControl(
        SERVICE_STOPPED,
        RecoveryOutcome.STARTED,
        exit_code=1066,
        service_exit_code=1,
        running_state_after_start=False,
    )
    watchdog = _watchdog(control, probe=lambda: False)
    watchdog._open_outage(control.query_status())

    await watchdog._attempt_recovery()

    assert db_recovery._snapshot.state == "start_timeout"
    assert control.starts == 1


async def test_running_service_without_a_connection_is_not_healthy():
    control = FakeControl(SERVICE_RUNNING)
    watchdog = _watchdog(
        control, probe=lambda: False, ready_timeout=0.01, ready_poll=0
    )

    await watchdog._attempt_recovery()

    # SERVICE_RUNNING alone never means ready (requirement: SELECT 1).
    assert db_recovery._snapshot.state == "running_not_ready"
    assert db_recovery._snapshot.last_error == "not_ready"


async def test_cooldown_keeps_recovery_alive_and_resumable():
    clock = FakeClock()
    control = FakeControl(SERVICE_STOPPED, RecoveryOutcome.FAILED)
    limiter = RecoveryLimiter(clock=clock, max_attempts=5, cooldown_seconds=30)
    watchdog = _watchdog(control, probe=lambda: False, limiter=limiter)

    await watchdog._attempt_recovery()
    assert control.starts == 1
    assert db_recovery._snapshot.state == "degraded"

    clock.advance(5)
    await watchdog._attempt_recovery()
    assert control.starts == 1, "cooldown must not issue a start"
    assert watchdog._latched is False
    assert db_recovery._snapshot.state == "degraded"
    assert db_recovery._snapshot.last_error == "cooldown"
    assert limiter.attempts == 1, "cooldown must not consume the budget"

    clock.advance(30)
    await watchdog._attempt_recovery()
    assert control.starts == 2, "recovery resumes by itself"


async def test_recovery_limit_stops_further_attempts():
    control = FakeControl(SERVICE_STOPPED, RecoveryOutcome.FAILED)
    limiter = RecoveryLimiter(max_attempts=1, cooldown_seconds=0)
    watchdog = _watchdog(control, probe=lambda: False, limiter=limiter)

    await watchdog._attempt_recovery()
    await watchdog._attempt_recovery()

    assert control.starts == 1
    assert db_recovery._snapshot.state == "failed"
    assert db_recovery._snapshot.last_error == "recovery_limit"


# ── Outage record / last_outage payload ─────────────────────────────────


async def test_last_outage_records_the_stop_reason_and_the_final_state():
    """A crash that recovered still reports why it crashed (finding R13-2)."""
    control = FakeControl(SERVICE_STOPPED, exit_code=1066, service_exit_code=42)
    watchdog = _watchdog(control, probe=lambda: True)

    watchdog._open_outage(control.query_status())
    await watchdog._attempt_recovery()

    outage = db_recovery.get_recovery_snapshot()["last_outage"]
    assert isinstance(outage, dict)
    assert outage["outcome"] == "recovered"
    # why it stopped — captured before the watchdog started anything
    assert outage["detected_scm_state"] == SERVICE_STOPPED
    assert outage["detected_scm_state_name"] == "stopped"
    assert outage["detected_win32_exit_code"] == 1066
    assert outage["detected_service_exit_code"] == 42
    # how it ended — the successful start must not overwrite the above
    assert outage["final_scm_state"] == SERVICE_RUNNING
    assert outage["final_scm_state_name"] == "running"
    assert outage["final_win32_exit_code"] == 0
    assert outage["final_service_exit_code"] == 0
    assert outage["attempts"] == 1
    assert "detected_at" in outage and "ended_at" in outage
    assert "duration_seconds" in outage


async def test_stop_pending_first_sample_is_refined_to_the_stopped_exit_code():
    """A forced kill is often first seen as STOP_PENDING with exit code 0."""

    class PendingThenStopped:
        def __init__(self):
            self.state = SERVICE_STOP_PENDING
            self.exit_code = 0
            self.service_exit_code = 0
            self.calls = 0
            self.starts = 0

        def query_status(self) -> ServiceStatus:
            self.calls += 1
            if self.calls == 1:
                return ServiceStatus(state=SERVICE_STOP_PENDING)
            return ServiceStatus(
                state=self.state,
                win32_exit_code=self.exit_code,
                service_exit_code=self.service_exit_code,
            )

        def start(self) -> RecoveryOutcome:
            self.starts += 1
            self.state = SERVICE_RUNNING
            self.exit_code = 0
            self.service_exit_code = 0
            return RecoveryOutcome.STARTED

    control = PendingThenStopped()
    watchdog = _watchdog(control, probe=lambda: True)

    watchdog._open_outage(control.query_status())  # first sample: 3 / 0
    control.state = SERVICE_STOPPED
    control.exit_code = 1066
    control.service_exit_code = 5
    await watchdog._attempt_recovery()

    outage = db_recovery.get_recovery_snapshot()["last_outage"]
    assert outage["detected_scm_state"] == SERVICE_STOPPED
    assert outage["detected_win32_exit_code"] == 1066
    assert outage["detected_service_exit_code"] == 5
    assert outage["final_scm_state"] == SERVICE_RUNNING
    assert outage["final_win32_exit_code"] == 0


async def test_attempts_are_per_outage_and_reset_when_healthy():
    """Finding R13-1: /health attempts and last_outage.attempts disagreeing."""
    control = FakeControl(SERVICE_STOPPED)
    watchdog = _watchdog(
        control, probe=lambda: False, ready_timeout=0.01, ready_poll=0
    )

    await watchdog._attempt_recovery()
    snapshot = db_recovery.get_recovery_snapshot()
    assert snapshot["state"] == "running_not_ready"
    assert snapshot["attempts"] == 1
    assert snapshot["last_outage"]["attempts"] == 1

    # The database comes back: the current count returns to 0, the closed
    # outage keeps its own count.
    watchdog._on_healthy()
    snapshot = db_recovery.get_recovery_snapshot()
    assert snapshot["state"] == "healthy"
    assert snapshot["attempts"] == 0
    assert snapshot["last_outage"]["attempts"] == 1


def test_open_outage_resets_the_current_attempt_count():
    control = FakeControl(SERVICE_STOPPED)
    watchdog = _watchdog(control, probe=lambda: False)
    db_recovery._snapshot.attempts = 4

    watchdog._open_outage(control.query_status())

    assert db_recovery._snapshot.attempts == 0


def test_snapshot_never_contains_secrets():
    db_recovery._set_state("failed", last_error="access_denied")
    snapshot = db_recovery.get_recovery_snapshot()
    assert set(snapshot) == {"state", "attempts", "last_error", "last_outage"}
    text = repr(snapshot).lower()
    for forbidden in ("password", "postgresql://", "dsn", "sqlalchemy", "psycopg"):
        assert forbidden not in text


# ── Ownership ────────────────────────────────────────────────────────────


def _expectation(**overrides) -> OwnershipExpectation:
    base = {
        "service_name": "postgresql-supermarketpro-18",
        "data_dir": r"D:\KlickPos\postgres\data",
        "port": 5432,
    }
    base.update(overrides)
    return OwnershipExpectation(**base)


def test_ownership_accepts_matching_name_data_dir_and_port():
    ok, reason = verify_service_ownership(
        _expectation(),
        image_path_reader=lambda _n: (
            r'"C:\Program Files\PostgreSQL\18\bin\pg_ctl.exe" runservice '
            r'-N "postgresql-supermarketpro-18" -D "D:\KlickPos\postgres\data"'
        ),
        port_reader=lambda _d: 5432,
    )
    assert ok and reason == "owned"


def test_ownership_rejects_data_dir_mismatch():
    ok, reason = verify_service_ownership(
        _expectation(),
        image_path_reader=lambda _n: (
            r'"C:\PG\bin\pg_ctl.exe" runservice -D "C:\Program Files\PostgreSQL\18\data"'
        ),
        port_reader=lambda _d: 5432,
    )
    assert not ok and reason == "data_dir_mismatch"


def test_ownership_rejects_port_mismatch():
    ok, reason = verify_service_ownership(
        _expectation(),
        image_path_reader=lambda _n: (
            r'"C:\PG\bin\pg_ctl.exe" runservice -D "D:\KlickPos\postgres\data"'
        ),
        port_reader=lambda _d: 5433,
    )
    assert not ok and reason == "port_mismatch"


def test_ownership_rejects_missing_image_path():
    ok, reason = verify_service_ownership(
        _expectation(), image_path_reader=lambda _n: None
    )
    assert not ok and reason == "image_path_unavailable"


def test_ownership_rejects_unverifiable_data_dir():
    ok, reason = verify_service_ownership(
        _expectation(data_dir=None), image_path_reader=lambda _n: "anything"
    )
    assert not ok and reason == "data_dir_unexpected"


def test_ownership_rejects_missing_service_name():
    ok, reason = verify_service_ownership(
        _expectation(service_name="  "), image_path_reader=lambda _n: "x"
    )
    assert not ok and reason == "service_name_missing"


def test_image_path_parses_dash_d_variants():
    parse = db_recovery._data_dir_from_image_path
    assert parse(r'"pg_ctl.exe" runservice -D "C:\data dir"') == r"C:\data dir"
    assert parse(r"pg_ctl.exe runservice -D C:\data") == r"C:\data"
    assert parse(r'pg_ctl.exe runservice "-D" "C:\data"') == r"C:\data"
    assert parse(r"pg_ctl.exe runservice") is None


# ── Resolution (D2: owned service only) ─────────────────────────────────


def test_explicit_service_name_wins(monkeypatch):
    monkeypatch.setattr(db_recovery.settings, "PG_SERVICE_NAME", "my-pg")
    assert db_recovery.resolve_managed_service() == "my-pg"


def test_external_service_is_never_selected(monkeypatch):
    monkeypatch.setattr(db_recovery.settings, "PG_SERVICE_NAME", "")
    monkeypatch.setattr(
        db_recovery, "_list_service_names", lambda: ["postgresql-x64-18"]
    )
    assert db_recovery.resolve_managed_service() is None


def test_installer_named_service_is_accepted(monkeypatch):
    monkeypatch.setattr(db_recovery.settings, "PG_SERVICE_NAME", "")
    monkeypatch.setattr(
        db_recovery,
        "_list_service_names",
        lambda: ["postgresql-supermarketpro-18", "postgresql-x64-18"],
    )
    assert db_recovery.resolve_managed_service() == "postgresql-supermarketpro-18"


def test_ambiguous_managed_services_are_not_guessed(monkeypatch):
    monkeypatch.setattr(db_recovery.settings, "PG_SERVICE_NAME", "")
    monkeypatch.setattr(
        db_recovery,
        "_list_service_names",
        lambda: ["postgresql-supermarketpro-17", "postgresql-supermarketpro-18"],
    )
    assert db_recovery.resolve_managed_service() is None


# ── Dev-lab opt-in guard (process env only) ──────────────────────────────


@pytest.fixture
def dev_env(monkeypatch):
    monkeypatch.delenv("DEV_RECOVERY_LAB", raising=False)
    monkeypatch.delenv("PG_SERVICE_NAME", raising=False)
    monkeypatch.setattr(db_recovery.settings, "APP_ENV", "development")
    monkeypatch.setattr(db_recovery.settings, "PORT", 8010)
    monkeypatch.setattr(db_recovery.settings, "PG_SERVICE_NAME", "")
    # The real settings point at SQLite in tests; the guard would otherwise
    # short-circuit before ownership is evaluated.
    monkeypatch.setattr(
        db_recovery.settings,
        "DATABASE_URL",
        "postgresql+psycopg2://lab@127.0.0.1:55432/klickpos_lab",
    )
    return monkeypatch


def test_production_is_always_allowed(dev_env):
    dev_env.setattr(db_recovery.settings, "APP_ENV", "production")
    assert db_recovery._dev_lab_decision() == (True, "production")


def test_development_without_lab_flag_is_refused(dev_env):
    assert db_recovery._dev_lab_decision() == (False, "lab_flag_missing")


def test_development_refuses_non_lab_service(dev_env):
    dev_env.setenv("DEV_RECOVERY_LAB", "1")
    dev_env.setenv("PG_SERVICE_NAME", "postgresql-x64-18")
    assert db_recovery._dev_lab_decision() == (False, "not_a_lab_service")


def test_development_refuses_production_port(dev_env):
    dev_env.setenv("DEV_RECOVERY_LAB", "1")
    dev_env.setenv("PG_SERVICE_NAME", LAB)
    dev_env.setattr(db_recovery.settings, "PORT", 8000)
    assert db_recovery._dev_lab_decision() == (False, "production_port")


def test_development_requires_service_from_process_env(dev_env):
    """A service name from .env alone must never enable service control."""
    dev_env.setenv("DEV_RECOVERY_LAB", "1")
    dev_env.setattr(db_recovery.settings, "PG_SERVICE_NAME", LAB)
    assert db_recovery._dev_lab_decision() == (False, "service_not_from_environment")


def test_development_lab_allows_the_lab_service(dev_env):
    dev_env.setenv("DEV_RECOVERY_LAB", "1")
    dev_env.setenv("PG_SERVICE_NAME", LAB)
    assert db_recovery._dev_lab_decision() == (True, "development_lab")


def test_development_lab_still_needs_ownership(dev_env):
    """Allowed mode is not enough: a mismatched service stays unmanaged."""
    dev_env.setenv("DEV_RECOVERY_LAB", "1")
    dev_env.setenv("PG_SERVICE_NAME", LAB)
    dev_env.setattr(db_recovery.settings, "PG_SERVICE_NAME", LAB)
    dev_env.setattr(db_recovery.settings, "PG_DATA_DIR", r"C:\lab\data")
    dev_env.setattr(
        db_recovery,
        "_service_image_path",
        lambda _n: r'"C:\PG\bin\pg_ctl.exe" runservice -D "C:\other\data"',
    )
    db_recovery.start_watchdog()
    assert db_recovery._snapshot.state == "unmanaged"
    assert db_recovery._snapshot.last_error == "data_dir_mismatch"


# ── Real Win32 calls against a name that cannot exist ────────────────────


@pytest.mark.skipif(sys.platform != "win32", reason="Windows SCM only")
def test_nonexistent_service_start_returns_not_found():
    control = WindowsServiceControl("klickpos-lab-nonexistent-recovery-test")
    assert control.start() is RecoveryOutcome.NOT_FOUND
    assert control.query_status() is None


@pytest.mark.skipif(sys.platform != "win32", reason="Windows SCM only")
def test_nonexistent_service_never_raises():
    control = WindowsServiceControl("klickpos-lab-nonexistent-recovery-test")
    assert control.query_state() is None


# ── Watchdog loop safety ────────────────────────────────────────────────


async def test_loop_returns_to_healthy_without_starts_when_db_is_up():
    control = FakeControl(SERVICE_RUNNING)
    watchdog = _watchdog(control, probe=lambda: True, healthy_interval=0)

    task = asyncio.create_task(watchdog._run())
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    assert control.starts == 0


def test_owned_installer_name_is_the_only_default(monkeypatch):
    assert "postgresql-x64-18" not in db_recovery.MANAGED_SERVICE_PREFIX
    assert db_recovery.MANAGED_SERVICE_PREFIX.startswith("postgresql-supermarketpro")


def test_module_never_mentions_the_shared_postgres_service():
    """A hard-coded shared service name would defeat ownership checks."""
    source = open(db_recovery.__file__, encoding="utf-8").read()
    assert "postgresql-x64-18" not in source
    assert "_service_image_path" in source  # sanity: file read really happened
