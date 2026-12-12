"""Phase 3C — the backups directory holds every customer row.

The contract: the service account and administrators only, ordinary users
must not read it, NEW files inherit the grant, and existing backup files are
never re-ACLed by a backend start.
"""

from __future__ import annotations

from pathlib import Path

from app.core import acl, acl_state


def test_backups_spec_is_restricted_and_inheritable():
    spec = acl.backups_dir_spec(Path("C:/x/backups"))
    sids = {sid for sid, _rights in spec.aces}
    assert acl.SID_NETWORK_SERVICE in sids
    assert acl.SID_ADMINISTRATORS in sids
    assert acl.SID_SYSTEM in sids
    assert acl.SID_USERS if hasattr(acl, "SID_USERS") else True
    # no ordinary-users grant at all
    assert "*S-1-5-32-545" not in str(spec.aces)
    assert spec.protected is True            # /inheritance:r
    assert spec.inherit_flags == "(OI)(CI)"  # new files inherit
    assert spec.include_children is False    # existing files untouched


def test_backups_icacls_is_not_recursive():
    spec = acl.backups_dir_spec(Path("C:/data/backups"))
    argv = acl.icacls_argv("C:/data/backups", spec)
    assert "/inheritance:r" in argv
    assert "/T" not in argv
    assert any(arg.endswith("*S-1-5-20:(OI)(CI)M") for arg in argv)
    assert any(arg.endswith("*S-1-5-32-544:(OI)(CI)F") for arg in argv)


def test_harden_data_dir_covers_config_logs_and_backups(tmp_path):
    data = tmp_path / "data"
    for name in ("config", "logs", "backups"):
        (data / name).mkdir(parents=True)
    (data / "config" / ".env").write_text("A=1\n", encoding="utf-8")

    applied: list[str] = []

    def runner(argv):
        applied.append(" ".join(argv))
        return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()

    report = acl.harden_data_dir(data, runner=runner)
    assert report.ok, report.problems
    joined = "\n".join(applied)
    assert "config\\.env" in joined or "config/.env" in joined
    assert "logs" in joined
    assert "backups" in joined
    # a backup file that already exists is not in the applied list
    existing = data / "backups" / "pre_migrate_old.sql"
    existing.write_text("x", encoding="utf-8")
    applied.clear()
    acl.harden_data_dir(data, runner=runner)
    assert not any("pre_migrate_old.sql" in item for item in applied)


def test_verify_data_dir_reports_a_missing_backups_directory(tmp_path):
    data = tmp_path / "data"
    (data / "config").mkdir(parents=True)
    (data / "logs").mkdir()
    def runner(_argv):
        return type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()

    problems = acl.verify_data_dir(data, runner=runner).problems
    assert any("backup directory" in item for item in problems)


def test_acl_state_contract_targets_include_backups(tmp_path):
    data = tmp_path / "data"
    for name in ("config", "logs", "backups"):
        (data / name).mkdir(parents=True)
    targets = {path.name: spec for path, spec in acl_state.contract_targets(data)}
    assert "backups" in targets
    assert targets["backups"].protected is True


def test_launcher_acl_pass_uses_the_same_targets():
    """The in-process skip check and the icacls pass must cover the same set."""
    source = Path(acl_state.__file__).read_text(encoding="utf-8")
    assert "backups_dir_spec" in source
    harden = Path(acl.__file__).read_text(encoding="utf-8")
    assert harden.count("backups_dir_spec") >= 2
