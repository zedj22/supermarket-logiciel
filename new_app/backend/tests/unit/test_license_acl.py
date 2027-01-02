"""Licence/trial state directory ACL contract (regression tests).

Finding this file pins: ``<DATA_DIR>\\license`` was configurable only by
``winsw\\grant_data_dir_acl.ps1``, which granted SYSTEM / Administrators /
service rights but **kept inheritance** and re-ran
``icacls <dir> /T /inheritance:e`` as an upgrade repair.  The
``C:\\ProgramData`` DACL that ordinary users inherit was therefore re-attached
to ``trial.state`` and ``license.state``: a non-admin session could replace or
delete the files that decide whether the installation is licensed.

Contract now implemented in ``app.core.acl.license_dir_spec``:

* protected DACL (``/inheritance:r``) — the inherited ordinary-user ACEs go;
* SYSTEM Full, Administrators Full, the service identity Modify — nothing else;
* applied to the directory (inheritable) and to the files already in it, so an
  upgraded installation is covered too;
* ``icacls`` only ever changes ACEs: the state envelopes, the sealed
  ``hmac.key`` and therefore the physical licence, its device binding and its
  expiry stay byte-identical.

Nothing here generates, signs, activates, binds or expires a licence, and
nothing touches ``APP_SECRET_KEY``.
"""

from __future__ import annotations

from pathlib import Path

from app.core import acl, acl_state

SID_USERS = "S-1-5-32-545"
BACKEND_ROOT = Path(__file__).resolve().parents[2]
PROJECT_ROOT = Path(__file__).resolve().parents[4]
GRANT_SCRIPT = BACKEND_ROOT / "winsw" / "grant_data_dir_acl.ps1"
SELFCHECK = PROJECT_ROOT / "installer" / "installer_selfcheck.py"
SETUP_ISS = PROJECT_ROOT / "installer" / "setup.iss"


def _ok_runner(calls: list[str] | None = None):
    def runner(argv):
        if calls is not None:
            calls.append(" ".join(str(a) for a in argv))
        return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()

    return runner


# ─────────────────────────────────────────────────────────────────────────
# The spec itself
# ─────────────────────────────────────────────────────────────────────────


def test_license_spec_is_protected_and_excludes_ordinary_users():
    spec = acl.license_dir_spec(Path("C:/x/license"))
    sids = [sid for sid, _rights in spec.aces]

    assert spec.protected is True, "/inheritance:r is what drops the Users ACE"
    assert acl.SID_SYSTEM in sids
    assert acl.SID_ADMINISTRATORS in sids
    assert acl.SID_NETWORK_SERVICE in sids
    assert SID_USERS not in sids
    assert len(sids) == 3, "no other principal may hold an ACE on license\\"


def test_license_spec_grants_the_service_modify_and_admins_full():
    spec = acl.license_dir_spec(Path("C:/x/license"))
    rights = dict(spec.aces)

    assert rights[acl.SID_NETWORK_SERVICE] == "M"  # trial.state must be writable
    assert rights[acl.SID_ADMINISTRATORS] == "F"
    assert rights[acl.SID_SYSTEM] == "F"


def test_license_spec_covers_files_that_already_exist():
    """An upgrade must protect the state files that are already on disk."""
    spec = acl.license_dir_spec(Path("C:/x/license"))

    assert spec.inherit_flags == "(OI)(CI)"   # new files inherit the grant
    assert spec.include_children is True      # existing files are re-ACLed


def test_license_icacls_line_is_explicit_and_not_recursive():
    spec = acl.license_dir_spec(Path("C:/data/license"))
    argv = acl.icacls_argv("C:/data/license", spec)

    assert "/inheritance:r" in argv
    assert "/T" not in argv, "a recursive grant is never issued over DATA_DIR"
    assert "*S-1-5-20:(OI)(CI)M" in argv
    assert "*S-1-5-32-544:(OI)(CI)F" in argv
    assert "*S-1-5-18:(OI)(CI)F" in argv
    assert not any(SID_USERS in arg for arg in argv)


def test_protected_sddl_without_a_users_ace_passes_verification():
    spec = acl.license_dir_spec(Path("C:/x/license"))
    sddl = "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;NS)"

    assert acl.check_sddl(sddl, spec) == []


def test_an_inherited_dacl_fails_the_license_contract():
    """The measured pre-fix state: ProgramData's inherited ACEs were kept."""
    spec = acl.license_dir_spec(Path("C:/x/license"))
    inherited = (
        "D:AI(A;OICIID;FA;;;SY)(A;OICIID;FA;;;BA)"
        "(A;OICIID;0x1301bf;;;NS)(A;OICIID;0x1200a9;;;BU)"
    )

    problems = acl.check_sddl(inherited, spec)

    assert any("not protected" in p for p in problems)


def test_license_spec_has_no_ace_for_ordinary_users_at_all():
    spec = acl.license_dir_spec(Path("C:/x/license"))

    assert "*S-1-5-32-545" not in str(spec.aces)
    assert "*S-1-1-0" not in str(spec.aces)  # Everyone


# ─────────────────────────────────────────────────────────────────────────
# harden / verify / launcher wiring
# ─────────────────────────────────────────────────────────────────────────


def _data_dir_with_license(tmp_path: Path) -> Path:
    data = tmp_path / "data"
    for name in ("config", "logs", "backups", "license"):
        (data / name).mkdir(parents=True)
    (data / "license" / "trial.state").write_text("envelope-trial", encoding="utf-8")
    (data / "license" / "license.state").write_text("envelope-lic", encoding="utf-8")
    return data


def test_harden_data_dir_applies_the_license_contract(tmp_path):
    data = _data_dir_with_license(tmp_path)
    calls: list[str] = []

    report = acl.harden_data_dir(data, runner=_ok_runner(calls))

    assert report.ok, report.problems
    joined = "\n".join(calls)
    assert "license" in joined
    assert "trial.state" in joined
    assert "license.state" in joined
    # the directory itself, never a recursive walk
    assert "/T" not in joined


def test_harden_never_touches_the_postgres_tree(tmp_path):
    data = _data_dir_with_license(tmp_path)
    (data / "postgres" / "data").mkdir(parents=True)
    calls: list[str] = []

    acl.harden_data_dir(data, runner=_ok_runner(calls))

    assert not any("postgres" in call for call in calls)


def test_hardening_the_license_directory_keeps_the_state_bytes(tmp_path):
    """Only ACEs change: the licence, its binding and ``hmac.key`` stay as-is."""
    data = _data_dir_with_license(tmp_path)
    license_dir = data / "license"
    (license_dir / "hmac.key").write_bytes(b"\x00sealed-key\xff")
    before = {
        name: (license_dir / name).read_bytes()
        for name in ("trial.state", "license.state", "hmac.key")
    }

    acl.harden_data_dir(data, runner=_ok_runner())

    after = {
        name: (license_dir / name).read_bytes()
        for name in ("trial.state", "license.state", "hmac.key")
    }
    assert after == before


def test_verify_data_dir_reports_a_missing_license_directory(tmp_path):
    data = tmp_path / "data"
    for name in ("config", "logs", "backups"):
        (data / name).mkdir(parents=True)
    for name in acl.CREDENTIAL_FILES:
        (data / "config" / name).write_text("X=1\n", encoding="utf-8")

    problems = acl.verify_data_dir(data, runner=_ok_runner()).problems

    assert any("license directory" in item for item in problems)


def test_verify_data_dir_checks_the_license_directory_when_it_exists(tmp_path):
    data = _data_dir_with_license(tmp_path)
    for name in acl.CREDENTIAL_FILES:
        (data / "config" / name).write_text("X=1\n", encoding="utf-8")
    checked: list[str] = []

    def runner(argv):
        checked.append(argv[1])
        target = Path(argv[3])
        target.write_text("license\nD:PAI(A;;FA;;;SY)(A;;FA;;;BA)(A;;M;;;NS)\n",
                          encoding="utf-16")
        return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()

    acl.verify_data_dir(data, runner=runner)

    assert str(data / "license") in checked


def test_launcher_in_process_check_covers_the_license_directory(tmp_path):
    """The skip-check and the icacls pass must cover the same set."""
    data = _data_dir_with_license(tmp_path)

    targets = {path.name: spec for path, spec in acl_state.contract_targets(data)}

    assert "license" in targets
    assert targets["license"].protected is True
    assert targets["license"].include_children is True


# ─────────────────────────────────────────────────────────────────────────
# Installer wiring
# ─────────────────────────────────────────────────────────────────────────


def test_acl_pass_never_reenables_inheritance_on_the_license_directory():
    source = GRANT_SCRIPT.read_text(encoding="utf-8-sig")
    repair_line = next(
        line for line in source.splitlines() if line.startswith("$InheritanceRepairDirs")
    )

    assert "'license'" not in repair_line, (
        "/inheritance:e on license\\ re-attaches the ProgramData ACEs that "
        "ordinary users inherit"
    )
    # the service keeps a Modify right on the directory itself
    assert "'license'" in source
    assert "license_dir_spec" in source


def test_selfcheck_logs_the_license_acl_command():
    source = SELFCHECK.read_text(encoding="utf-8")

    assert "license_dir_spec" in source
    assert "backups_dir_spec" in source


def test_rehearsal_branch_resets_the_licence_acl_before_any_backend_starts():
    """The REHEARSAL branch owns its isolated ACLs.

    Measured 2026-12-12, non-elevated rehearsal: the health-gate backend used
    to start BEFORE ``CommitIdentity``, so ``_install_mode`` could not prove
    REHEARSAL from ``install.txt`` and applied the Production contract to
    ``license\\``; the rehearsal user then could not write ``trial.state``.
    Audit correction 2026-12-29 fixed the cause instead of the symptom: the
    REHEARSAL identity marker (``install_mode.txt`` + ``install.txt``) is now
    persisted BEFORE the first backend process starts, and the ACL reset runs
    at the same point (before ``run_production.py --check``, the service and
    the health gate).  ``HardenConfigAcls`` is compiled out of REHEARSAL, and
    the backend startup path never hardens ACLs, so no ACL change can happen
    after this reset.  A post-gate reset is therefore not required.
    """
    source = SETUP_ISS.read_text(encoding="utf-8")

    assert "rehearsal-license-acl-reset" in source
    assert "rehearsal-backups-acl-reset" in source

    reset_call = source.index("  RehearsalResetConfigAcls;")
    service_register = source.index("  RehearsalServiceRegister;")
    health_gate = source.index("  RehearsalHealthGate(VenvPy, BackendDir);")
    assert reset_call < service_register < health_gate, (
        "the REHEARSAL ACL reset and identity marker must run before any "
        "backend process (check, service, health gate) starts"
    )
    # The marker written by the reset is what proves REHEARSAL to the backend.
    reset_body = source[source.index("procedure RehearsalResetConfigAcls;"):]
    reset_body = reset_body[: reset_body.index("procedure RehearsalServiceRegister;")]
    assert "install_mode.txt" in reset_body
    assert "rehearsal-license-acl-reset" in reset_body
    assert "DataRoot + '\\license\"" in reset_body
    # Production keeps its own, separate hardening of the same paths.
    assert source.index("  HardenConfigAcls(VenvPy, BackendDir);") < health_gate
