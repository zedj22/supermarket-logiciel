"""Render startup-check diagnostics: a failure names its cause, never its secret.

The deploy log used to print only the class of the error the checker itself
raises (``SigningKeyError``), so a missing mount, an unreadable file and a
corrupt secret were indistinguishable. These tests pin the diagnostic added for
that:

* the caught exception chain — each link's class and sanitized message — is
  printed, so the real fault is visible;
* one ``[DIAG]`` line reports each configured file's name, existence,
  readability, kind, mode and size, and nothing else;
* no seed, AES key, digests or file content can appear, even when a message
  interpolates something secret-shaped, and messages from third-party SDKs are
  replaced by their class name;
* validation and fail-closed behaviour are unchanged (exit status 1, summary
  line, and a passing run prints no diagnostic at all).

Every keypair here is throwaway material created inside the test.
"""

from __future__ import annotations

import base64
import importlib.util
import json
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HERE = Path(__file__).resolve().parents[1]
SCRIPT = HERE / "scripts" / "render_startup_check.py"

SIGNING_NAME = "LICENSE_API_SIGNING_SECRET"
ENC_NAME = "LICENSE_API_CODE_ENC_SECRET"
KEY_ID = "prod-test-signing"
#: Content that must never be echoed by a diagnostic.
MARKER = "MARKER-DO-NOT-LOG-9f3c1a"

_MANAGED_ENV = (
    "LICENSE_API_ENV",
    "LICENSE_API_FIREBASE_PROJECT_ID",
    "LICENSE_API_SECRET_SOURCE",
    "LICENSE_API_SECRET_DIR",
    "LICENSE_API_SIGNING_SECRET",
    "LICENSE_API_CODE_ENC_SECRET",
    "LICENSE_API_VERIFICATION_KEYS_FILE",
    "LICENSE_API_REQUIRE_APP_CHECK",
    "LICENSE_API_REQUIRE_STAGING_KEYS",
    "LICENSE_API_REQUIRE_SIGNING_KEY_MATCH",
    "LICENSE_API_DEV_SIGNING_SEED_B64",
    "LICENSE_API_DEV_SIGNING_KEY_ID",
    "LICENSE_API_DEV_CODE_ENC_KEY_B64",
    "LICENSE_API_DEV_AUTH_UID",
)


def _startup_check():
    """The Render startup script, loaded by path (it is not a package module)."""
    spec = importlib.util.spec_from_file_location("render_startup_check_diag", SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _b64(material: bytes) -> str:
    return base64.b64encode(material).decode("ascii")


def _configure(
    monkeypatch,
    tmp_path: Path,
    *,
    signing_text: str | None = None,
    enc_text: str | None = None,
) -> dict[str, object]:
    """A production-shaped file-source configuration; returns its file paths."""
    seed = bytes(range(32))
    public = (
        Ed25519PrivateKey.from_private_bytes(seed)
        .public_key()
        .public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )
    )

    secret_dir = tmp_path / "secrets"
    secret_dir.mkdir(exist_ok=True)
    signing = secret_dir / SIGNING_NAME
    signing.write_text(
        signing_text
        if signing_text is not None
        else json.dumps({"key_id": KEY_ID, "seed_b64": _b64(seed)}),
        encoding="utf-8",
    )
    (secret_dir / ENC_NAME).write_text(
        enc_text if enc_text is not None else _b64(bytes(range(32))), encoding="utf-8"
    )
    keys_file = tmp_path / "verification_keys.json"
    keys_file.write_text(json.dumps({KEY_ID: _b64(public)}), encoding="utf-8")

    for name in _MANAGED_ENV:
        monkeypatch.delenv(name, raising=False)
    for name, value in {
        "LICENSE_API_ENV": "production",
        "LICENSE_API_FIREBASE_PROJECT_ID": "demo-production",
        "LICENSE_API_SECRET_SOURCE": "file",
        "LICENSE_API_SECRET_DIR": str(secret_dir),
        "LICENSE_API_SIGNING_SECRET": SIGNING_NAME,
        "LICENSE_API_CODE_ENC_SECRET": ENC_NAME,
        "LICENSE_API_VERIFICATION_KEYS_FILE": str(keys_file),
    }.items():
        monkeypatch.setenv(name, value)
    return {
        "seed": seed,
        "seed_b64": _b64(seed),
        "signing": signing,
        "secret_dir": secret_dir,
        "keys_file": keys_file,
    }


def _run(capsys) -> tuple[int, str]:
    status = _startup_check().main()
    captured = capsys.readouterr()
    return status, captured.out + captured.err


# --------------------------------------------------------------------------- #
# The chain of the exception that actually failed
# --------------------------------------------------------------------------- #


def test_a_missing_secret_file_reports_the_chained_cause(monkeypatch, tmp_path, capsys):
    material = _configure(monkeypatch, tmp_path)
    Path(material["signing"]).unlink()

    status, output = _run(capsys)

    # Fail-closed behaviour is unchanged.
    assert status == 1
    assert "refusing to start" in output
    # The cause is no longer hidden behind the class the checker raises.
    assert (
        "[FAIL] signing seed loads - SigningKeyError: "
        "the configured secret file is missing" in output
    )
    assert "FileNotFoundError" in output
    assert f"signing_secret={SIGNING_NAME} exists=False" in output
    # Nothing from the secret's content is echoed.
    assert str(material["seed_b64"]) not in output
    assert bytes(material["seed"]).hex() not in output


def test_a_malformed_secret_file_reports_the_parser_and_file_size(
    monkeypatch, tmp_path, capsys
):
    # Invalid JSON that carries a marker: the marker must not reach the log.
    _configure(
        monkeypatch,
        tmp_path,
        signing_text='{"key_id": "' + KEY_ID + '", "seed_b64": "' + MARKER,
    )

    status, output = _run(capsys)

    assert status == 1
    assert "the signing secret is not valid JSON" in output
    assert "JSONDecodeError" in output
    assert MARKER not in output
    assert f"signing_secret={SIGNING_NAME} exists=True readable=True" in output
    assert "size=" in output


def test_a_bad_activation_code_key_reports_its_own_cause(monkeypatch, tmp_path, capsys):
    # Valid base64 of 16 bytes: parses, then fails the 32-byte requirement.
    short_key = _b64(bytes(range(16)))
    _configure(monkeypatch, tmp_path, enc_text=short_key)

    status, output = _run(capsys)

    assert status == 1
    assert (
        "[FAIL] activation-code key - SigningKeyError: "
        "the activation-code encryption key must be exactly 32 bytes" in output
    )
    assert short_key not in output
    assert f"code_encryption_secret={ENC_NAME} exists=True" in output


def test_the_startup_guard_failure_names_the_environment_error(
    monkeypatch, tmp_path, capsys
):
    _configure(monkeypatch, tmp_path)
    monkeypatch.setenv("LICENSE_API_REQUIRE_APP_CHECK", "maybe")

    status, output = _run(capsys)

    assert status == 1
    assert (
        "[FAIL] startup guards - ValueError: expected a boolean flag, got 'maybe'"
        in output
    )


def test_a_passing_run_prints_no_diagnostic(monkeypatch, tmp_path, capsys):
    _configure(monkeypatch, tmp_path)

    status, output = _run(capsys)

    assert status == 0
    assert "[DIAG]" not in output
    assert f"[PASS] signing seed loads - key_id={KEY_ID}" in output
    assert "configuration is complete" in output


# --------------------------------------------------------------------------- #
# Redaction (unit level)
# --------------------------------------------------------------------------- #


def test_a_secret_shaped_run_never_reaches_a_diagnostic_line():
    module = _startup_check()
    seed_b64 = _b64(bytes(range(32)))

    described = module._describe_exception(ValueError(f"failed for {seed_b64}"))

    assert seed_b64 not in described
    assert "<redacted>" in described
    assert described.startswith("ValueError: failed for")


def test_a_long_hex_digest_is_redacted():
    module = _startup_check()
    digest = "d6f57fe0d4dd2b2a" * 4

    assert digest not in module._redact(f"material {digest}")


def test_third_party_exception_messages_are_suppressed():
    module = _startup_check()
    provider_error = type(
        "RefreshError", (Exception,), {"__module__": "google.auth.exceptions"}
    )("token for secret " + MARKER)

    assert module._describe_exception(provider_error) == "RefreshError"


def test_the_chain_is_bounded_and_cycle_safe():
    module = _startup_check()
    first = ValueError("a")
    second = ValueError("b")
    first.__context__ = second
    second.__context__ = first

    described = module._describe_exception(first)

    assert described == "ValueError: a <- ValueError: b"


def test_readability_is_probed_without_opening_the_file(monkeypatch, tmp_path):
    module = _startup_check()
    path = tmp_path / SIGNING_NAME
    path.write_text("x" * 5, encoding="utf-8")
    monkeypatch.setattr(module.os, "access", lambda *args, **kwargs: False)

    described = module._describe_file(path, label="signing_secret")

    assert "exists=True" in described
    assert "readable=False" in described
    assert "kind=file" in described
    assert "size=5" in described
