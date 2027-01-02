"""Supermarket Pro Backend Application."""

from contextlib import asynccontextmanager

import structlog
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app.api.v1.router import api_router
from app.business_backup.maintenance import GATE, MaintenanceMiddleware
from app.business_backup.service import recover_pending_restore_on_startup
from app.core.config import (
    DataDirectoryError,
    ensure_data_dirs,
    legacy_data_locations,
    settings,
)
from app.core.exceptions import register_exception_handlers
from app.core.logging import setup_logging
from app.core.middleware import RequestIDMiddleware
from app.discovery.responder import start_discovery, stop_discovery
from app.licensing.trial import TrialManager
from app.licensing.verification_keys import VerificationKeysError, load_verification_keys

logger = structlog.get_logger(__name__)


def start_trial() -> bool:
    """Start (or re-attach to) this installation's Free Trial — Phase L1.

    Decision D5: the trial starts on the **first backend start** that finds
    no ``trial.state``; every later start re-attaches to the same state, so
    a restart never resets the 10-day clock.  Called from the lifespan and,
    like the discovery responder, it must never prevent the API from
    serving: any failure is logged and the request path then fails closed
    at the license guard instead.
    """
    try:
        status = TrialManager.from_settings().ensure_started()
    except Exception as exc:  # a state-file failure must never block startup
        logger.warning("trial_state_init_failed", error=str(exc))
        return False
    logger.info(
        "trial_state_ready",
        install_id=status.install_id,
        mode=status.mode,
        expires_at=status.expires_at.isoformat(),
    )
    return True


def _warn_if_license_keys_unusable() -> None:
    """Make a release that cannot verify *any* code visible at startup.

    A package whose ``verification_keys.json`` is missing, empty or
    malformed rejects every activation code at the key lookup, so an
    operator pasting a correctly issued Lifetime code sees only
    ``license_invalid_key`` ("the license key is not valid" on screen)
    and has no way to tell the licence from the build.  That state is
    legal — a trial-only release ships no keys — so startup is never
    blocked; it is simply reported, with the command that fixes it.

    Nothing here reads private material: only the packaged public keys.
    """
    try:
        keys = load_verification_keys(settings.LICENSE_VERIFICATION_KEYS_FILE)
    except (OSError, VerificationKeysError) as exc:
        logger.warning(
            "license_verification_keys_unusable",
            reason=type(exc).__name__,
            hint=(
                "this build cannot verify any activation code; ship the "
                "verification_keys.json produced by `license_generator "
                "provision-release`"
            ),
        )
        return
    if not keys:
        logger.warning(
            "license_verification_keys_empty",
            hint=(
                "this build ships no public verification keys, so every "
                "activation code fails with license_invalid_key; provision "
                "verification_keys.json with `license_generator "
                "provision-release` and rebuild"
            ),
        )


def _warn_if_production_enforcement_is_off() -> None:
    """Never let a production install disable licensing *silently* (R4 §3).

    `Settings` already defaults an omitted ``LICENSE_ENFORCEMENT`` to
    ``trial`` under ``APP_ENV=production``, so this only fires when the
    operator wrote ``off`` on purpose (or a stale configuration carried
    it over).  That choice stays legal — QA, a data-migration window, an
    owner who has not started billing yet — but it must be visible in the
    log instead of passing unnoticed.  Development never warns.
    """
    if settings.APP_ENV == "production" and settings.LICENSE_ENFORCEMENT == "off":
        logger.warning(
            "license_enforcement_disabled_in_production",
            enforcement="off",
            hint=(
                "set LICENSE_ENFORCEMENT=trial (Free Trial) or on (Lifetime or "
                "Free Trial) in <DATA_DIR>/config/.env"
            ),
        )


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Application lifespan: startup and shutdown events.

    Phase 16: when ``DISCOVERY_ENABLED=1`` the UDP discovery responder is
    started here and stopped on shutdown. It binds ONE datagram port and
    is a convenience only — a bind failure never prevents the API from
    serving. With the flag off (default) nothing is bound at all.

    Phase L1: the Free Trial is initialized here on the first backend
    start (D5).  A state-file failure never blocks startup either.

    R1 (Windows production data paths): when ``DATA_DIR`` is configured
    the writable data layout is validated **before** anything writes —
    an inaccessible data root aborts startup with ``DataDirectoryError``
    (fail fast, audit B7) — and any pre-R1 data still sitting inside the
    install tree is reported as a migration hint.  It is never moved
    automatically.  Development (no ``DATA_DIR``) does neither.
    """
    setup_logging(settings.LOG_LEVEL)
    try:
        ensure_data_dirs()
    except DataDirectoryError:
        logger.critical(
            "data_dir_unavailable",
            data_dir=settings.DATA_DIR,
            error_hint="set DATA_DIR to a writable directory outside Program Files",
        )
        raise
    for legacy in legacy_data_locations():
        logger.warning(
            "legacy_data_not_migrated",
            path=str(legacy),
            data_dir=settings.DATA_DIR,
            hint="copy manually to the DATA_DIR layout (docs/R1_DATA_PATHS.md)",
        )
    # Crash-safe restore recovery must finish before normal business
    # requests are accepted.  On an ambiguous state the gate stays closed
    # with a clear diagnostic instead of deleting or guessing anything.
    try:
        restore_recovery = recover_pending_restore_on_startup()
        if restore_recovery.get("status") == "blocked":
            logger.critical(
                "restore_recovery_blocked_at_startup",
                state=restore_recovery.get("state"),
                diagnostic=restore_recovery.get("diagnostic"),
            )
        elif restore_recovery.get("status") not in (None, "none", "completed"):
            logger.warning(
                "restore_recovery_at_startup",
                status=restore_recovery.get("status"),
                diagnostic=restore_recovery.get("diagnostic"),
            )
    except Exception as exc:  # never guess: block instead of serving blindly
        diagnostic = f"restore recovery check failed: {str(exc)[:300]}"
        GATE.block(diagnostic, state="rollback_required")
        logger.critical(
            "restore_recovery_startup_failed",
            diagnostic=diagnostic,
        )
    start_trial()
    _warn_if_license_keys_unusable()
    _warn_if_production_enforcement_is_off()
    discovery_started = start_discovery()

    # Automatic PostgreSQL recovery (production, owned service only).  The
    # watchdog polls the database and starts the service when it is stopped;
    # it never blocks startup and any failure leaves the API serving with a
    # typed 503 (see app/core/db_recovery.py).
    watchdog = None
    try:
        from app.core.db_recovery import start_watchdog

        watchdog = start_watchdog()
    except Exception as exc:  # recovery must never prevent serving
        logger.warning("db_recovery_start_failed", error=str(exc))

    try:
        yield
    finally:
        if watchdog is not None:
            try:
                await watchdog.stop()
            except Exception as exc:  # pragma: no cover - defensive
                logger.warning("db_recovery_stop_failed", error=str(exc))
        if discovery_started:
            stop_discovery()


def create_app() -> FastAPI:
    """Create and configure the FastAPI application."""
    app = FastAPI(
        title="Supermarket Pro API",
        description=(
            "Local-first supermarket POS and management system.\n\n"
            "API version: v1\n"
            "Features: Inventory management, POS, sales, purchases, "
            "customer/supplier management, debt tracking, and reporting."
        ),
        version=settings.VERSION,
        docs_url="/docs" if settings.APP_ENV != "production" else None,
        redoc_url="/redoc" if settings.APP_ENV != "production" else None,
        lifespan=lifespan,
        openapi_tags=[
            {"name": "health", "description": "Liveness and readiness probes"},
            {"name": "system", "description": "System information endpoints"},
        ],
    )

    # Middleware (order matters: first added = outermost)
    app.add_middleware(
        CORSMiddleware,
        allow_origins=settings.CORS_ORIGINS,
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )
    app.add_middleware(RequestIDMiddleware)
    # Backup/restore maintenance gate: inert unless a restore holds it.
    app.add_middleware(MaintenanceMiddleware)

    # Exception handlers
    register_exception_handlers(app)

    # Routes
    app.include_router(api_router, prefix="/api/v1")

    return app


app = create_app()
