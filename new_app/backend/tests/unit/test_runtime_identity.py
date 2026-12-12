"""Phase 3.1 D1 — TEST mode is an authenticated installation identity.

A flag, an environment variable, a copied marker or a marker signed by
another installation must never turn Production into TEST.  Every failure
resolves to Production, where the schema guard still requires PostgreSQL.
"""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from app.core import runtime_identity, schema_guard
from tests.unit import runtime_identity_helpers as helpers

INSTALL_ROOT = Path(runtime_identity.__file__).resolve().parents[2].parent


def _data(tmp_path: Path) -> Path:
    data = tmp_path / "data"
    (data / "config").mkdir(parents=True)
    return data


def _decide(data: Path, root: Path, **kwargs) -> runtime_identity.Decision:
    secret = kwargs.pop("secret", helpers.FIXED_SECRET)
    secret_path = kwargs.pop(
        "secret_path", data / "config" / "secrets.env"
    )
    return runtime_identity.verify_test_identity(
        data_dir=data,
        install_root=root,
        secret=secret,
        secret_path=secret_path,
        **kwargs,
    )


# ── the happy path ──────────────────────────────────────────────────────


def test_valid_signed_identity_is_accepted(tmp_path):
    data = _data(tmp_path)
    root = INSTALL_ROOT
    helpers.enable_test_identity(data, root)

    decision = _decide(data, root)

    assert decision.allowed is True
    assert decision.mode == runtime_identity.MODE_TEST


def test_flag_without_identity_is_production(tmp_path):
    data = _data(tmp_path)
    decision = runtime_identity.resolve_runtime_mode(
        requested=True,
        data_dir=data,
        install_root=INSTALL_ROOT,
        secret=helpers.FIXED_SECRET,
        secret_path=data / "config" / "secrets.env",
    )
    assert decision.mode == runtime_identity.MODE_PRODUCTION
    assert decision.allowed is False
    # No marker and no secret: either reason is a refusal, never TEST.
    assert "does not exist" in decision.reason or "cannot be read" in decision.reason


def test_no_request_is_production_even_with_a_valid_identity(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    decision = runtime_identity.resolve_runtime_mode(
        requested=False,
        data_dir=data,
        install_root=INSTALL_ROOT,
        secret=helpers.FIXED_SECRET,
        secret_path=data / "config" / "secrets.env",
    )
    assert decision.mode == runtime_identity.MODE_PRODUCTION
    assert decision.allowed is False


# ── tampering and copying ───────────────────────────────────────────────


def test_marker_signed_by_another_installation_is_rejected(tmp_path):
    """A copied marker was signed with the other install's secret."""
    data = _data(tmp_path)
    helpers.enable_test_identity(
        data, INSTALL_ROOT, secret=helpers.FIXED_SECRET,
        identity_secret=helpers.OTHER_SECRET,
    )
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert decision.mode == runtime_identity.MODE_PRODUCTION
    assert "signature" in decision.reason


def test_unsigned_marker_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    marker = data / "config" / runtime_identity.MARKER_NAME
    text = marker.read_text(encoding="utf-8")
    marker.write_text("\n".join(text.splitlines()[:-1]) + "\n", encoding="utf-8")
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "missing sig" in decision.reason


def test_marker_with_a_bad_signature_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    marker = data / "config" / runtime_identity.MARKER_NAME
    text = marker.read_text(encoding="utf-8").replace("sig=", "sig=0", 1)
    marker.write_text(text, encoding="utf-8")
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "signature" in decision.reason


def test_tampered_install_id_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    marker = data / "config" / runtime_identity.MARKER_NAME
    text = marker.read_text(encoding="utf-8").replace(helpers.INSTALL_ID, "9" * 36)
    marker.write_text(text, encoding="utf-8")
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "install_id" in decision.reason


def test_missing_marker_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.write_secret_file(data)
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "does not exist" in decision.reason


def test_wrong_data_dir_is_rejected(tmp_path):
    real = _data(tmp_path)
    other = tmp_path / "elsewhere"
    (other / "config").mkdir(parents=True)
    helpers.enable_test_identity(other, INSTALL_ROOT, secret=helpers.FIXED_SECRET)
    helpers.write_secret_file(real)
    # copy ONLY the marker; the signature was made for the other tree
    (real / "config" / runtime_identity.MARKER_NAME).write_text(
        (other / "config" / runtime_identity.MARKER_NAME).read_text("utf-8"),
        encoding="utf-8",
    )
    (real / "config" / runtime_identity.IDENTITY_NAME).write_text(
        (other / "config" / runtime_identity.IDENTITY_NAME).read_text("utf-8"),
        encoding="utf-8",
    )
    decision = _decide(real, INSTALL_ROOT)
    assert decision.allowed is False
    assert "data directory" in decision.reason or "data_dir" in decision.reason


def test_wrong_install_root_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    marker = data / "config" / runtime_identity.MARKER_NAME
    text = marker.read_text(encoding="utf-8").replace(
        f"install_root={runtime_identity.canonical_path(INSTALL_ROOT)}",
        f"install_root={runtime_identity.canonical_path(tmp_path)}",
    )
    marker.write_text(text, encoding="utf-8")
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "install_root" in decision.reason


def test_install_txt_that_disagrees_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    identity = data / "config" / runtime_identity.IDENTITY_NAME
    identity.write_text(
        identity.read_text(encoding="utf-8").replace(
            helpers.INSTALL_ID, "8" * 36
        ),
        encoding="utf-8",
    )
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "disagree" in decision.reason


def test_install_txt_with_a_production_mode_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    identity = data / "config" / runtime_identity.IDENTITY_NAME
    identity.write_text(
        identity.read_text(encoding="utf-8").replace("mode=TEST", "mode=PRODUCTION"),
        encoding="utf-8",
    )
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "not 'TEST'" in decision.reason


def test_missing_identity_file_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    (data / "config" / runtime_identity.IDENTITY_NAME).unlink()
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "identity" in decision.reason


# ── the secret ──────────────────────────────────────────────────────────


def test_missing_secret_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    decision = _decide(data, INSTALL_ROOT, secret="")
    assert decision.allowed is False
    assert "APP_SECRET_KEY" in decision.reason


def test_unreadable_secret_acl_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)

    def broken(_path):
        raise OSError("the security descriptor cannot be read")

    decision = _decide(data, INSTALL_ROOT, acl_reader=broken)
    assert decision.allowed is False
    assert "cannot be read" in decision.reason


def test_insecure_secret_acl_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)

    def inherited(_path):
        return "D:AI(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;ID;0x1200a9;;;BU)"

    decision = _decide(data, INSTALL_ROOT, acl_reader=inherited)
    assert decision.allowed is False
    assert "not protected" in decision.reason

    def world_readable(_path):
        return "D:PAI(A;OICI;FA;;;SY)(A;;0x1200a9;;;BU)"

    decision = _decide(data, INSTALL_ROOT, acl_reader=world_readable)
    assert decision.allowed is False
    assert "not private" in decision.reason


# ── protected Windows paths, resolved without the environment ───────────


def test_program_data_path_is_rejected(tmp_path):
    roots = runtime_identity.windows_protected_roots()
    program_data = Path(roots[0])
    data = program_data / "KlickPOSIdentityProbe" / "data"
    decision = _decide(data, INSTALL_ROOT, secret=helpers.FIXED_SECRET)
    assert decision.allowed is False
    assert "production installation" in decision.reason


def test_program_files_path_is_rejected(tmp_path):
    roots = runtime_identity.windows_protected_roots()
    program_files = Path(roots[1])
    data = program_files / "KlickPOSIdentityProbe" / "data"
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "production installation" in decision.reason


def test_windows_path_is_rejected(tmp_path):
    roots = runtime_identity.windows_protected_roots()
    windows = Path(roots[3])
    data = windows / "KlickPOSIdentityProbe" / "data"
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "production installation" in decision.reason


def test_environment_tampering_cannot_hide_a_system_path(tmp_path, monkeypatch):
    """Clearing or repointing ProgramData/ProgramFiles changes nothing."""
    roots = runtime_identity.windows_protected_roots()
    assert roots, "the Windows known folders must resolve on this machine"
    before = roots
    for name in ("ProgramData", "ProgramFiles", "ProgramFiles(x86)", "SystemRoot",
                 "windir", "SystemDrive"):
        monkeypatch.setenv(name, str(tmp_path))
    monkeypatch.setenv("ProgramData", str(tmp_path))
    assert runtime_identity.windows_protected_roots() == before
    probe = Path(before[0]) / "KlickPOSIdentityProbe" / "data"
    assert runtime_identity.is_protected_path(probe) is True
    assert runtime_identity.is_protected_path(tmp_path / "data") is False


def test_unresolvable_system_folders_fail_closed(tmp_path, monkeypatch):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    monkeypatch.setattr(runtime_identity, "windows_protected_roots", lambda: ())
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False
    assert "could not be resolved" in decision.reason


def test_junction_to_a_protected_path_is_judged_by_its_target(tmp_path):
    target = Path(runtime_identity.windows_protected_roots()[0])
    link = tmp_path / "link"
    created = os.system(f'cmd /c mklink /J "{link}" "{target}" >nul 2>&1')
    if created != 0:  # pragma: no cover - needs junction support
        pytest.skip("junctions are not available to this account")
    try:
        assert runtime_identity.canonical_path(link) == runtime_identity.canonical_path(
            target
        )
        assert runtime_identity.is_protected_path(link) is True
    finally:
        os.system(f'cmd /c rmdir "{link}" >nul 2>&1')


# ── malformed encodings and duplicate fields ────────────────────────────


@pytest.mark.parametrize(
    "text",
    [
        "mode=TEST\ndata_dir=x\n",                       # missing fields
        "mode=TEST\nmode=TEST\n",                        # duplicate key
        "mode=TEST\ndata_dir=x\nbogus=1\n",              # unknown key
        "mode=TEST\ndata_dir\n",                         # no '='
        "mode=TEST\x00\n",                               # NUL byte
    ],
)
def test_malformed_identity_is_rejected(text):
    fields, problem = runtime_identity.parse_identity(text)
    assert fields is None
    assert problem


def test_non_utf8_marker_is_rejected(tmp_path):
    data = _data(tmp_path)
    helpers.enable_test_identity(data, INSTALL_ROOT)
    (data / "config" / runtime_identity.MARKER_NAME).write_bytes(b"\xff\xfe\x00bin")
    decision = _decide(data, INSTALL_ROOT)
    assert decision.allowed is False


def test_canonical_encoding_is_unambiguous():
    first = {"mode": "TEST", "data_dir": "a=b", "install_root": "c", "install_id": "i",
             "version": "v", "seq": "1"}
    second = dict(first)
    second["data_dir"] = "a"
    second["install_root"] = "b\nc"
    assert runtime_identity.canonical_bytes(first) != runtime_identity.canonical_bytes(
        second
    )
    assert runtime_identity.sign(helpers.FIXED_SECRET, first) == (
        runtime_identity.sign(helpers.FIXED_SECRET, dict(reversed(list(first.items()))))
    )


# ── after any failure, production policy still applies ──────────────────


def test_production_guard_still_refuses_sqlite_after_a_failed_identity(tmp_path):
    data = _data(tmp_path)
    decision = runtime_identity.resolve_runtime_mode(
        requested=True,
        data_dir=data,
        install_root=INSTALL_ROOT,
        secret=helpers.FIXED_SECRET,
        secret_path=data / "config" / "secrets.env",
    )
    assert decision.mode == "production"
    guard = schema_guard.check_schema(
        "sqlite:///:memory:",
        mode=decision.mode,
        connect=lambda *_a, **_k: pytest.fail("must not connect"),
    )
    assert guard.ok is False
    assert guard.code == schema_guard.CODE_UNSUPPORTED_BACKEND
