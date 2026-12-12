"""Behavioural tests for the payload gates added in Phase C.

Two groups:

* ``TestFlutterBundleProvenance`` runs the real
  ``installer/flutter_bundle_provenance.ps1`` against a synthetic repository:
  record, verify, stale source, tampered exe, missing provenance.
* ``TestGateWiring`` asserts that the release scripts actually call the
  gates, so the checks cannot be dropped by an edit without a test failure.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from app.core.config import BACKEND_ROOT

INSTALLER = Path(BACKEND_ROOT).parents[1] / "installer"
PROVENANCE_SCRIPT = INSTALLER / "flutter_bundle_provenance.ps1"

POWERSHELL = shutil.which("powershell") or shutil.which("powershell.exe")
requires_ps = pytest.mark.skipif(
    POWERSHELL is None, reason="Windows PowerShell not available"
)


def _fake_repo(tmp_path: Path) -> Path:
    """A repository shape the provenance script understands."""
    app = tmp_path / "new_app"
    (app / "lib").mkdir(parents=True)
    (app / "lib" / "main.dart").write_text("void main() {}\n", encoding="utf-8")
    (app / "pubspec.yaml").write_text("name: fake\n", encoding="utf-8")
    release = app / "build" / "windows" / "x64" / "runner" / "Release"
    (release / "data" / "flutter_assets").mkdir(parents=True)
    for rel in (
        "supermarket_pos.exe",
        "flutter_windows.dll",
        "data/icudtl.dat",
        "data/flutter_assets/AssetManifest.bin",
    ):
        (release / rel).write_bytes(rel.encode("utf-8") * 10)
    return tmp_path


def _run(mode: str, repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            POWERSHELL,
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(PROVENANCE_SCRIPT),
            "-Mode",
            mode,
            "-RepoRoot",
            str(repo),
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )


@requires_ps
class TestFlutterBundleProvenance:
    def test_record_writes_provenance(self, tmp_path):
        repo = _fake_repo(tmp_path)
        result = _run("Record", repo)
        assert result.returncode == 0, result.stdout + result.stderr
        assert "BUNDLE_RECORDED" in result.stdout
        record = json.loads(
            (repo / "new_app" / "build" / "flutter_bundle_provenance.json").read_text(
                encoding="utf-8-sig"
            )
        )
        assert record["format"] == "klickpos/flutter-bundle-provenance"
        assert record["source_digest"]
        assert record["exe_sha256"]
        assert record["source_file_count"] >= 2

    def test_fresh_bundle_verifies(self, tmp_path):
        repo = _fake_repo(tmp_path)
        assert _run("Record", repo).returncode == 0
        result = _run("Verify", repo)
        assert result.returncode == 0, result.stdout + result.stderr
        assert "BUNDLE_VERIFIED" in result.stdout

    def test_missing_provenance_is_refused(self, tmp_path):
        repo = _fake_repo(tmp_path)
        result = _run("Verify", repo)
        assert result.returncode == 1
        assert "BUNDLE_FAILED" in result.stdout
        assert "no provenance file" in result.stdout

    def test_stale_bundle_is_refused(self, tmp_path):
        repo = _fake_repo(tmp_path)
        assert _run("Record", repo).returncode == 0
        # a source edit after the build makes the bundle stale
        (repo / "new_app" / "lib" / "main.dart").write_text(
            "void main() { print('changed'); }\n", encoding="utf-8"
        )
        result = _run("Verify", repo)
        assert result.returncode == 1
        assert "STALE" in result.stdout

    def test_replaced_exe_is_refused(self, tmp_path):
        repo = _fake_repo(tmp_path)
        assert _run("Record", repo).returncode == 0
        exe = (
            repo
            / "new_app"
            / "build"
            / "windows"
            / "x64"
            / "runner"
            / "Release"
            / "supermarket_pos.exe"
        )
        exe.write_bytes(b"a different executable")
        result = _run("Verify", repo)
        assert result.returncode == 1
        assert "does not match its provenance" in result.stdout

    def test_incomplete_bundle_is_refused(self, tmp_path):
        repo = _fake_repo(tmp_path)
        (
            repo
            / "new_app"
            / "build"
            / "windows"
            / "x64"
            / "runner"
            / "Release"
            / "flutter_windows.dll"
        ).unlink()
        result = _run("Record", repo)
        assert result.returncode == 1
        assert "incomplete" in result.stdout


class TestGateWiring:
    def test_build_flutter_records_provenance(self):
        text = (INSTALLER / "build_flutter.ps1").read_text(encoding="utf-8")
        assert "flutter_bundle_provenance.ps1" in text
        assert "-Mode Record" in text

    def test_stage_payload_verifies_provenance(self):
        text = (INSTALLER / "stage_payload.ps1").read_text(encoding="utf-8")
        assert "flutter_bundle_provenance.ps1" in text
        assert "-Mode Verify" in text
        # the check must run before the tree is copied
        assert text.index("-Mode Verify") < text.index("copying Flutter Release")

    def test_build_release_verifies_even_when_flutter_is_skipped(self):
        text = (INSTALLER / "build_release.ps1").read_text(encoding="utf-8")
        assert "-Mode', 'Verify'" in text or "-Mode Verify" in text
        assert text.index("Verify") > text.index("SkipFlutter")

    def test_verify_payload_checks_the_migration_chain(self):
        text = (INSTALLER / "verify_payload.ps1").read_text(encoding="utf-8")
        assert "verify_migration_chain.py" in text
        assert "backend/migrations/versions" in text
        # a failed chain check is a violation, never a warning
        assert "Alembic chain check failed" in text
