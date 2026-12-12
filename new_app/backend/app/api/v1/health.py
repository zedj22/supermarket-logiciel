"""Health check endpoints.

Provides liveness and readiness probes. Does NOT expose
secrets, passwords, internal paths, or stack traces.
"""

from datetime import datetime, timezone

import structlog
from fastapi import APIRouter, Depends, Response, status
from pydantic import BaseModel
from sqlalchemy import text
from sqlalchemy.orm import Session

from app.core.config import settings
from app.core.constants import APP_VERSION
from app.core.db_recovery import get_recovery_snapshot
from app.db.session import get_db

logger = structlog.get_logger(__name__)

router = APIRouter()


class HealthResponse(BaseModel):
    """Response model for the health endpoint."""

    status: str
    version: str
    environment: str
    database: str
    timestamp: str
    #: Automatic-recovery indicator (additive, never required by old clients):
    #: state / attempts / last_error.  ``unmanaged`` means this install does
    #: not own a PostgreSQL service, so nothing is auto-started (D2).
    recovery: dict[str, object] | None = None


class LivenessResponse(BaseModel):
    """Simple liveness check — is the process running?"""

    status: str


class ReadinessResponse(BaseModel):
    """Readiness check — can the application serve requests?"""

    status: str
    database: str


@router.get("/health", response_model=HealthResponse)
async def health_check(db: Session = Depends(get_db)) -> HealthResponse:
    """Full health check: application + database connectivity.

    Returns:
        HealthResponse with status, version, environment, and database status.
    """
    db_status = "connected"
    try:
        db.execute(text("SELECT 1"))
    except Exception as exc:
        logger.error("health_check_db_failed", error=str(exc))
        db_status = "disconnected"

    return HealthResponse(
        status="healthy" if db_status == "connected" else "degraded",
        version=APP_VERSION,
        environment=settings.APP_ENV,
        database=db_status,
        timestamp=datetime.now(timezone.utc).isoformat(),
        recovery=get_recovery_snapshot(),
    )


@router.get("/health/live", response_model=LivenessResponse)
async def liveness() -> LivenessResponse:
    """Liveness probe — indicates the process is running.

    Returns:
        LivenessResponse with status.
    """
    return LivenessResponse(status="alive")


@router.get("/health/ready", response_model=ReadinessResponse)
async def readiness(
    response: Response, db: Session = Depends(get_db)
) -> ReadinessResponse:
    """Readiness probe — the application can serve requests only with a DB.

    F-07: readiness means "this API can answer", and every endpoint that
    matters touches PostgreSQL.  A process that is up but cannot reach the
    database is therefore **not ready**, and says so with HTTP 503 — an
    installer self-check, a monitoring probe or the diagnostics script can
    decide from the status code alone (`/health/live` remains the 200-only
    "process is alive" probe).

    Returns:
        ReadinessResponse with status and database status.
    """
    db_status = "connected"
    try:
        db.execute(text("SELECT 1"))
    except Exception as exc:
        logger.error("readiness_check_db_failed", error=str(exc))
        db_status = "disconnected"

    ready = db_status == "connected"
    if not ready:
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE

    return ReadinessResponse(
        status="ready" if ready else "not_ready",
        database=db_status,
    )
