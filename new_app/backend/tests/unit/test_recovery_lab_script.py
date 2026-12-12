"""Tests for ``tools/dev_recovery_lab.ps1``.

The script is never *executed* here: destructive actions are not run.  The
pure helpers (path guard, argument construction) are dot-sourced in library
mode with the real Windows PowerShell 5.1 parser, and the rest of the safety
contract is asserted statically.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[4]
LAB_SCRIPT = REPO_ROOT / "tools" / "dev_recovery_lab.ps1"
POWERSHELL = shutil.which("powershell")
ROOT = r"C:\Users\MSI\AppData\Local\Temp\klickpos_recovery_lab"
DATA = ROOT + r"\data"

needs_powershell = pytest.mark.skipif(
    sys.platform != "win32" or POWERSHELL is None,
    reason="needs Windows PowerShell 5.1",
)

HELPER = r"""
param([string]$ScriptPath, [string]$Mode, [string]$Path, [string]$Root, [string]$LabDataDir)
$env:KLICKPOS_LAB_LIB = '1'
. $ScriptPath -Action Status | Out-Null
switch ($Mode) {
    'path'        { if (Test-LabPath -Path $Path -Root $Root) { 'true' } else { 'false' } }
    'assert'      { try { Assert-LabPath -Path $Path -Root $Root; 'ok' } catch { 'refused' } }
    'register'    { (Get-RegisterArguments -ServiceName 'klickpos-lab-pg' -DataDir $LabDataDir) -join '|' }
    'register-ns' { (Get-RegisterArguments -ServiceName 'klickpos-lab-pg' -DataDir $LabDataDir -RunAsNetworkService) -join '|' }
    'initdb'      { (Get-InitdbArguments -DataDir $LabDataDir) -join '|' }
    'format'      { Format-CommandLine 'C:\Program Files\PostgreSQL\18\bin\pg_ctl.exe' (Get-RegisterArguments -ServiceName 'klickpos-lab-pg' -DataDir $LabDataDir) }
}
"""


def _text() -> str:
    return LAB_SCRIPT.read_text(encoding="ascii")


@pytest.fixture(scope="module")
def helper(tmp_path_factory) -> Path:
    path = tmp_path_factory.mktemp("lablib") / "helper.ps1"
    path.write_text(HELPER, encoding="ascii")
    return path


def _run(helper: Path, mode: str, path: str = "", root: str = ROOT, data: str = DATA) -> str:
    result = subprocess.run(
        [
            POWERSHELL,
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(helper),
            "-ScriptPath",
            str(LAB_SCRIPT),
            "-Mode",
            mode,
            "-Path",
            path,
            "-Root",
            root,
            "-LabDataDir",
            data,
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.strip()


# ── Static safety contract ──────────────────────────────────────────────


def test_script_exists():
    assert LAB_SCRIPT.is_file(), f"missing {LAB_SCRIPT}"


def test_lab_constants_are_fixed():
    text = _text()
    assert "$ServiceName = 'klickpos-lab-pg'" in text
    assert "$LabPort = 55432" in text
    assert "$LabDb = 'klickpos_lab'" in text
    assert "klickpos_recovery_lab" in text


def test_never_targets_the_shared_development_service():
    text = _text()
    for line in text.splitlines():
        if "postgresql-x64-18" in line:
            assert "sc.exe" not in line, line
            assert "Start-Service" not in line, line
            assert "Stop-Service" not in line, line


def test_ports_5432_and_8000_are_protected():
    text = _text()
    assert "5432" in text and "8000" in text
    assert "Refusing to use protected port" in text


def test_ace_is_exactly_lcrp_for_one_sid():
    text = _text()
    assert "$AcePattern = '(A;;LCRP;;;'" in text
    assert '(A;;LCRP;;;$Sid)' in text
    assert "S-1-1-0" not in text


def test_service_is_registered_with_pg_ctl_not_a_hand_built_sc_bin_path():
    text = _text()
    assert "sc.exe create" not in text
    assert "binPath=" not in text
    assert "'register', '-N'" in text
    assert "$pgCtl @registerArgs" in text


def test_setup_is_atomic_dry_runnable_and_idempotent():
    text = _text()
    assert "[switch]$DryRun" in text
    assert "Rollback:" in text
    assert "$createdService" in text
    assert "$createdDataDir" in text
    assert "$aceAdded" in text
    assert "already registered (idempotent)" in text


def test_teardown_removes_service_data_and_path_is_guarded():
    text = _text()
    assert "sc.exe delete $ServiceName" in text
    assert "Remove-Item -LiteralPath $LabRoot -Recurse -Force" in text
    assert "Assert-LabPath" in text
    assert "outside the lab directory" in text


def test_root_is_inside_temp_and_guarded():
    text = _text()
    assert "function Assert-LabRoot" in text
    assert "Join-Path $env:TEMP 'klickpos_recovery_lab'" in text


def test_kill_only_targets_lab_postgres_processes():
    text = _text()
    assert "Name='postgres.exe'" in text
    assert '$_.CommandLine -like "*$DataDir*"' in text


def test_script_never_elevates_itself_or_writes_env_files():
    text = _text()
    assert "Start-Process -Verb RunAs" not in text
    assert "Set-Content" not in text
    assert "Out-File" not in text


def test_setup_prints_the_dev_lab_environment():
    text = _text()
    for name in (
        "DEV_RECOVERY_LAB",
        "PG_SERVICE_NAME",
        "PG_DATA_DIR",
        "PG_PORT",
        "PORT              = '8010'",
        "APP_ENV",
    ):
        assert name in text, f"{name} missing from the printed environment"
    assert "$env:DATABASE_URL" in text


def test_migrations_are_run_against_the_lab_database():
    text = _text()
    assert "-m alembic upgrade head" in text
    assert "127.0.0.1:$LabPort/$LabDb" in text


def test_setup_seeds_the_rbac_catalog():
    """A migrated lab DB has no roles/permissions (R13-3): seed them."""
    text = _text()
    assert "-m app.core.rbac_bootstrap --apply" in text
    assert text.count("-m app.core.rbac_bootstrap --apply") == 2, (
        "the seed must appear in -DryRun output and in the real Setup path"
    )
    assert "users untouched" in text


# ── Real PowerShell: path guard ────────────────────────────────────────


@needs_powershell
@pytest.mark.parametrize(
    ("path", "expected"),
    [
        (ROOT, "true"),                       # the lab root itself
        (DATA, "true"),                       # a child
        (ROOT + "\\", "true"),                # trailing separator
        (ROOT + r"\logs", "true"),
        (ROOT + "2", "false"),                # sibling with the same prefix
        (ROOT + "_extra", "false"),
        (ROOT + r"\..\evil", "false"),        # traversal
        (DATA + r"\..\..\evil", "false"),
        (r"C:\Windows\System32", "false"),    # outside
        (r"C:\Users\MSI\AppData\Local\Temp", "false"),
    ],
)
def test_path_guard(helper, path, expected):
    assert _run(helper, "path", path=path) == expected


@needs_powershell
def test_assert_lab_path_accepts_the_root_and_refuses_outside(helper):
    assert _run(helper, "assert", path=ROOT) == "ok"
    assert _run(helper, "assert", path=ROOT + "2") == "refused"
    assert _run(helper, "assert", path=r"C:\Windows") == "refused"


# ── Real PowerShell: command construction ─────────────────────────────


@needs_powershell
def test_register_arguments_use_pg_ctl_register(helper):
    assert _run(helper, "register") == "|".join(
        ["register", "-N", "klickpos-lab-pg", "-D", DATA, "-S", "demand", "-w"]
    )


@needs_powershell
def test_network_service_adds_only_the_account(helper):
    args = _run(helper, "register-ns").split("|")
    assert args[-2:] == ["-U", r"NT AUTHORITY\NetworkService"]
    assert "runservice" not in args
    assert "binPath=" not in "|".join(args)


@needs_powershell
def test_initdb_arguments_keep_the_data_dir_as_one_element(helper):
    args = _run(helper, "initdb").split("|")
    assert args[:2] == ["-D", DATA]
    assert "--auth=trust" in args
    assert "--locale=C" in args


@needs_powershell
def test_formatted_command_line_quotes_paths_with_spaces(helper):
    line = _run(helper, "format", data=r"C:\Temp\lab path\data")
    assert line.startswith('"C:\\Program Files\\PostgreSQL\\18\\bin\\pg_ctl.exe" register')
    assert '"C:\\Temp\\lab path\\data"' in line
