"""Phase 3D — the REHEARSAL mode marker must never weaken a real install.

The marker alone is not proof.  ``_install_mode`` accepts REHEARSAL only when
the marker, the independent installer identity record and the isolated paths
all agree; every other case keeps the Production ACL hardening.
"""

from __future__ import annotations

from pathlib import Path

import pytest

import run_production


def _tree(tmp_path: Path, *, marker: str | None, identity: str | None):
    root = tmp_path / "R5Isolation"
    data = root / "data"
    app = root / "app"
    (data / "config").mkdir(parents=True)
    app.mkdir(parents=True)
    if identity is not None:
        (app / "install.txt").write_text(identity, encoding="utf-8")
    if marker is not None:
        (data / "config" / "install_mode.txt").write_text(marker, encoding="utf-8")
    return data, app


def _valid_marker(data: Path, app: Path) -> str:
    return (
        "mode=REHEARSAL\n"
        f"data_dir={data}\n"
        f"install_root={app}\n"
        "written=2026-12-11 15:00:00\n"
    )


def _identity() -> str:
    return "seq=1\ndatabase=supermarket_pro\nmode=REHEARSAL\nversion=1.0.1\n"


def test_verified_rehearsal_tree_is_accepted(tmp_path):
    data, app = _tree(
        tmp_path, marker=None, identity=_identity()
    )
    (data / "config" / "install_mode.txt").write_text(
        _valid_marker(data, app), encoding="utf-8"
    )
    mode, reason = run_production._install_mode(data, app_root=app)
    assert mode == "REHEARSAL"
    assert "verified" in reason


def test_marker_copied_into_another_data_root_is_refused(tmp_path):
    """A REHEARSAL marker that names other paths must not weaken this tree."""
    data, app = _tree(tmp_path, marker=None, identity=_identity())
    other_data = tmp_path / "Elsewhere" / "data"
    other_app = tmp_path / "Elsewhere" / "app"
    (data / "config" / "install_mode.txt").write_text(
        _valid_marker(other_data, other_app), encoding="utf-8"
    )
    mode, reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"
    assert "data_dir" in reason


def test_marker_without_identity_record_is_refused(tmp_path):
    data, app = _tree(tmp_path, marker=None, identity=None)
    (data / "config" / "install_mode.txt").write_text(
        _valid_marker(data, app), encoding="utf-8"
    )
    mode, reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"
    assert "install.txt" in reason


def test_marker_against_a_production_identity_is_refused(tmp_path):
    data, app = _tree(
        tmp_path,
        marker=None,
        identity="seq=1\ndatabase=supermarket_pro\nmode=PRODUCTION\n",
    )
    (data / "config" / "install_mode.txt").write_text(
        _valid_marker(data, app), encoding="utf-8"
    )
    mode, _reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"


def test_marker_without_paths_is_refused(tmp_path):
    """The earlier bare-word marker does not prove isolation."""
    data, app = _tree(tmp_path, marker="REHEARSAL\n", identity=_identity())
    mode, _reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"


def test_marker_pointing_at_a_real_install_path_is_refused(tmp_path, monkeypatch):
    """Uses the REAL Program Files, and proves the environment cannot move it."""
    from app.core import runtime_identity

    # The real resolver must classify a real system folder as protected, and
    # repointing the environment variable must change nothing (Phase 3.1 D1).
    program_files = Path(runtime_identity.windows_protected_roots()[1])
    monkeypatch.setenv("ProgramFiles", str(tmp_path))
    assert runtime_identity.is_protected_path(
        program_files / "KlickPOSMarkerProbe" / "data"
    ) is True

    # The ACL decision refuses a tree the resolver reports as protected.
    data, app = _tree(tmp_path, marker=None, identity=_identity())
    (data / "config" / "install_mode.txt").write_text(
        _valid_marker(data, app), encoding="utf-8"
    )
    monkeypatch.setattr(runtime_identity, "is_protected_path", lambda _p: True)
    mode, reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"
    assert "real installation path" in reason


def test_no_marker_means_production(tmp_path):
    data, app = _tree(tmp_path, marker=None, identity=_identity())
    mode, reason = run_production._install_mode(data, app_root=app)
    assert mode == "PRODUCTION"
    assert "no mode marker" in reason


def test_existing_production_install_without_marker_keeps_hardening(tmp_path):
    data, app = _tree(
        tmp_path,
        marker=None,
        identity="seq=1\ndatabase=supermarket_pro\nmode=PRODUCTION\n",
    )
    assert run_production._install_mode(data, app_root=app)[0] == "PRODUCTION"


def test_unreadable_marker_means_production(tmp_path):
    data, app = _tree(tmp_path, marker="mode=REHEARSAL\n", identity=_identity())
    # a marker whose paths are empty/unusable is not proof
    (data / "config" / "install_mode.txt").write_text(
        "mode=REHEARSAL\ndata_dir=\ninstall_root=\n", encoding="utf-8"
    )
    assert run_production._install_mode(data, app_root=app)[0] == "PRODUCTION"


def test_rehearsal_mode_is_the_only_skip_of_the_acl_contract():
    source = Path(run_production.__file__).read_text(encoding="utf-8")
    body = source[source.index("install_mode, install_mode_reason"):]
    body = body[: body.index("phases.mark(\"acl\")\n")]
    assert 'if install_mode == "REHEARSAL":' in body
    assert body.index('if install_mode == "REHEARSAL":') < body.index(
        "_harden_config_acls(data_dir)"
    )


def test_installer_writes_mode_and_both_paths():
    setup = Path(
        run_production.BACKEND_ROOT.parent.parent / "installer" / "setup.iss"
    ).read_text(encoding="utf-8", errors="replace")
    block = setup[setup.index("procedure RehearsalResetConfigAcls;") :]
    block = block[: block.index("procedure RehearsalServiceRegister;")]
    assert "install_mode.txt" in block
    assert "mode={#ModeTag}" in block
    assert "data_dir=" in block and "install_root=" in block
    # Production still hardens, unchanged
    assert "HardenConfigAcls(VenvPy, BackendDir);" in setup
