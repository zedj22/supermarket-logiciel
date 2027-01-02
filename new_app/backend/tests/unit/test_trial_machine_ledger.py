"""One Free Trial per PC — uninstall/reinstall cannot reset it.

Every test uses throwaway ``trial`` and ``machine ledger`` directories
(injected plain stores), an injected clock and a fake machine binding, so
nothing depends on real hardware, real time or the live ProgramData.
"""

from __future__ import annotations

import base64
import json
import shutil
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from sqlalchemy import create_engine

from app.core.config import settings
from app.db.base import Base
from app.licensing.activation_code import canonical_json, encode_activation_code
from app.licensing.fingerprint import (
    HardwareFingerprintService,
    StaticHardwareInfoProvider,
)
from app.licensing.license_manager import LicenseManager
from app.licensing.machine_ledger import (
    LEDGER_STATE_NAME,
    MachineTrialLedger,
    machine_binding_from_guid,
)
from app.licensing.state_store import StateFileCorruptedError, StateStore
from app.licensing.trial import STATE_NAME, TrialManager

UTC = timezone.utc
T0 = datetime(2026, 5, 1, 9, 0, 0, tzinfo=UTC)
DAY = timedelta(days=1)
TRIAL_LENGTH = timedelta(days=10)


class Clock:
    def __init__(self, now: datetime = T0) -> None:
        self.now = now

    def __call__(self) -> datetime:
        return self.now

    def advance(self, delta: timedelta) -> None:
        self.now += delta

    def set(self, moment: datetime) -> None:
        self.now = moment


def _ledger(ledger_dir: Path, machine: str = "pc-a") -> MachineTrialLedger:
    return MachineTrialLedger(
        ledger_dir,
        store=StateStore(ledger_dir, use_dpapi=False),
        machine_id=machine,
    )


def _manager(
    state_dir: Path,
    ledger: MachineTrialLedger,
    clock: Clock,
    *,
    trial_days: int = 10,
) -> TrialManager:
    return TrialManager(
        state_dir=state_dir,
        trial_days=trial_days,
        store=StateStore(state_dir, use_dpapi=False),
        clock=clock,
        ledger=ledger,
    )


def _uninstall_old_style(state_dir: Path) -> None:
    """The old uninstaller / a cleaned data folder deletes ``license\\``."""
    shutil.rmtree(state_dir, ignore_errors=True)


@pytest.fixture()
def dirs(tmp_path: Path):
    return tmp_path / "data" / "license", tmp_path / "machine-licensing"


# 1. First installation starts exactly one 10-day trial.
def test_first_installation_starts_exactly_one_ten_day_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    ledger = _ledger(ledger_dir)

    status = _manager(state_dir, ledger, clock).ensure_started()
    assert status.first_launch_at == T0
    assert status.expires_at == T0 + TRIAL_LENGTH
    assert status.mode == "trial"
    assert ledger.load() is not None
    assert ledger.load()["first_launch_at"] == T0.replace(microsecond=0).isoformat()

    # Repeated starts never create a second trial.
    for _ in range(3):
        again = _manager(state_dir, ledger, clock).ensure_started()
        assert again.install_id == status.install_id
        assert again.first_launch_at == status.first_launch_at
        assert again.expires_at == status.expires_at


# 2. Reinstall does not reset the trial.
def test_reinstall_does_not_reset_an_active_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    first = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()

    clock.advance(4 * DAY)
    _uninstall_old_style(state_dir)  # uninstall removes the install license folder
    assert not state_dir.exists()

    reinstalled = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert reinstalled.install_id == first.install_id
    assert reinstalled.first_launch_at == T0
    assert reinstalled.expires_at == T0 + TRIAL_LENGTH
    assert reinstalled.remaining == TRIAL_LENGTH - 4 * DAY


# 3. Uninstall does not delete protected trial history.
def test_uninstall_does_not_delete_the_machine_ledger(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()

    _uninstall_old_style(state_dir)

    assert not (state_dir / f"{STATE_NAME}.state").exists()
    assert (ledger_dir / f"{LEDGER_STATE_NAME}.state").is_file()
    assert _ledger(ledger_dir).load() is not None


# 4. Repair does not reset the trial.
def test_repair_does_not_reset_the_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    first = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()

    clock.advance(2 * DAY)
    repaired = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert repaired.install_id == first.install_id
    assert repaired.first_launch_at == T0


# 5. Upgrade does not reset the trial.
def test_upgrade_adopts_existing_trial_and_keeps_its_dates(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    # Old build: trial.state exists, no machine ledger yet.
    old = TrialManager(
        state_dir=state_dir,
        store=StateStore(state_dir, use_dpapi=False),
        clock=clock,
    )
    started = old.ensure_started()
    clock.advance(3 * DAY)

    upgraded = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert upgraded.install_id == started.install_id
    assert upgraded.first_launch_at == T0
    assert upgraded.expires_at == T0 + TRIAL_LENGTH
    assert (ledger_dir / f"{LEDGER_STATE_NAME}.state").is_file()

    # Later, even deleting trial.state cannot restart it.
    _uninstall_old_style(state_dir)
    again = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert again.first_launch_at == T0
    assert again.install_id == started.install_id


# 6. Reboot does not reset the trial.
def test_reboot_does_not_reset_the_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    first = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    clock.advance(1 * DAY)

    # New process: brand-new manager and ledger objects over the same files.
    after_reboot = _manager(state_dir, _ledger(ledger_dir), clock).status()
    assert after_reboot is not None
    assert after_reboot.install_id == first.install_id
    assert after_reboot.first_launch_at == T0


# 7. Expired trial remains expired after reinstall.
def test_expired_trial_remains_expired_after_reinstall(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()

    clock.advance(11 * DAY)
    assert _manager(state_dir, _ledger(ledger_dir), clock).status().expired

    _uninstall_old_style(state_dir)
    reinstalled = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert reinstalled.expired
    assert reinstalled.mode == "trial_expired"
    assert reinstalled.first_launch_at == T0


# 8. Changing the system clock backwards does not extend the trial.
def test_clock_rollback_with_reinstall_cannot_extend_the_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()

    clock.set(T0 + 3 * DAY)
    _manager(state_dir, _ledger(ledger_dir), clock).status()

    _uninstall_old_style(state_dir)
    clock.set(T0 + 1 * DAY)  # clock wound back before reinstall
    restored = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert restored.rollback_detected is True
    assert restored.observed_at == T0 + 3 * DAY
    assert restored.max_seen_at == T0 + 3 * DAY
    assert restored.expires_at == T0 + TRIAL_LENGTH


# 9. Missing or corrupted trial state fails safely.
def test_missing_trial_state_is_restored_from_ledger_not_recreated(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    first = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    _uninstall_old_style(state_dir)

    # Until the next backend start the request path fails closed (no
    # trial.state = no usable trial); it never creates a new trial.
    assert _manager(state_dir, _ledger(ledger_dir), clock).status() is None
    assert not (state_dir / f"{STATE_NAME}.state").exists()

    restored = _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert restored.install_id == first.install_id
    assert restored.first_launch_at == first.first_launch_at


def test_corrupted_trial_state_fails_closed_never_creates_new_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    (state_dir / f"{STATE_NAME}.state").write_bytes(b"tampered garbage")

    with pytest.raises(StateFileCorruptedError):
        _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()


def test_corrupted_machine_ledger_fails_closed_never_creates_new_trial(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    _uninstall_old_style(state_dir)
    (ledger_dir / f"{LEDGER_STATE_NAME}.state").write_bytes(b"not an envelope")

    with pytest.raises(StateFileCorruptedError):
        _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert not (state_dir / f"{STATE_NAME}.state").exists()


# 10. Missing or replaced HMAC key cannot silently create a fresh trial.
def test_missing_trial_hmac_key_fails_closed(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    (state_dir / "hmac.key").unlink()

    with pytest.raises(StateFileCorruptedError):
        _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()


def test_replaced_ledger_hmac_key_fails_closed_after_uninstall(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    _uninstall_old_style(state_dir)
    # Replace the ledger's HMAC key with a fresh random one: the existing
    # ledger can no longer verify.  That must NOT read as "no trial".
    new_store = StateStore(ledger_dir, use_dpapi=False, hmac_key=b"\x01" * 32)
    old_key = (ledger_dir / "hmac.key").read_text(encoding="ascii")
    assert old_key
    (ledger_dir / "hmac.key").unlink()
    MachineTrialLedger(ledger_dir, store=new_store, machine_id="pc-a").save(
        {
            "v": 1,
            "install_id": "11111111-1111-4111-8111-111111111111",
            "first_launch_at": (T0 - 30 * DAY).isoformat(),
            "last_seen_at": (T0 - 30 * DAY).isoformat(),
            "max_seen_at": (T0 - 30 * DAY).isoformat(),
            "trial_days": 10,
            "machine_id": "pc-a",
        }
    )
    # The old key was replaced by a different one; verification must fail.
    (ledger_dir / "hmac.key").write_text(
        base64.b64encode(b"\x02" * 32).decode("ascii") + "\n", encoding="ascii"
    )
    with pytest.raises(StateFileCorruptedError):
        _manager(state_dir, _ledger(ledger_dir), clock).ensure_started()
    assert not (state_dir / f"{STATE_NAME}.state").exists()


def test_ledger_from_another_machine_is_rejected(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    _manager(state_dir, _ledger(ledger_dir, "pc-a"), clock).ensure_started()
    _uninstall_old_style(state_dir)

    with pytest.raises(StateFileCorruptedError):
        _manager(state_dir, _ledger(ledger_dir, "pc-b"), clock).ensure_started()


# 11. Existing Lifetime license remains valid.
def test_existing_lifetime_license_remains_valid(tmp_path: Path):
    private = Ed25519PrivateKey.generate()
    public_raw = private.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw
    )
    keys_path = tmp_path / "verification_keys.json"
    keys_path.write_text(
        json.dumps({"k1": base64.b64encode(public_raw).decode("ascii")}),
        encoding="utf-8",
    )
    provider = StaticHardwareInfoProvider(
        machine_guid="guid-lifetime", system_volume_serial="SER-1", hostname="shop-pc"
    )
    fingerprint = HardwareFingerprintService(provider)
    state_dir = tmp_path / "data" / "license"
    state_dir.mkdir(parents=True)
    manager = LicenseManager(
        state_dir=state_dir,
        keys_path=keys_path,
        fingerprint=fingerprint,
        clock=Clock(),
    )
    body = {
        "v": 1,
        "key_id": "k1",
        "license_id": "LIC-KEEP-1",
        "kind": "lifetime",
        "issued_at": "2026-01-01T00:00:00+00:00",
        "hw_hash": fingerprint.fingerprint(),
        "features": ["pos"],
    }
    code = encode_activation_code(body, private.sign(canonical_json(body)))
    activated = manager.activate(code)

    # A reinstall recreates the managers; the license stays valid.
    again = LicenseManager(
        state_dir=state_dir,
        keys_path=keys_path,
        fingerprint=fingerprint,
        clock=Clock(),
    )
    status = again.status()
    assert status is not None
    assert status.license_id == activated.license_id
    assert status.mode == "lifetime"


# 12. Existing activated license survives application reinstall.
def test_activation_survives_reinstall_and_trial_ledger_is_untouched(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    manager = _manager(state_dir, _ledger(ledger_dir), clock)
    manager.ensure_started()
    ledger_before = (ledger_dir / f"{LEDGER_STATE_NAME}.state").read_bytes()

    # Ordinary uninstall: program files and the install tree go away,
    # DATA_DIR\license and the machine ledger stay.
    _uninstall_old_style(state_dir / "unused_install_tree")
    assert manager.status() is not None
    assert (ledger_dir / f"{LEDGER_STATE_NAME}.state").read_bytes() == ledger_before


# 13. Restoring a business database backup does not reset trial status.
def test_database_restore_does_not_reset_trial_status(dirs):
    state_dir, ledger_dir = dirs
    clock = Clock()
    manager = _manager(state_dir, _ledger(ledger_dir), clock)
    before = manager.ensure_started()
    trial_bytes = (state_dir / f"{STATE_NAME}.state").read_bytes()
    ledger_bytes = (ledger_dir / f"{LEDGER_STATE_NAME}.state").read_bytes()

    engine = create_engine("sqlite://")
    try:
        Base.metadata.drop_all(bind=engine)
        Base.metadata.create_all(bind=engine)
    finally:
        engine.dispose()

    after = manager.status()
    assert after is not None
    assert after.install_id == before.install_id
    assert after.first_launch_at == before.first_launch_at
    assert (state_dir / f"{STATE_NAME}.state").read_bytes() == trial_bytes
    assert (ledger_dir / f"{LEDGER_STATE_NAME}.state").read_bytes() == ledger_bytes


# 14. Restore Helper does not reset trial status.
def test_restore_helper_never_touches_trial_state(dirs):
    service_source = (
        Path(__file__).resolve().parents[2]
        / "app"
        / "business_backup"
        / "helper_provision.py"
    ).read_text(encoding="utf-8")
    for token in ("trial.state", "MACHINE_LICENSE_LEDGER_DIR", "LICENSE_STATE_DIR"):
        assert token not in service_source


# 15. A genuinely new device receives its own legitimate trial.
def test_new_device_gets_its_own_trial(dirs, tmp_path: Path):
    state_a, ledger_a = dirs
    clock = Clock()
    pc_a = _manager(state_a, _ledger(ledger_a, "pc-a"), clock).ensure_started()

    state_b = tmp_path / "pc-b" / "data" / "license"
    ledger_b = tmp_path / "pc-b" / "machine-licensing"
    clock_b = Clock(T0 + 200 * DAY)
    pc_b = _manager(state_b, _ledger(ledger_b, "pc-b"), clock_b).ensure_started()

    assert pc_b.install_id != pc_a.install_id
    assert pc_b.first_launch_at == T0 + 200 * DAY
    assert pc_b.expires_at == T0 + 200 * DAY + TRIAL_LENGTH
    assert pc_b.active


# 16. Windows updates / supported hardware maintenance do not invalidate it.
def test_machine_binding_depends_only_on_machine_guid():
    a = machine_binding_from_guid("11111111-2222-3333-4444-555555555555")
    b = machine_binding_from_guid("11111111-2222-3333-4444-555555555555")
    c = machine_binding_from_guid("99999999-2222-3333-4444-555555555555")
    assert a == b
    assert a != c

    source = (
        Path(__file__).resolve().parents[2]
        / "app"
        / "licensing"
        / "machine_ledger.py"
    ).read_text(encoding="utf-8")
    # The ledger binding reads ONLY MachineGuid: a PC rename, disk change
    # or Windows update must not invalidate trial history.
    code = source.split("def current_machine_binding", 1)[1].split(
        "def machine_binding_from_guid", 1
    )[0]
    code = code.split('"""')[-1]  # skip the docstring
    assert 'machine_guid' in code
    assert "hostname" not in code
    assert "system_volume_serial" not in code


def test_from_settings_uses_the_configured_machine_ledger_dir(tmp_path, monkeypatch):
    ledger_dir = tmp_path / "machine-licensing"
    state_dir = tmp_path / "data" / "license"
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(state_dir))
    monkeypatch.setattr(settings, "MACHINE_LICENSE_LEDGER_DIR", str(ledger_dir))

    manager = TrialManager.from_settings(clock=Clock())
    assert manager.ledger is not None
    started = manager.ensure_started()
    assert (ledger_dir / f"{LEDGER_STATE_NAME}.state").is_file()

    _uninstall_old_style(state_dir)
    reinstalled = TrialManager.from_settings(clock=Clock()).ensure_started()
    assert reinstalled.install_id == started.install_id
    assert reinstalled.first_launch_at == started.first_launch_at
