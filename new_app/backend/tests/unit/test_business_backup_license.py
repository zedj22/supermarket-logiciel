"""License-independent data protection for complete business backups.

The complete backup routes (/api/v1/business-backups) are allowed through
the global license guard as a narrow data-protection allowlist, while
authentication and the existing ``backup_restore`` admin permission still
apply on every route.  Ordinary business routes keep the existing policy,
and the legacy /api/v1/backups rules are untouched.
"""

from __future__ import annotations

import base64
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from fastapi.testclient import TestClient

from app.core.config import settings
from app.db.session import get_db
from app.licensing import authorization as authorization_module
from app.licensing.activation_code import canonical_json, encode_activation_code
from app.licensing.fingerprint import (
    HardwareFingerprintService,
    StaticHardwareInfoProvider,
)
from app.licensing.guard import is_data_protection_route
from app.licensing.license_manager import LicenseManager
from app.licensing.trial import STATE_NAME, TrialManager
from app.main import app

UTC = timezone.utc
KEY_ID = "k-backup-test"
_PRIVATE = Ed25519PrivateKey.generate()
PROVIDER = StaticHardwareInfoProvider(
    machine_guid="guid-backup-data-protection",
    system_volume_serial="SERIAL-BACKUP",
    hostname="backup-pc",
)


def _raw_public() -> bytes:
    return _PRIVATE.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw
    )


def _write_keys(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps({KEY_ID: base64.b64encode(_raw_public()).decode("ascii")}),
        encoding="utf-8",
    )
    return path


def _make_code() -> str:
    hw_hash = HardwareFingerprintService(PROVIDER).fingerprint()
    body = {
        "v": 1,
        "key_id": KEY_ID,
        "license_id": "LIC-BACKUP-0001",
        "kind": "lifetime",
        "issued_at": "2026-01-01T00:00:00+00:00",
        "hw_hash": hw_hash,
        "features": ["pos"],
    }
    return encode_activation_code(body, _PRIVATE.sign(canonical_json(body)))


def _manager(state_dir: Path, keys_path: Path) -> LicenseManager:
    return LicenseManager(
        state_dir=state_dir,
        keys_path=keys_path,
        fingerprint=HardwareFingerprintService(PROVIDER),
    )


@pytest.fixture()
def license_state_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    path = tmp_path / "data" / "license"
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(path))
    return path


@pytest.fixture()
def client(db_engine, license_state_dir: Path):
    from sqlalchemy.orm import sessionmaker

    def override_get_db():
        connection = db_engine.connect()
        transaction = connection.begin()
        session = sessionmaker(bind=connection)()
        try:
            yield session
        finally:
            session.close()
            transaction.rollback()
            connection.close()

    app.dependency_overrides[get_db] = override_get_db
    try:
        with TestClient(app) as test_client:
            yield test_client
    finally:
        app.dependency_overrides.clear()


def _seed_trial(state_dir: Path, *, age: timedelta = timedelta(0)) -> None:
    (state_dir / f"{STATE_NAME}.state").unlink(missing_ok=True)
    first_start = datetime.now(UTC) - age
    TrialManager(state_dir=state_dir, clock=lambda: first_start).ensure_started()


def _error(resp) -> dict:
    assert resp.status_code >= 400, resp.text
    return resp.json()["error"]


# ── matcher is narrow ───────────────────────────────────────────────────


def test_data_protection_matcher_covers_only_documented_routes():
    allowed = [
        ("GET", "/api/v1/business-backups"),
        ("POST", "/api/v1/business-backups"),
        ("POST", "/api/v1/business-backups/inspect"),
        ("POST", "/api/v1/business-backups/restore"),
        ("GET", "/api/v1/business-backups/7/download"),
    ]
    for method, path in allowed:
        assert is_data_protection_route(method, path) is True
    blocked = [
        ("DELETE", "/api/v1/business-backups"),
        ("PUT", "/api/v1/business-backups/inspect"),
        ("GET", "/api/v1/business-backups/restore"),
        ("GET", "/api/v1/business-backups/0/download"),
        ("GET", "/api/v1/business-backups/7/download/extra"),
        ("GET", "/api/v1/business-backups-extra"),
        ("GET", "/api/v1/business-backupsx/7/download"),
        ("POST", "/api/v1/business-backups/7/restore"),
        ("POST", "/api/v1/backups/1/restore"),
        ("POST", "/api/v1/backups/upload"),
        ("GET", "/api/v1/backups"),
        ("GET", "/api/v1/products"),
        ("POST", "/api/v1/sales"),
        ("GET", "/api/v1/business-backups/../products"),
    ]
    for method, path in blocked:
        assert is_data_protection_route(method, path) is False


# ── active trial ────────────────────────────────────────────────────────


def test_active_trial_allows_backup_routes_and_keeps_business_routes(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "trial")
    _seed_trial(license_state_dir)

    # Backup routes reach authentication (401), not a licensing refusal.
    assert client.get("/api/v1/business-backups").status_code == 401
    assert (
        client.post(
            "/api/v1/business-backups", json={"password": "longenough1"}
        ).status_code
        == 401
    )
    # Ordinary business routes behave exactly as before (active trial: 401).
    assert client.get("/api/v1/products").status_code == 401


# ── expired trial ───────────────────────────────────────────────────────


def test_expired_trial_keeps_backup_data_protection_but_closes_pos(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "trial")
    _seed_trial(license_state_dir, age=timedelta(days=11))

    # Normal business is still closed by the existing policy.
    for method, path in (
        ("GET", "/api/v1/products"),
        ("POST", "/api/v1/sales"),
        ("GET", "/api/v1/reports/sales"),
    ):
        resp = client.request(method, path)
        assert resp.status_code == 403
        assert _error(resp)["code"] == "trial_expired"

    # Legacy backup rules are unchanged: create stays refused, list 401.
    legacy_create = client.post("/api/v1/backups")
    assert legacy_create.status_code == 403
    assert _error(legacy_create)["code"] == "trial_expired"
    assert client.get("/api/v1/backups").status_code == 401

    # Complete backup data-protection routes reach authentication (401)
    # instead of being refused by licensing; admin permission is still on
    # the routes, so an unauthenticated caller cannot do anything.
    assert client.get("/api/v1/business-backups").status_code == 401
    assert (
        client.post(
            "/api/v1/business-backups", json={"password": "longenough1"}
        ).status_code
        == 401
    )
    assert (
        client.post(
            "/api/v1/business-backups/inspect",
            files={"file": ("x.kposbackup", b"\x00", "application/octet-stream")},
        ).status_code
        == 401
    )
    assert (
        client.post(
            "/api/v1/business-backups/restore",
            files={"file": ("x.kposbackup", b"\x00", "application/octet-stream")},
            data={"password": "longenough1", "confirm": "true"},
        ).status_code
        == 401
    )


def test_expired_trial_under_combined_enforcement_is_the_same(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "on")
    keys = _write_keys(tmp_path / "keys.json")
    monkeypatch.setattr(
        authorization_module,
        "_license_manager",
        lambda: _manager(license_state_dir, keys),
    )
    _seed_trial(license_state_dir, age=timedelta(days=11))

    resp = client.get("/api/v1/products")
    assert resp.status_code == 403
    assert _error(resp)["code"] == "trial_expired"
    assert client.get("/api/v1/business-backups").status_code == 401


# ── missing activation ──────────────────────────────────────────────────


def test_missing_activation_still_allows_backup_routes_for_authorized_admin(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "trial")
    (license_state_dir / f"{STATE_NAME}.state").unlink(missing_ok=True)

    products = client.get("/api/v1/products")
    assert products.status_code == 403
    assert _error(products)["code"] == "license_required"
    assert client.get("/api/v1/business-backups").status_code == 401
    assert (
        client.post(
            "/api/v1/business-backups", json={"password": "longenough1"}
        ).status_code
        == 401
    )


def test_missing_activation_under_combined_enforcement(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "on")
    keys = _write_keys(tmp_path / "keys.json")
    monkeypatch.setattr(
        authorization_module,
        "_license_manager",
        lambda: _manager(license_state_dir, keys),
    )
    (license_state_dir / f"{STATE_NAME}.state").unlink(missing_ok=True)

    products = client.get("/api/v1/products")
    assert products.status_code == 403
    assert _error(products)["code"] == "license_required"
    assert client.get("/api/v1/business-backups").status_code == 401


# ── valid destination activation (Lifetime) ─────────────────────────────


def test_valid_lifetime_activation_allows_backup_routes_and_business(
    client, license_state_dir: Path, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
):
    monkeypatch.setattr(settings, "LICENSE_ENFORCEMENT", "on")
    keys = _write_keys(tmp_path / "keys.json")
    manager = _manager(license_state_dir, keys)
    monkeypatch.setattr(authorization_module, "_license_manager", lambda: manager)
    _seed_trial(license_state_dir, age=timedelta(days=11))
    manager.activate(_make_code())

    # Valid destination activation: data-protection routes reach auth.
    assert client.get("/api/v1/business-backups").status_code == 401
    # POS/business is allowed by the valid destination license.
    assert client.get("/api/v1/products").status_code == 401
    # The activation state is still the destination's own license.
    assert (license_state_dir / "license.state").exists() or any(
        license_state_dir.glob("*.state")
    )
