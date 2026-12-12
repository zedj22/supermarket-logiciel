"""A database outage must never surface as the generic 500 error envelope.

The desktop client classifies 503 / SERVICE_UNAVAILABLE as a temporary
outage (localized recovery strip + bounded retry).  A 500 \"unexpected
error\" is what produced the fatal-looking screen, so these tests pin the
status code and the leak-free body.
"""

from __future__ import annotations

from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy.exc import InterfaceError, OperationalError

from app.core.exceptions import ServiceUnavailableError, register_exception_handlers, translate_db_error


def _operational() -> OperationalError:
    return OperationalError(
        "SELECT 1", {}, Exception("connection refused (localhost:5432)")
    )


def _client_raising(exc: Exception) -> TestClient:
    app = FastAPI()
    register_exception_handlers(app)

    @app.get("/api/v1/boom")
    def _boom():
        raise exc

    return TestClient(app, raise_server_exceptions=False)


def test_operational_error_is_503_not_500():
    response = _client_raising(_operational()).get("/api/v1/boom")
    assert response.status_code == 503
    assert response.headers.get("Retry-After") == "2"
    body = response.json()["error"]
    assert body["code"] == "SERVICE_UNAVAILABLE"
    assert body["message"] == "The database is temporarily unavailable"
    # No driver text, no DSN, no traceback in the operator-facing body.
    assert "localhost" not in response.text
    assert "connection refused" not in response.text


def test_interface_error_is_503():
    response = _client_raising(
        InterfaceError("SELECT 1", {}, Exception("connection is closed"))
    ).get("/api/v1/boom")
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "SERVICE_UNAVAILABLE"


def test_translation_inside_a_service_is_503():
    """Services that call translate_db_error get the same classification."""
    translated = translate_db_error(_operational())
    assert isinstance(translated, ServiceUnavailableError)
    assert translated.status_code == 503
    assert translated.code == "SERVICE_UNAVAILABLE"


def test_integrity_errors_keep_their_own_mapping():
    """A unique violation is a business conflict, never an outage."""
    from sqlalchemy.exc import IntegrityError

    translated = translate_db_error(
        IntegrityError("INSERT", {}, Exception("duplicate key value violates unique"))
    )
    assert translated.code == "CONFLICT"


def test_health_reports_the_recovery_indicator(client):
    body = client.get("/api/v1/health").json()
    assert "recovery" in body
    assert set(body["recovery"]) == {
        "state",
        "attempts",
        "last_error",
        "last_outage",
    }
