"""Startup hardening contracts (startup-delay remediation).

Covers the installer/launcher side that cannot be exercised by a unit test
alone, so every assertion is either a source contract or an actual execution of
the shipped script:

* F-01/QW-05 — the service is plain Automatic (no delayed auto-start);
* F-06/QW-06 — the rendered WinSW XML carries a real ``<depend>``;
* F-07/QW-07 — ``connect_timeout`` in the published DSN, bounded DB wait;
* F-09 — the service account block WinSW 2.12.0 actually parses, plus the
  single LocalSystem switch in ``render_service_xml.ps1`` (executed here);
* upgrade path — the ACL script re-grants every writable data sub-directory on
  every install, so files created while the service ran as LocalSystem are
  readable/writable by ``S-1-5-20`` after the account change.
"""

from __future__ import annotations

import subprocess
import sys
import types
import xml.etree.ElementTree as ET
from pathlib import Path

import pytest

import run_production
from app.core import acl, acl_state
from app.core.config import DATA_SUBDIRS

PROJECT_ROOT = Path(__file__).resolve().parents[4]
INSTALLER_DIR = PROJECT_ROOT / "installer"
SETUP_ISS = INSTALLER_DIR / "setup.iss"
RENDER_PS1 = PROJECT_ROOT / "new_app" / "backend" / "winsw" / "render_service_xml.ps1"
ACL_PS1 = PROJECT_ROOT / "new_app" / "backend" / "winsw" / "grant_data_dir_acl.ps1"


def _iss() -> str:
    return SETUP_ISS.read_text(encoding="utf-8")


# ─────────────────────────────────────────────────────────────────────────
# QW-05 / F-01 — start mode
# ─────────────────────────────────────────────────────────────────────────


def test_installer_re_registers_the_service_on_every_install():
    """An upgrade must pick up the new start mode, depend and account.

    WinSW's ``install`` creates a fresh SCM entry, so stop -> uninstall ->
    install -> start is what makes the rendered XML effective on an existing
    installation (and never touches <DATA_DIR>, which lives outside {app}).
    """
    source = _iss()
    assert "winsw-stop-pre" in source
    assert "'uninstall'" in source
    stop = source.index("winsw-stop-pre")
    uninstall = source.index("'winsw-uninstall-pre'")
    install = source.index("'winsw-install'")
    start = source.index("'winsw-start'")
    assert stop < uninstall < install < start


# ─────────────────────────────────────────────────────────────────────────
# QW-06 / F-06 — the PostgreSQL dependency
# ─────────────────────────────────────────────────────────────────────────


def test_installer_passes_the_postgres_service_to_the_renderer():
    source = _iss()
    assert "ResolvedPgService" in source
    assert "-PgService" in source
    # Our own install is known by name + directory (no localized text).
    assert "if OurPostgresServerPresent then" in source
    assert "PgDepResolved := '{#PgServiceName}'" in source
    # A reused server is found from the listener's PID through WMI, never from
    # netstat's localized state column or a display name.
    assert "Win32_Service WHERE ProcessId = " in source
    assert "WbemScripting.SWbemLocator" in source
    assert "except" in source  # undeterminable -> no <depend>


def test_service_account_switch_is_passed_to_the_renderer():
    source = _iss()
    assert '#define ServiceAccountMode "NetworkService"' in source
    assert '-ServiceAccount "{#ServiceAccountMode}"' in source


# ─────────────────────────────────────────────────────────────────────────
# QW-07 / F-07 — DB timeout
# ─────────────────────────────────────────────────────────────────────────


def test_published_dsn_bounds_the_connect_timeout():
    source = _iss()
    assert "?connect_timeout=5" in source
    # Still password-free: the launcher substitutes it from database.env.
    assert "'DATABASE_URL=postgresql://app_user@127.0.0.1:{#PgPort}/'" in source


def test_launcher_retries_the_first_database_connection_with_backoff(monkeypatch):
    attempts: list[str] = []

    class _Conn:
        def close(self) -> None:  # pragma: no cover - trivial
            pass

    def connect(url: str, connect_timeout: int = 5):
        attempts.append(url)
        if len(attempts) < 3:
            raise OSError("connection refused")
        return _Conn()

    monkeypatch.setitem(
        sys.modules, "psycopg2", types.SimpleNamespace(connect=connect)
    )
    monkeypatch.setenv("DATABASE_URL", "postgresql://app_user@127.0.0.1:5432/x")

    log = _RecordingLogger()
    slept: list[float] = []
    assert run_production._wait_for_database(log, sleep=slept.append) is True
    assert len(attempts) == 3
    assert slept == [1.0, 2.0]
    assert [entry[0] for entry in log.entries] == [
        "database_wait_retry",
        "database_wait_retry",
        "database_ready",
    ]
    # Never the DSN (it carries the password) — only the error class.
    assert "app_user" not in repr(log.entries)


def test_launcher_gives_up_after_the_budget_and_still_starts(monkeypatch):
    def connect(url: str, connect_timeout: int = 5):
        raise OSError("connection refused")

    monkeypatch.setitem(
        sys.modules, "psycopg2", types.SimpleNamespace(connect=connect)
    )
    monkeypatch.setenv("DATABASE_URL", "postgresql://app_user@127.0.0.1:5432/x")

    log = _RecordingLogger()
    assert run_production._wait_for_database(log, timeout=0.0, sleep=lambda _s: None) is False
    assert log.entries[-1][0] == "database_unavailable"
    assert "health/ready" in log.entries[-1][1]["hint"]


def test_launcher_skips_the_wait_for_a_non_postgres_url(monkeypatch):
    monkeypatch.setenv("DATABASE_URL", "sqlite:///:memory:")
    log = _RecordingLogger()
    assert run_production._wait_for_database(log, sleep=lambda _s: None) is False
    assert log.entries == [("database_wait_skipped", {"reason": "not_postgresql"})]


def test_startup_phase_timings_are_logged_as_one_event():
    """One event per flush: a supervisor reading the wrapper's stdout sees the
    breakdown without a burst of one line per phase."""
    log = _RecordingLogger()
    phases = run_production._StartupPhases()
    phases.mark("secrets")
    phases.mark("settings_import")
    phases.flush(log)
    assert [entry[0] for entry in log.entries] == ["startup_phases"]
    snapshot = log.entries[0][1]["phases"]
    assert list(snapshot) == ["secrets", "settings_import"]
    assert all(isinstance(ms, float) for ms in snapshot.values())
    assert "elapsed_ms" in log.entries[0][1]
    # Flushing again does not repeat phases, and an empty flush logs nothing.
    phases.flush(log)
    assert len(log.entries) == 1


def test_launcher_instruments_every_pre_uvicorn_phase():
    source = run_production.__file__
    text = Path(source).read_text(encoding="utf-8")
    for phase in (
        "launcher_import",
        "env_file",
        "secrets",
        "database_url",
        "settings_import",
        "acl",
        "logging",
        "database_warmup",
        "endpoint_publish",
        "port_probe",
        "uvicorn_import",
    ):
        assert f'phases.mark("{phase}")' in text, phase


# ─────────────────────────────────────────────────────────────────────────
# QW-04 — the in-process DACL check used to skip redundant icacls runs
# ─────────────────────────────────────────────────────────────────────────


def _data_dir_with_credentials(tmp_path: Path) -> Path:
    root = tmp_path / "ProgramData" / "SupermarketPro"
    (root / "config").mkdir(parents=True)
    (root / "logs").mkdir()
    for name in (".env", "secrets.env", "database.env"):
        (root / "config" / name).write_text("X=1\n", encoding="utf-8")
    return root


def test_acl_state_matches_only_when_every_target_satisfies_the_contract(tmp_path):
    root = _data_dir_with_credentials(tmp_path)
    targets = acl_state.contract_targets(root)
    assert {str(path.name) for path, _ in targets} == {
        ".env",
        "secrets.env",
        "database.env",
        "logs",
    }

    def perfect(path: Path) -> str:
        spec = next(spec for target, spec in targets if target == path)
        prefix = "D:PAI" if spec.protected else "D:AI"
        flags = spec.inherit_flags.replace("(", "").replace(")", "")
        aces = "".join(
            f"(A;{flags};FA;;;{acl.SDDL_CODES.get(sid, sid)})"
            for sid, _ in spec.aces
        )
        return prefix + aces

    assert acl_state.data_dir_acl_matches(root, reader=perfect) is True
    # Per object: nothing left to apply when everything already matches.
    assert acl_state.targets_needing_acl(root, reader=perfect) == []


def test_acl_state_applies_only_the_objects_that_differ(tmp_path):
    """Measured under the real service identity: re-ACLing a file this process
    does not own (``config\\.env``, set by the installer) fails with icacls
    exit 5 and only produced an ``Access denied`` warning on every boot.
    """
    root = _data_dir_with_credentials(tmp_path)
    targets = acl_state.contract_targets(root)
    logs = next(path for path, _ in targets if path.name == "logs")

    def only_logs_differs(path: Path) -> str:
        spec = next(spec for target, spec in targets if target == path)
        prefix = "D:PAI" if spec.protected else "D:AI"
        flags = spec.inherit_flags.replace("(", "").replace(")", "")
        aces = "".join(
            f"(A;{flags};FA;;;{acl.SDDL_CODES.get(sid, sid)})"
            for sid, _ in spec.aces
        )
        return "D:PAI" if path == logs else (prefix + aces)

    pending = acl_state.targets_needing_acl(root, reader=only_logs_differs)
    assert [path for path, _ in pending] == [logs]


def test_harden_config_acls_skips_when_nothing_differs(tmp_path, monkeypatch):
    root = _data_dir_with_credentials(tmp_path)
    calls: list[str] = []
    monkeypatch.setattr(
        acl_state, "targets_needing_acl", lambda _dir, **_kw: []
    )
    monkeypatch.setattr(acl, "harden_data_dir", lambda _dir: calls.append("all"))
    monkeypatch.setattr(acl, "apply_spec", lambda _p, _s: calls.append("one"))
    assert run_production._harden_config_acls(root) == "skipped"
    assert calls == []


def test_harden_config_acls_reports_partial_when_an_object_cannot_be_written(
    tmp_path, monkeypatch
):
    root = _data_dir_with_credentials(tmp_path)
    target = root / "config" / ".env"
    spec = acl.credential_file_spec(target)
    monkeypatch.setattr(
        acl_state, "targets_needing_acl", lambda _dir, **_kw: [(target, spec)]
    )

    def denied(_path, _spec):
        raise acl.AclError("icacls failed for config\\.env (exit 5)")

    monkeypatch.setattr(acl, "apply_spec", denied)
    assert run_production._harden_config_acls(root) == "failed"


def test_install_mode_reads_the_installer_record(tmp_path):
    """The mode marker decides whether the ACL contract applies (Phase 3D:
    REHEARSAL needs the identity record and both paths to agree)."""
    app = tmp_path / "app"
    app.mkdir()
    (app / "install.txt").write_text("mode=REHEARSAL\n", encoding="utf-8")
    (tmp_path / "config").mkdir()
    (tmp_path / "config" / "install_mode.txt").write_text(
        f"mode=REHEARSAL\ndata_dir={tmp_path}\ninstall_root={app}\n",
        encoding="utf-8",
    )
    assert run_production._install_mode(tmp_path, app_root=app)[0] == "REHEARSAL"
    (tmp_path / "config" / "install_mode.txt").write_text(
        "mode=PRODUCTION\n", encoding="utf-8"
    )
    assert run_production._install_mode(tmp_path, app_root=app)[0] == "PRODUCTION"
    # a tree with no marker keeps the Production contract
    (tmp_path / "config" / "install_mode.txt").unlink()
    assert run_production._install_mode(tmp_path, app_root=app)[0] == "PRODUCTION"


def test_install_mode_defaults_to_production(tmp_path):
    """No record, or an unusable record, keeps the Production ACL contract."""
    assert run_production._install_mode(tmp_path)[0] == "PRODUCTION"
    (tmp_path / "config").mkdir()
    (tmp_path / "config" / "install_mode.txt").write_text(
        "mode=\n", encoding="utf-8"
    )
    assert run_production._install_mode(tmp_path)[0] == "PRODUCTION"
    (tmp_path / "config" / "install_mode.txt").write_text(
        "\x00\xff binary", encoding="utf-8", errors="ignore"
    )
    assert run_production._install_mode(tmp_path)[0] == "PRODUCTION"


def test_rehearsal_mode_does_not_apply_the_production_acl_contract(
    tmp_path, monkeypatch
):
    """REHEARSAL must not harden credential DACLs; PRODUCTION must."""
    source = Path(run_production.__file__).read_text(encoding="utf-8")
    body = source[
        source.index("install_mode, install_mode_reason = _install_mode(data_dir)") :
    ]
    body = body[: body.index("phases.mark(\"acl\")")]
    assert "if install_mode == \"REHEARSAL\"" in body
    assert body.index("if install_mode") < body.index("_harden_config_acls")
    assert 'acl_outcome = "practice"' in body
    # the production call is still there, unchanged
    assert "acl_outcome = _harden_config_acls(data_dir)" in body

    root = _data_dir_with_credentials(tmp_path)
    calls: list[str] = []
    monkeypatch.setattr(
        run_production, "_harden_config_acls", lambda _d: calls.append("hardened") or "applied"
    )
    assert run_production._install_mode(root)[0] == "PRODUCTION"
    assert calls == []  # the helper alone never hardens


def test_acl_state_refuses_to_skip_when_anything_is_unknown(tmp_path):
    root = _data_dir_with_credentials(tmp_path)

    def unreadable(path: Path) -> str:
        raise OSError(5, "access denied")

    # Unreadable -> normal icacls pass (never a silent skip).
    assert acl_state.data_dir_acl_matches(root, reader=unreadable) is False
    # A DACL that grants nothing -> normal pass.
    assert acl_state.data_dir_acl_matches(root, reader=lambda _p: "D:PAI") is False
    # Nothing created yet -> normal pass.
    assert acl_state.data_dir_acl_matches(tmp_path / "empty", reader=lambda _p: "D:PAI(A;;FA;;;BA)") is False


# ─────────────────────────────────────────────────────────────────────────
# F-09 — the account WinSW 2.12.0 parses, and the upgrade ACL coverage
# ─────────────────────────────────────────────────────────────────────────


def _grant_script() -> str:
    return ACL_PS1.read_text(encoding="utf-8")


def test_grant_script_covers_every_production_data_subdir():
    """Runtime path inventory, item by item.

    ``ensure_data_dirs`` creates DATA_SUBDIRS under <DATA_DIR>; the installer
    ACL script must grant the service account Modify on each of them, because
    a NetworkService backend writes there (server_id, license state, backups,
    logs and the endpoint descriptor).
    """
    source = _grant_script()
    start = source.index("$DataSubdirs = @(")
    end = source.index(")", start)
    declared = {
        item.strip().strip("'\"")
        for item in source[start:end].split("(")[1].split(",")
    }
    assert set(DATA_SUBDIRS) <= declared, (set(DATA_SUBDIRS) - declared)
    # installers/ holds the bundled PG installer an admin may run later.
    assert "installers" in declared
    # The script grants the SID, never a localized account name.
    assert "$SID_NETWORK_SERVICE = '*S-1-5-20'" in source
    assert "${accountSid}:(OI)(CI)M" in source
    assert "$Account = 'NT AUTHORITY\\NetworkService'" in source


def test_installer_re_acl_on_every_install_including_upgrades():
    """Upgrade path: files written while running as LocalSystem.

    ``ProductionServiceRegister`` runs ``grant_data_dir_acl.ps1`` before the
    service is (re)installed, on every install — that is what re-grants
    ``license\\``, ``backups\\``, ``logs\\`` and ``data\\`` for the new account.
    """
    source = _iss()
    acl_call = source.index("grant_data_dir_acl.ps1")
    install = source.index("'winsw-install'")
    assert acl_call < install
    assert "if (not UpgradeMode)" not in source[
        acl_call - 400 : acl_call + 200
    ]


def test_grant_script_only_recurses_where_it_is_measured_safe():
    """Recursion is allowed in exactly two places, both named here.

    Measured with the NetworkService harness (2026-11-29): without the second
    one, ``backups\\*.bak`` and ``data\\server_id`` created by the
    LocalSystem-era install stayed ``PermissionError`` for S-1-5-20 after an
    upgrade, because the old installer had removed inheritance from them.
    ``license\\`` is NOT in the list any more: ``app.core.acl`` owns it with
    its own PROTECTED DACL (``license_dir_spec``), and
    ``/inheritance:e`` there would re-attach the ``C:\\ProgramData`` ACEs
    ordinary users inherit — exactly the exposure the licence ACL finding
    describes.  The data root itself, ``config\\`` (credential contracts),
    ``logs\\`` (``app.core.acl`` owns its files) and ``postgres\\``
    (PostgreSQL owns it) are never recursed into either.
    """
    source = _grant_script()
    for line in source.splitlines():
        if line.strip().startswith(("&", "Invoke-")) and "/T" in line:
            assert "$InstallDir" in line or "$dir" in line, line

    block = source[source.index("$InheritanceRepairDirs = @("):]
    declared = {
        item.strip().strip("'\"")
        for item in block.split("(")[1].split(")")[0].split(",")
    }
    assert declared == {"backups", "data", "installers"}
    assert "config" not in declared and "logs" not in declared
    assert "postgres" not in declared
    assert "license" not in declared, (
        "license\\ keeps its protected DACL: /inheritance:e would re-attach "
        "the ordinary-user ACEs"
    )

    # Re-attach inheritance, and only that: no executed line may strip it
    # from the data root.  The one exception is the dedicated machine-wide
    # trial ledger directory (ProgramData\KlickPOS\Licensing), which must
    # carry its own protected DACL (SYSTEM/Administrators/service account)
    # and is never inside the data root's inherited tree.
    assert "icacls $dir /T /C /Q /inheritance:e" in source
    assert "Invoke-Icacls @($MachineLedgerDir, '/inheritance:r')" in source
    for line in source.splitlines():
        if line.strip().startswith(("&", "Invoke-")):
            if "/inheritance:r" in line:
                assert "$MachineLedgerDir" in line, line


@pytest.mark.skipif(sys.platform != "win32", reason="PowerShell is Windows-only")
class TestRenderedServiceXml:
    """Execute the shipped renderer — the real contract, not its source text."""

    def _render(self, tmp_path: Path, *extra: str) -> subprocess.CompletedProcess:
        out = tmp_path / "SupermarketProBackend.xml"
        return subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(RENDER_PS1),
                "-OutFile",
                str(out),
                "-InstallDir",
                str(tmp_path / "app"),
                "-DataDir",
                str(tmp_path / "data"),
                *extra,
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=120,
        )

    def test_network_service_is_rendered_with_v2_element_names(self, tmp_path):
        proc = self._render(tmp_path)
        assert proc.returncode == 0, proc.stdout + proc.stderr
        root = ET.parse(tmp_path / "SupermarketProBackend.xml").getroot()
        account = root.find("serviceaccount")
        assert account is not None
        assert account.findtext("domain") == "NT AUTHORITY"
        assert account.findtext("user") == "NetworkService"
        assert account.find("username") is None
        assert account.find("password") is None
        assert root.find("delayedAutoStart") is None
        assert root.findtext("startmode") == "Automatic"

    def test_local_system_switch_removes_the_block(self, tmp_path):
        proc = self._render(tmp_path, "-ServiceAccount", "LocalSystem")
        assert proc.returncode == 0, proc.stdout + proc.stderr
        root = ET.parse(tmp_path / "SupermarketProBackend.xml").getroot()
        # No element == WinSW's documented LocalSystem default, i.e. exactly
        # what every pre-F-09 build was verified with.
        assert root.find("serviceaccount") is None

    def test_pg_service_becomes_a_real_dependency(self, tmp_path):
        proc = self._render(
            tmp_path, "-PgService", "postgresql-supermarketpro-18"
        )
        assert proc.returncode == 0, proc.stdout + proc.stderr
        root = ET.parse(tmp_path / "SupermarketProBackend.xml").getroot()
        assert root.findtext("depend") == "postgresql-supermarketpro-18"

    def test_unknown_account_value_is_rejected(self, tmp_path):
        proc = self._render(tmp_path, "-ServiceAccount", "LocalService")
        assert proc.returncode != 0


class _RecordingLogger:
    """Minimal structlog-shaped recorder for the launcher's log calls."""

    def __init__(self) -> None:
        self.entries: list[tuple[str, dict]] = []

    def info(self, event: str, **kwargs) -> None:
        self.entries.append((event, kwargs))

    def warning(self, event: str, **kwargs) -> None:
        self.entries.append((event, kwargs))

    def critical(self, event: str, **kwargs) -> None:
        self.entries.append((event, kwargs))
