"""Fail-closed configuration check for the combined Render container.

Runs from `deploy/render/entrypoint.sh` **before** uvicorn or Next start, so a
deployment missing any required piece crashes instead of coming up and
answering ``503`` on every issuance:

* the staging verification keys file (when ``LICENSE_API_REQUIRE_STAGING_KEYS``
  is on) — present, valid, publishing the configured staging key id;
* the Ed25519 signing seed — readable through the configured provider, and
  matching the published key when ``LICENSE_API_REQUIRE_SIGNING_KEY_MATCH`` is
  on. The AES key and the signing seed are fetched lazily by the running
  service, so without this check a missing mount would only surface on the
  first request;
* in production (and only there — the staging flags below are not used as a
  workaround), the loaded signing key is published in the configured
  verification-keys file and its derived public half matches the published
  one, so a wrong seed or a stale keys file fails the deploy instead of
  producing ``503 signing_key_not_published`` on the first issuance;
* the activation-code AES-256-GCM key — readable and exactly 32 bytes (proven
  by a seal/open round trip of a throwaway probe string).

Every check uses the same code the service uses (`service.container`,
`service.staging_keys`, `service.signing_key_match`), so this script cannot
drift from the runtime. Nothing secret is printed: a line names the check, the
key *id* and the verified shape; never a seed, a key byte or a secret value.

A failing check reports the exception chain it caught — each link's class and a
sanitized message (`SigningKeyError: the configured secret file is missing <-
FileNotFoundError: No such file or directory (/etc/secrets/...)`) — plus one
`[DIAG]` line with the configured file's *name*, existence, readability, mode
and size. Secret material never appears: messages from third-party SDKs are
suppressed (class name only), base64/hex-shaped runs are redacted and the
probe reads metadata only, never a file's contents.
Exit code 0 means "safe to start"; anything else means "refuse to start".

This file is only referenced by the Render image. The Cloud Run images and the
service's own import path are unchanged.
"""

from __future__ import annotations

import hmac
import os
import re
import stat
import sys
from pathlib import Path

SERVICE_ROOT = Path(__file__).resolve().parents[1]
if str(SERVICE_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVICE_ROOT))

_PASS = "PASS"
_FAIL = "FAIL"
_WARN = "WARN"
_DIAG = "DIAG"

#: Longest sanitized message kept from one exception.
_MAX_MESSAGE_CHARS = 240
#: How many links of the ``__cause__``/``__context__`` chain are printed.
_MAX_CHAIN_LINKS = 4
#: A run this long that is pure base64/hex alphabet is key material: a 32-byte
#: seed is 44 base64 characters, a 32-byte AES key is 44 and a SHA-256 digest
#: is 64 hex characters. Paths and secret/flag names stay well under it and
#: contain ``/``, ``_`` or ``.``, which break the run.
_SECRET_SHAPED_RUN = re.compile(r"[A-Za-z0-9+=]{32,}")
_REDACTED = "<redacted>"

#: Exceptions raised by these packages are printed as a class name only: their
#: messages may carry request detail, and the class plus the file state is
#: enough to act on.
_UNTRUSTED_MESSAGE_MODULES = frozenset(
    {"google", "firebase_admin", "grpc", "cryptography"}
)


def _report(status: str, label: str, detail: str = "") -> None:
    line = f"[{status}] {label}"
    if detail:
        line = f"{line} - {detail}"
    print(line, file=sys.stderr if status == _FAIL else sys.stdout, flush=True)


def _redact(text: str) -> str:
    """One line, secret-shaped runs removed, bounded length.

    The exception messages printed by this script are written by the service,
    so this is defence in depth rather than the only barrier: even a message
    that interpolated a value would not put a base64 seed, an AES key or a hex
    digest into the deploy log.
    """
    collapsed = " ".join(str(text).split())
    collapsed = _SECRET_SHAPED_RUN.sub(_REDACTED, collapsed)
    if len(collapsed) > _MAX_MESSAGE_CHARS:
        collapsed = collapsed[: _MAX_MESSAGE_CHARS - 3].rstrip() + "..."
    return collapsed


def _safe_message(exc: BaseException) -> str:
    """A loggable message for one exception, or "" when it is not trusted."""
    module = (type(exc).__module__ or "").split(".")[0]
    if module in _UNTRUSTED_MESSAGE_MODULES:
        return ""
    if isinstance(exc, OSError):
        # ``strerror`` is one of the platform's fixed strings; ``filename`` is
        # the path the OS rejected, never file content.
        detail = exc.strerror or ""
        if exc.filename:
            detail = f"{detail} ({exc.filename})"
        return _redact(detail).strip()
    return _redact(str(exc)).strip()


def _describe_exception(exc: BaseException) -> str:
    """``Class: message <- Cause: message`` for the caught failure.

    The old output printed only the class of the error this script raises
    (``SigningKeyError``) for every possible fault, which is why a missing
    mount, an unreadable file and a bad secret all looked identical. The chain
    is what distinguishes them; it is walked at most ``_MAX_CHAIN_LINKS`` deep
    and cannot loop on a self-referential ``__context__``.
    """
    parts: list[str] = []
    seen: set[int] = set()
    current: BaseException | None = exc
    while (
        current is not None
        and id(current) not in seen
        and len(parts) < _MAX_CHAIN_LINKS
    ):
        seen.add(id(current))
        message = _safe_message(current)
        name = type(current).__name__
        parts.append(f"{name}: {message}" if message else name)
        current = current.__cause__ or current.__context__
    return " <- ".join(parts)


def _describe_file(path: Path, *, label: str) -> str:
    """Metadata for one configured file: never its contents.

    ``os.access`` answers for the real uid, which is the identity the checker
    runs as inside the container, so a group-only grant shows up here exactly
    as the service will see it.
    """
    try:
        info = path.lstat()
    except FileNotFoundError:
        return f"{label}={path.name} exists=False"
    except OSError as exc:
        return f"{label}={path.name} exists=unknown ({type(exc).__name__})"
    if stat.S_ISLNK(info.st_mode):
        kind = "symlink"
    elif stat.S_ISREG(info.st_mode):
        kind = "file"
    else:
        kind = "other"
    try:
        readable = os.access(path, os.R_OK)
    except OSError:  # pragma: no cover - access() rarely raises
        readable = False
    return (
        f"{label}={path.name} exists=True readable={readable} kind={kind} "
        f"mode={stat.S_IMODE(info.st_mode):04o} size={info.st_size}"
    )


def _file_state(settings) -> str:
    """The configured files as the process sees them, for one ``[DIAG]`` line.

    Reports names, existence, readability and safe metadata only — a secret
    file's bytes are never opened here. Diagnostics must never replace the
    real failure with their own traceback, so everything is inside one guard.
    """
    try:
        entries: list[str] = []
        directory = settings.secret_dir_path
        if directory is not None:
            entries.append(f"secret_dir={directory}")
            for label, name in (
                ("signing_secret", settings.signing_secret_name),
                ("code_encryption_secret", settings.code_encryption_secret_name),
            ):
                if name:
                    entries.append(_describe_file(directory / name, label=label))
        entries.append(
            _describe_file(settings.verification_keys_path, label="verification_keys")
        )
        return " ".join(entries)
    except Exception as exc:  # noqa: BLE001 - diagnostics are best effort
        return f"unavailable ({type(exc).__name__})"


def _production_signing_key(settings) -> str:
    """Prove the issuer's signing key is published, with a matching public half.

    Production has no staging flags to lean on, so this is the only startup
    proof that the seed the issuer will sign with belongs to a key id the
    shipped customer package actually trusts. Both halves are read through the
    existing loaders (``load_configured_signing_key`` honours the configured
    secret provider, ``load_verification_keys`` is the contract's own parser and
    length validator), and the comparison is constant time. Nothing here is
    re-implemented and no message carries a seed, a key byte or file content —
    only the key id and the path.
    """
    from app.licensing.verification_keys import (
        ED25519_PUBLIC_KEY_BYTES,
        VerificationKeysError,
        load_verification_keys,
    )

    from service.container import load_configured_signing_key
    from service.errors import SigningKeyError

    signing = load_configured_signing_key(settings)
    path = settings.verification_keys_path

    try:
        present = path.is_file()
    except OSError:  # pragma: no cover - unreadable parent directory
        present = False
    if not present:
        raise SigningKeyError(
            f"the verification keys file {path} is missing: set "
            "LICENSE_API_VERIFICATION_KEYS_FILE to the packaged public keys"
        )

    try:
        published = load_verification_keys(path)
    except VerificationKeysError as exc:
        raise SigningKeyError(
            f"the verification keys file {path} is not a usable public key "
            f"file ({exc})"
        ) from exc
    except OSError as exc:  # pragma: no cover - permission problems
        raise SigningKeyError(
            f"the verification keys file {path} could not be read"
        ) from exc

    if not published:
        raise SigningKeyError(
            f"the verification keys file {path} ships no key ids, so the "
            f"signing key {signing.key_id!r} could never be accepted by the "
            "customer application"
        )
    if signing.key_id not in published:
        raise SigningKeyError(
            f"the verification keys file {path} does not publish the signing "
            f"key id {signing.key_id!r}: every code signed with it would be "
            "rejected by the customer application"
        )

    key = published[signing.key_id]
    if (
        len(key) != ED25519_PUBLIC_KEY_BYTES
        or len(signing.public) != len(key)
        or not hmac.compare_digest(signing.public, key)
    ):
        raise SigningKeyError(
            "the public key derived from the configured signing seed does not "
            f"match the public key published for key id {signing.key_id!r}: "
            "codes signed with this seed could never be activated"
        )
    return f"key_id={signing.key_id}"


def main() -> int:
    try:
        # Importing the `service` package runs `create_app` (service/__init__.py
        # imports service.api), so the staging guards execute here as well — a
        # broken configuration raises at import, which is the fail-closed path
        # a uvicorn start would take.
        from service.settings import load_settings

        settings = load_settings()
    except Exception as exc:  # noqa: BLE001 - classify, never echo values
        _report(_FAIL, "startup guards", _describe_exception(exc))
        return 1
    _report(_PASS, "settings and startup guards", f"env={settings.env}")

    from service.container import load_code_cipher, load_configured_signing_key
    from service.errors import SigningKeyError
    from service.signing_key_match import ensure_signing_key_matches
    from service.staging_keys import ensure_staging_keys

    failures = 0
    reported_state: str | None = None

    def run(label: str, func) -> None:
        nonlocal failures, reported_state
        try:
            detail = func()
        except Exception as exc:  # noqa: BLE001 - classify, never echo values
            # The exception *class* alone hid the cause (every fault surfaced
            # as ``SigningKeyError``). _describe_exception adds the sanitized
            # messages and the chained cause; _file_state adds the configured
            # file's existence/readability/metadata, printed once because
            # several checks share the same files. Neither can print a seed,
            # a key byte or file content.
            _report(_FAIL, label, _describe_exception(exc))
            state = _file_state(settings)
            if state != reported_state:
                print(f"[{_DIAG}] {state}", file=sys.stderr, flush=True)
                reported_state = state
            failures += 1
            return
        _report(_PASS, label, detail or "")

    if settings.require_staging_keys:
        run(
            "staging verification keys",
            lambda: f"{len(ensure_staging_keys(settings))} key id(s)",
        )
    else:
        _report(_WARN, "staging verification keys", "LICENSE_API_REQUIRE_STAGING_KEYS is off")

    if settings.require_signing_key_match:
        run(
            "signing seed matches the published key",
            lambda: f"key_id={ensure_signing_key_matches(settings)}",
        )
    else:
        run(
            "signing seed loads",
            lambda: f"key_id={load_configured_signing_key(settings).key_id}",
        )

    # Production (a staging deployment sets LICENSE_API_REQUIRE_STAGING_KEYS and
    # keeps its own guards instead). A missing keys mount, an unpublished key id
    # or a seed that belongs to another keypair all fail the deploy here rather
    # than on the first issuance.
    if settings.is_production and not settings.require_staging_keys:
        run(
            "production signing key is published",
            lambda: _production_signing_key(settings),
        )

    def _code_key() -> str:
        cipher = load_code_cipher(settings)
        probe = "SMP1.STARTUP.PROBE"
        sealed = cipher.seal(license_id="startup-check", code=probe)
        if cipher.open(license_id="startup-check", envelope=sealed) != probe:
            raise SigningKeyError(
                "the activation-code key failed its seal/open round trip"
            )
        return "32-byte key, seal/open ok"

    run("activation-code key", _code_key)

    if settings.allowlist_is_empty:
        # Not fatal: the service starts and deliberately refuses every caller.
        _report(_WARN, "administrator allowlist", "empty: every request will be refused")

    if failures:
        _report(_FAIL, "summary", f"{failures} check(s) failed; refusing to start")
        return 1
    _report(_PASS, "summary", "configuration is complete")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
