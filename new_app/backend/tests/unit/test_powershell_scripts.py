"""Every shipped PowerShell script must parse and be encoding-safe.

Windows PowerShell 5.1 reads a BOM-less file as ANSI, so a non-ASCII byte in a
BOM-less script can corrupt a string or a variable reference.  These tests use
the real PowerShell 5.1 parser (``powershell.exe``, not ``pwsh``) and never
execute the scripts.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[4]
SCRIPT_DIRS = (
    REPO_ROOT / "tools",
    REPO_ROOT / "installer",
    REPO_ROOT / "new_app" / "backend" / "winsw",
)
POWERSHELL = shutil.which("powershell")

CHECKER = """param([string]$Path)
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) {
    foreach ($e in $errors) {
        Write-Output ("line {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message)
    }
    exit 1
}
exit 0
"""

pytestmark = pytest.mark.skipif(
    sys.platform != "win32" or POWERSHELL is None,
    reason="needs Windows PowerShell 5.1",
)


def _scripts() -> list[Path]:
    found: list[Path] = []
    for directory in SCRIPT_DIRS:
        found.extend(sorted(directory.glob("*.ps1")))
    return found


@pytest.fixture(scope="module")
def checker(tmp_path_factory) -> Path:
    path = tmp_path_factory.mktemp("psparse") / "parse.ps1"
    path.write_text(CHECKER, encoding="ascii")
    return path


def test_scripts_exist():
    assert _scripts(), "no PowerShell script found; the test would be vacuous"


def test_every_script_parses_with_windows_powershell(checker):
    for script in _scripts():
        result = subprocess.run(
            [
                POWERSHELL,
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(checker),
                "-Path",
                str(script),
            ],
            capture_output=True,
            text=True,
            timeout=120,
        )
        assert result.returncode == 0, (
            f"{script.relative_to(REPO_ROOT)} does not parse:\n"
            f"{result.stdout}{result.stderr}"
        )


def test_every_script_is_pure_ascii_or_has_a_utf8_bom():
    for script in _scripts():
        data = script.read_bytes()
        has_bom = data.startswith(b"\xef\xbb\xbf")
        non_ascii = [byte for byte in data if byte > 127]
        assert not non_ascii or has_bom, (
            f"{script.relative_to(REPO_ROOT)} contains non-ASCII bytes without a "
            "UTF-8 BOM; PowerShell 5.1 would read it as ANSI"
        )


def test_no_variable_is_followed_by_a_bare_colon_in_the_lab_script():
    """Regression for `"Service $Name: ..."` (PS 5.1 parse error)."""
    script = REPO_ROOT / "tools" / "dev_recovery_lab.ps1"
    text = script.read_text(encoding="ascii", errors="strict")
    assert '"Service ${ServiceName}: not registered."' in text
    assert "Service $ServiceName:" not in text
