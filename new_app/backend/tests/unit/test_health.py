"""Tests for application startup and health endpoints."""


def test_app_starts(client):
    """Verify the FastAPI application starts and responds."""
    response = client.get("/api/v1/health/live")
    assert response.status_code == 200
    data = response.json()
    assert data["status"] == "alive"


def test_liveness(client):
    """Test the liveness probe."""
    response = client.get("/api/v1/health/live")
    assert response.status_code == 200
    data = response.json()
    assert "status" in data
    assert data["status"] == "alive"


def test_readiness(client):
    """Test the readiness probe with database connectivity."""
    response = client.get("/api/v1/health/ready")
    assert response.status_code == 200
    data = response.json()
    assert "status" in data
    assert "database" in data
    assert data["database"] == "connected"


def test_health_check(client):
    """Test the full health endpoint returns version and environment info."""
    response = client.get("/api/v1/health")
    assert response.status_code == 200
    data = response.json()
    assert data["status"] == "healthy"
    assert "version" in data
    assert "environment" in data
    assert "database" in data
    assert "timestamp" in data


def test_readiness_is_503_when_the_database_is_unreachable(client, monkeypatch):
    """F-07: "ready" means "can serve", and every endpoint needs PostgreSQL.

    A process that is up but cannot reach the database must say so with 503 so
    an installer self-check, a monitor or the diagnostics script can decide from
    the status code alone; /health/live stays the 200-only process probe.
    """
    from sqlalchemy.orm import Session

    def _boom(self, *args, **kwargs):
        raise RuntimeError("connection refused")

    monkeypatch.setattr(Session, "execute", _boom)

    response = client.get("/api/v1/health/ready")
    assert response.status_code == 503
    data = response.json()
    assert data["status"] == "not_ready"
    assert data["database"] == "disconnected"

    # Liveness is unaffected: the process itself is fine.
    live = client.get("/api/v1/health/live")
    assert live.status_code == 200
    assert live.json()["status"] == "alive"


def test_health_does_not_expose_secrets(client):
    """Verify health endpoint does not expose sensitive information."""
    response = client.get("/api/v1/health")
    data = response.json()
    response_text = str(data)
    # Should not contain database URL, passwords, or secret keys
    assert "postgres:" not in response_text
    assert "change-me" not in response_text
    assert "secret" not in response_text.lower() or "jwt_secret" not in response_text.lower()
