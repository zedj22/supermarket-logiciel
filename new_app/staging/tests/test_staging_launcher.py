"""Static and dry-run checks for the hardened staging launcher.

Scope: only ``new_app/staging``.  These tests never start a service, never
connect to PostgreSQL, never run a migration and never write to the staging
data directory (the launcher's ``-Check`` mode is side-effect free).

The runtime cases invoke ``run_staging_backend.ps1 -Check`` in a child
PowerShell with a controlled environment; secrets are throwaway probe strings
and are asserted absent from the output.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

STAGING_DIR = Path(__file__).resolve().parents[1]
SCRIPT = STAGING_DIR / "run_staging_backend.ps1"
NEW_APP_ROOT = STAGING_DIR.parent
BACKEND_ROOT = NEW_APP_ROOT / "backend"
REPO_ROOT = NEW_APP_ROOT.parent

PROBE_SECRET = "probe-password-DO-NOT-PRINT-9f3a"
STAGING_URL = (
    f"postgresql://staging_probe:{PROBE_SECRET}@127.0.0.1:5433/supermarket_pro_staging"
)
PRODUCTION_URL = (
    f"postgresql://staging_probe:{PROBE_SECRET}@127.0.0.1:5432/supermarket_pro"
)

POWERSHELL = shutil.which("powershell") or shutil.which("pwsh")
WINDOWS_ONLY = pytest.mark.skipif(
    sys.platform != "win32" or not POWERSHELL, reason="PowerShell (Windows)"
)


def script_text() -> str:
    return SCRIPT.read_text(encoding="utf-8")


# ── static contract ────────────────────────────────────────────────────────


def test_script_exists_and_requires_the_dedicated_variable() -> None:
    text = script_text()

    assert SCRIPT.is_file()
    assert "KLICKPOS_STAGING_DATABASE_URL" in text
    assert "missing_staging_database_url" in text
    assert "backend\\.env" in text  # documented: never a fallback


def test_script_rejects_the_live_database_name() -> None:
    text = script_text()

    assert "production_database_refused" in text
    assert "'supermarket_pro'" in text
    assert "supermarket_pro_staging" in text


def test_script_uses_the_dedicated_staging_data_directory() -> None:
    text = script_text()

    assert "$env:DATA_DIR = $dataFull" in text
    assert "LOCALAPPDATA" in text
    assert "'KlickPOS\\Staging'" in text
    assert "data_dir_inside_repository" in text
    assert "data_dir_inside_program_files" in text


def test_script_disables_udp_discovery_and_lan_mode() -> None:
    text = script_text()

    assert "$env:DISCOVERY_ENABLED = '0'" in text
    assert "$env:DISCOVERY_PORT = '0'" in text
    assert "$env:LAN_MODE = '0'" in text


def test_script_selects_the_staging_trust_profile_only() -> None:
    text = script_text()

    assert "$env:LICENSE_TRUST_PROFILE = 'staging'" in text
    assert re.search(r"Remove-Item Env:LICENSE_VERIFICATION_KEYS_FILE", text)
    assert re.search(r"Remove-Item Env:LICENSE_STATE_DIR", text)
    # The production registry is never selected or written.
    assert "LICENSE_TRUST_PROFILE = 'production'" not in text
    assert "verification_keys.json" not in text


def test_script_binds_loopback_port_8010_only() -> None:
    text = script_text()

    assert "$BindHost = '127.0.0.1'" in text
    assert "$HttpPort = 8010" in text
    assert "--host $BindHost --port $HttpPort" in text
    assert "0.0.0.0" not in text


def test_script_never_runs_migrations_or_the_production_launcher() -> None:
    text = script_text().lower()

    assert "alembic" not in text
    assert "run_production" not in text
    assert "upgrade" not in text
    # The only migration reference is the plan marker `migrations=no`.
    assert text.count("migrations=no") == 1


def test_script_does_not_modify_files() -> None:
    text = script_text()

    for cmdlet in (
        "New-Item",
        "Set-Content",
        "Add-Content",
        "Out-File",
        "Copy-Item",
        "Move-Item",
        "Rename-Item",
        "Remove-Item -Path",
        "Export-Clixml",
    ):
        assert cmdlet not in text, cmdlet

    # Remove-Item is used only to clear inherited environment variables.
    for line in text.splitlines():
        if "Remove-Item" in line:
            assert "Env:" in line, line


def test_script_never_prints_the_database_url() -> None:
    text = script_text()

    for line in text.splitlines():
        if re.search(r"Write-(Host|Output|Error|Verbose|Warning)", line):
            assert "$stagingUrl" not in line, line
            assert "$env:DATABASE_URL" not in line, line


# ── runtime dry-run behaviour ──────────────────────────────────────────────


def _clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in (
        "KLICKPOS_STAGING_DATABASE_URL",
        "DATABASE_URL",
        "DATA_DIR",
        "LICENSE_STATE_DIR",
        "LICENSE_VERIFICATION_KEYS_FILE",
        "LICENSE_TRUST_PROFILE",
        "LICENSE_ENFORCEMENT",
        "DISCOVERY_ENABLED",
        "DISCOVERY_PORT",
        "LAN_MODE",
        "PG_ADMIN_URL",
    ):
        env.pop(key, None)
    return env


def _run_check(*extra: str, staging_url: str | None = None) -> subprocess.CompletedProcess:
    env = _clean_env()
    if staging_url is not None:
        env["KLICKPOS_STAGING_DATABASE_URL"] = staging_url
    return subprocess.run(
        [
            POWERSHELL,
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(SCRIPT),
            "-Check",
            *extra,
        ],
        capture_output=True,
        text=True,
        timeout=60,
        env=env,
    )


def _plan_fields(stdout: str) -> dict[str, str]:
    line = next(
        (item for item in stdout.splitlines() if item.startswith("STAGING_PLAN ")),
        None,
    )
    assert line, stdout
    match = re.fullmatch(
        r"ok=(?P<ok>\S+) database=(?P<database>\S+) data_dir=(?P<data_dir>.+) "
        r"http=(?P<http>\S+) trust_profile=(?P<profile>\S+) "
        r"discovery_enabled=(?P<discovery>\S+) lan_mode=(?P<lan>\S+) "
        r"udp_discovery_port=(?P<udp>\S+) migrations=(?P<migrations>\S+)",
        line[len("STAGING_PLAN ") :],
    )
    assert match, line
    return match.groupdict()


@WINDOWS_ONLY
def test_refuses_to_run_without_the_staging_database_url() -> None:
    result = _run_check()

    assert result.returncode == 2, result.stdout + result.stderr
    assert "STAGING_REFUSED code=missing_staging_database_url" in result.stdout
    assert "STAGING_PLAN" not in result.stdout


@WINDOWS_ONLY
def test_refuses_the_live_supermarket_pro_database() -> None:
    result = _run_check(staging_url=PRODUCTION_URL)

    assert result.returncode == 2, result.stdout + result.stderr
    assert "STAGING_REFUSED code=production_database_refused" in result.stdout
    assert PROBE_SECRET not in result.stdout + result.stderr


@WINDOWS_ONLY
@pytest.mark.parametrize(
    "url",
    [
        "not-a-url",
        "sqlite:///staging.db",
        "mysql://user:pass@127.0.0.1/staging",
        "postgresql://user:pass@127.0.0.1:5432",
    ],
)
def test_refuses_an_invalid_or_targetless_url(url: str) -> None:
    result = _run_check(staging_url=url)

    assert result.returncode == 2, result.stdout + result.stderr
    assert "invalid_staging_database_url" in result.stdout


@WINDOWS_ONLY
def test_accepts_a_dedicated_staging_url_and_uses_the_isolated_defaults(
    tmp_path: Path,
) -> None:
    result = _run_check(staging_url=STAGING_URL)

    assert result.returncode == 0, result.stdout + result.stderr
    fields = _plan_fields(result.stdout)
    local_appdata = Path(os.environ["LOCALAPPDATA"])
    assert fields["database"] == "supermarket_pro_staging"
    assert Path(fields["data_dir"]) == local_appdata / "KlickPOS" / "Staging"
    assert fields["http"] == "127.0.0.1:8010"
    assert fields["profile"] == "staging"
    assert fields["discovery"] == "0"
    assert fields["lan"] == "0"
    assert fields["udp"] == "0"
    assert fields["migrations"] == "no"
    assert PROBE_SECRET not in result.stdout + result.stderr


@WINDOWS_ONLY
def test_custom_data_dir_is_accepted_but_never_created(tmp_path: Path) -> None:
    custom = tmp_path / "klickpos-staging-state"
    result = _run_check("-DataDir", str(custom), staging_url=STAGING_URL)

    assert result.returncode == 0, result.stdout + result.stderr
    assert Path(_plan_fields(result.stdout)["data_dir"]) == custom
    assert not custom.exists(), "the launcher must not create directories"


@WINDOWS_ONLY
def test_refuses_a_data_dir_inside_the_repository() -> None:
    inside = STAGING_DIR / ".staging-state"
    result = _run_check("-DataDir", str(inside), staging_url=STAGING_URL)

    assert result.returncode == 2, result.stdout + result.stderr
    assert "STAGING_REFUSED code=data_dir_inside_repository" in result.stdout
    assert not inside.exists()


@WINDOWS_ONLY
def test_refuses_a_data_dir_inside_program_files() -> None:
    program_files = os.environ.get("ProgramFiles")
    if not program_files:
        pytest.skip("ProgramFiles is not set")

    inside = Path(program_files) / "KlickPOS" / "Staging"
    result = _run_check("-DataDir", str(inside), staging_url=STAGING_URL)

    assert result.returncode == 2, result.stdout + result.stderr
    assert "STAGING_REFUSED code=data_dir_inside_program_files" in result.stdout


@WINDOWS_ONLY
def test_the_launcher_only_targets_staging_files_and_the_backend_entrypoint() -> None:
    text = script_text()

    # Reads the backend only to locate `app\main.py` and start Uvicorn from it.
    assert "app\\main.py" in text
    assert "-m uvicorn app.main:app" in text
    assert "run_production.py" not in text
    for artefact in ("setup.iss", "build_release", "stage_payload", "installer\\"):
        assert artefact not in text, artefact
    assert "supermarket_pos.exe" not in text.lower()
    assert (BACKEND_ROOT / "app" / "main.py").is_file()
    assert SCRIPT.is_relative_to(NEW_APP_ROOT)
    assert SCRIPT.is_relative_to(REPO_ROOT)
