"""Isolated KlickPOS test instance — independent licensing state.

Proves what the launcher's second backend relies on: with ``LICENSE_STATE_DIR``
pointed at its own directory, the test instance is a genuinely independent
licensing install.

* the installed (activated) instance keeps its ``license.state``/``trial.state``
  byte-for-byte while the test instance runs;
* the test instance starts unactivated (no ``license.state``), even though it
  shares the machine, the ``.env`` and the PostgreSQL database;
* it produces a valid unsigned ``SMPr1.`` activation request;
* activating it changes only its own directory, and a brand-new reader on
  each directory still reports the matching license;
* the HTTP licensing API of the isolated install reports it unactivated.

No production material is involved: the tests mint a throwaway TEST key in
``tmp_path`` exactly like the R4 end-to-end suite, and never touch
``<backend>/data/license``.
"""

from __future__ import annotations

import base64
import json
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.api.v1 import license as license_api
from app.core.config import settings
from app.core.rate_limit import reset_rate_limiters
from app.licensing.fingerprint import (
    HardwareFingerprintService,
    StaticHardwareInfoProvider,
)
from app.licensing.license_manager import LicenseManager
from app.licensing.state_store import StateStore
from app.licensing.trial import TrialManager
from app.main import app
from tools.license_generator import cli, generator, keystore

KEY_ID = "isolatedtest"

HARDWARE = StaticHardwareInfoProvider(
    machine_guid="guid-isolated-test",
    system_volume_serial="SERIAL-ISOLATED-TEST",
    hostname="isolated-test-pc",
)


def _store(state_dir: Path) -> StateStore:
    """The platform-default store, exactly what `app.main` builds.

    Protection must NOT be forced here: a plain `hmac.key` written by a
    test store cannot be unsealed by the DPAPI store the application
    lifespan creates for the same directory on Windows.
    """
    return StateStore(state_dir)


def _trial(state_dir: Path) -> TrialManager:
    """Start (or re-read) the trial of one state directory."""
    trial = TrialManager(state_dir=state_dir, store=_store(state_dir))
    trial.ensure_started()
    return trial


def _manager(
    state_dir: Path, keys_path: Path, trial: TrialManager
) -> LicenseManager:
    return LicenseManager(
        state_dir=state_dir,
        store=_store(state_dir),
        keys_path=keys_path,
        fingerprint=HardwareFingerprintService(HARDWARE),
        trial=trial,
    )


def _files(directory: Path) -> dict[str, bytes]:
    """Every file in `directory`, byte-for-byte (envelopes included)."""
    return {
        path.name: path.read_bytes()
        for path in sorted(directory.iterdir())
        if path.is_file()
    }


def _activate(state_dir: Path, keys_path: Path, key_dir: Path):
    """Request → issue with the TEST key → activate, in `state_dir`."""
    trial = _trial(state_dir)
    manager = _manager(state_dir, keys_path, trial)
    issued = generator.issue_license(
        manager.build_activation_request().request_code,
        key_id=KEY_ID,
        key_dir=key_dir,
    )
    status = manager.activate(issued.code)
    assert status.mode == "lifetime"
    return manager, trial, issued, status


@pytest.fixture()
def keypair(tmp_path: Path) -> tuple[Path, Path]:
    """A throwaway TEST key, published as the only verification key."""
    key_dir = tmp_path / "keystore"
    assert cli.main(["keygen", "--key-dir", str(key_dir), "--key-id", KEY_ID]) == 0

    keys_path = tmp_path / "verification_keys.json"
    public = keystore.load_keystore(key_dir)[KEY_ID].public
    keys_path.write_text(
        json.dumps({KEY_ID: base64.b64encode(public).decode("ascii")}),
        encoding="utf-8",
    )
    return key_dir, keys_path


@pytest.fixture()
def instance_dirs(tmp_path: Path) -> tuple[Path, Path]:
    """The installed install's state dir and the test instance's own one."""
    installed = tmp_path / "installed-instance"
    isolated = tmp_path / "test-instance"
    installed.mkdir(parents=True)
    isolated.mkdir(parents=True)
    return installed, isolated


def test_the_test_instance_starts_unactivated_while_the_installed_one_keeps_its_license(
    instance_dirs: tuple[Path, Path], keypair: tuple[Path, Path]
) -> None:
    installed, isolated = instance_dirs
    key_dir, keys_path = keypair

    _activate(installed, keys_path, key_dir)
    installed_files = _files(installed)

    isolated_trial = _trial(isolated)
    isolated_manager = _manager(isolated, keys_path, isolated_trial)

    # Same machine, same .env, same database — but a fresh, empty state dir.
    assert isolated_manager.status() is None
    assert not (isolated / "license.state").exists()

    request = isolated_manager.build_activation_request()
    assert request.request_code.startswith("SMPr1.")
    assert request.fingerprint_display_code

    # Asking for a request code never wrote into the installed instance.
    assert _files(installed) == installed_files


def test_activating_the_test_instance_leaves_the_installed_license_untouched(
    instance_dirs: tuple[Path, Path], keypair: tuple[Path, Path]
) -> None:
    installed, isolated = instance_dirs
    key_dir, keys_path = keypair

    _, _, installed_license, installed_status = _activate(
        installed, keys_path, key_dir
    )
    installed_files = _files(installed)

    _, _, isolated_license, isolated_status = _activate(
        isolated, keys_path, key_dir
    )

    assert installed_status.license_id == installed_license.license_id
    assert isolated_status.license_id == isolated_license.license_id
    assert isolated_status.license_id != installed_status.license_id

    # Separate files, and the installed directory is byte-for-byte unchanged.
    assert (isolated / "license.state").is_file()
    assert (isolated / "trial.state").is_file()
    assert _files(installed) == installed_files
    assert (installed / "license.state").read_bytes() != (
        isolated / "license.state"
    ).read_bytes()

    # A brand-new reader on each directory — what a restart finds — reports
    # its own license, so neither instance can inherit the other's.
    assert _manager(installed, keys_path, _trial(installed)).status().license_id == (
        installed_status.license_id
    )
    assert _manager(isolated, keys_path, _trial(isolated)).status().license_id == (
        isolated_status.license_id
    )


def test_the_isolated_http_api_reports_the_test_instance_as_unactivated(
    instance_dirs: tuple[Path, Path],
    keypair: tuple[Path, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    installed, isolated = instance_dirs
    key_dir, keys_path = keypair

    _activate(installed, keys_path, key_dir)
    installed_files = _files(installed)

    # Exactly what the launcher does with the process environment before
    # `app.main` is imported; the installed directory is never selected.
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(isolated))
    monkeypatch.setattr(
        settings, "LICENSE_VERIFICATION_KEYS_FILE", str(keys_path)
    )

    manager = _manager(isolated, keys_path, _trial(isolated))
    app.dependency_overrides[license_api.get_license_manager] = lambda: manager
    reset_rate_limiters()
    try:
        with TestClient(app) as client:
            status = client.get("/api/v1/license/status")
            assert status.status_code == 200, status.text
            body = status.json()
            assert body["license_id"] is None
            assert body["mode"] in {"trial", "trial_expired"}

            request = client.post("/api/v1/license/activation-request")
            assert request.status_code == 200, request.text
            assert set(request.json()) == {
                "request_code",
                "fingerprint_display_code",
            }
            assert request.json()["request_code"].startswith("SMPr1.")
    finally:
        app.dependency_overrides.clear()
        reset_rate_limiters()

    assert _files(installed) == installed_files
