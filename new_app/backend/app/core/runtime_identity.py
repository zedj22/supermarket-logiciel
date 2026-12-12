"""Phase 3.1 D1 — authenticated TEST runtime identity.

The schema guard has two modes.  ``production`` refuses anything but
PostgreSQL and checks the shipped Alembic head.  ``test`` is the only mode
that accepts sqlite, and it exists for isolated test workflows.

A flag is not an identity
-------------------------
A command line can be edited, and an environment variable can be set by
anyone who starts the process.  So ``test`` is granted only when the
installation itself proves it is an isolated practice tree:

1. the run asks for it explicitly (``--test-mode``);
2. ``<DATA_DIR>/config/install_mode.txt`` holds a ``mode=TEST`` identity;
3. ``<install_root>/install.txt`` (or, for a tree outside a packaged app,
   ``<DATA_DIR>/config/install.txt``) agrees with it;
4. the recorded ``data_dir`` and ``install_root`` equal this process's real,
   canonical paths;
5. an HMAC-SHA256 signature over a canonical, unambiguous serialization of
   those fields verifies with this installation's own ``APP_SECRET_KEY``;
6. the secret file carries the expected protected Windows ACL;
7. neither path is inside ProgramData, Program Files or Windows, resolved
   through the Windows known folders, not through environment variables.

Any failure returns ``production`` with a reason.  Production policy then
applies unchanged, so a sqlite URL stops the launcher (exit 6).

Threat model
------------
This stops a copied marker, a marker signed by another installation, a
tampered or incomplete marker, a moved data directory, a flag alone and an
environment change.  It does not stop an administrator who already holds
read and write access to ``config/secrets.env`` — that account can forge
anything on the machine, which is out of scope for this check.

The signing key is never stored in the marker, only its signature.
"""

from __future__ import annotations

import ctypes
import hashlib
import hmac
import os
from dataclasses import dataclass
from pathlib import Path

#: File names, inside ``<DATA_DIR>/config/`` and the install root.
MARKER_NAME = "install_mode.txt"
IDENTITY_NAME = "install.txt"

#: Domain separation for the signed payload.
PAYLOAD_PREFIX = "klickpos-runtime-identity-v1"

#: The identity fields that are signed, in a fixed order.
SIGNED_FIELDS: tuple[str, ...] = (
    "mode",
    "data_dir",
    "install_root",
    "install_id",
    "version",
    "seq",
)
#: Every key a marker must carry, exactly once.
REQUIRED_KEYS: tuple[str, ...] = SIGNED_FIELDS + ("sig",)

#: A hex encoded SHA-256 digest.
SIG_LENGTH = 64

MODE_TEST = "test"
MODE_PRODUCTION = "production"

#: SDDL abbreviations that give ordinary users (or anyone) access.
_RISKY_SDDL = ("WD", "AU", "BU", "BG", "AN")
_RISKY_SIDS = (
    "S-1-1-0",     # Everyone
    "S-1-5-7",     # Anonymous
    "S-1-5-11",    # Authenticated Users
    "S-1-5-32-545",  # BUILTIN\Users
    "S-1-5-32-546",  # BUILTIN\Guests
)


@dataclass(frozen=True)
class Decision:
    """Outcome of the runtime-mode decision (never trusted by callers)."""

    mode: str
    reason: str
    allowed: bool


def _production(reason: str) -> Decision:
    return Decision(MODE_PRODUCTION, reason, False)


# ── canonical serialization and signature ───────────────────────────────


def canonical_bytes(fields: dict[str, str]) -> bytes:
    """Unambiguous, length-prefixed encoding of the signed fields.

    ``key`` and value lengths are encoded, so no value can be read as
    another field or as a separator: ``a=b\\nc=d`` and ``a=b\\nc=d\\n``
    produce different bytes, and a value that contains ``=`` or a newline
    cannot shift the field boundaries.
    """
    parts = [PAYLOAD_PREFIX.encode("ascii") + b"\n"]
    for key in sorted(SIGNED_FIELDS):
        value = str(fields.get(key, ""))
        encoded = value.encode("utf-8")
        parts.append(f"{key}:{len(encoded)}\n".encode("ascii"))
        parts.append(encoded)
        parts.append(b"\n")
    return b"".join(parts)


def sign(secret: str, fields: dict[str, str]) -> str:
    """HMAC-SHA256 of the canonical payload, as lower-case hex."""
    return hmac.new(
        secret.encode("utf-8"), canonical_bytes(fields), hashlib.sha256
    ).hexdigest()


def verify_signature(secret: str, fields: dict[str, str], sig: str) -> bool:
    """Constant-time comparison of the recorded and the computed signature."""
    if not secret or not sig or len(sig) != SIG_LENGTH:
        return False
    try:
        expected = sign(secret, fields)
    except (UnicodeError, ValueError):
        return False
    return hmac.compare_digest(expected, sig.strip().lower())


# ── parsing ─────────────────────────────────────────────────────────────


def parse_identity(text: str) -> tuple[dict[str, str] | None, str]:
    """``(fields, problem)`` for a ``key=value`` identity file.

    Strict on purpose: duplicate keys, unknown keys, missing keys, a line
    without ``=``, a key that is not a known field and a value with a
    control character are all rejected.  A rejected file is never used.
    """
    if "\x00" in text:
        return None, "the identity file contains a NUL byte"
    fields: dict[str, str] = {}
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "\r" in raw:
            return None, f"line {number} of the identity file has a stray CR"
        key, sep, value = line.partition("=")
        if not sep:
            return None, f"line {number} of the identity file has no '='"
        key = key.strip()
        if key not in REQUIRED_KEYS:
            return None, f"the identity file has an unknown key {key!r}"
        if key in fields:
            return None, f"the identity file repeats the key {key!r}"
        fields[key] = value.strip()
    missing = [key for key in REQUIRED_KEYS if key not in fields]
    if missing:
        return None, f"the identity file is missing {', '.join(missing)}"
    return fields, ""


def read_identity(path: Path) -> tuple[dict[str, str] | None, str]:
    """``(fields, problem)`` for an identity file on disk."""
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return None, f"{path} does not exist"
    except OSError as exc:
        return None, f"{path} cannot be read ({exc.__class__.__name__})"
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, f"{path} is not valid UTF-8"
    return parse_identity(text)


# ── canonical Windows paths ─────────────────────────────────────────────


def canonical_path(value: str | os.PathLike[str]) -> str | None:
    """The real, case-folded absolute path, or ``None`` when unsafe.

    ``realpath`` follows junctions and symlinks on Windows, so a junction
    that points into ProgramData is judged by its target.  A path that
    cannot be resolved is refused, never guessed.
    """
    try:
        text = os.fspath(value)
    except TypeError:
        return None
    if not text or "\x00" in text:
        return None
    try:
        resolved = os.path.realpath(text)
    except (OSError, ValueError):
        return None
    if not resolved or not os.path.isabs(resolved):
        return None
    return os.path.normcase(resolved).rstrip("\\/")


class _GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", ctypes.c_ulong),
        ("Data2", ctypes.c_ushort),
        ("Data3", ctypes.c_ushort),
        ("Data4", ctypes.c_ubyte * 8),
    ]


def _guid(text: str) -> _GUID:
    parts = text.strip("{}").split("-")
    data4 = bytes.fromhex("".join(parts[3:5]))
    return _GUID(
        int(parts[0], 16),
        int(parts[1], 16),
        int(parts[2], 16),
        (ctypes.c_ubyte * 8)(*data4),
    )


#: ProgramData, Program Files, Program Files (x86), Windows.
_KNOWN_FOLDERS = (
    "{62AB5D82-FDC1-4DC3-A9DD-070D1D495D97}",
    "{905E63B6-C1BF-494E-B29C-65B732D3D21A}",
    "{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}",
    "{F38BF404-1D43-42F2-9305-67DE0B28FC23}",
)


def windows_protected_roots() -> tuple[str, ...]:
    """Canonical ProgramData / Program Files / Windows, from the OS.

    The known-folder API is used instead of ``%ProgramData%`` and friends,
    because those variables can be cleared or changed by whoever starts the
    process — which would otherwise make a protected path look isolated.
    Returns an empty tuple when the OS cannot name them, and callers then
    fail closed.
    """
    if os.name != "nt":
        return ()
    roots: list[str] = []
    try:
        shell32 = ctypes.windll.shell32  # type: ignore[attr-defined]
        ole32 = ctypes.windll.ole32  # type: ignore[attr-defined]
    except (AttributeError, OSError):  # pragma: no cover - not Windows
        return ()
    for text in _KNOWN_FOLDERS:
        buffer = ctypes.c_wchar_p()
        try:
            result = shell32.SHGetKnownFolderPath(
                ctypes.byref(_guid(text)), 0, None, ctypes.byref(buffer)
            )
        except (AttributeError, OSError):  # pragma: no cover
            result = -1
        if result == 0 and buffer.value:
            folder = canonical_path(buffer.value)
            if folder:
                roots.append(folder)
        if buffer:
            try:
                ole32.CoTaskMemFree(buffer)
            except (AttributeError, OSError):  # pragma: no cover
                pass
    # Deliberately no drive root (C:\): user profiles live there, and the
    # point is the system folders themselves, not the whole system volume.
    return tuple(dict.fromkeys(roots))


def is_protected_path(path: str | os.PathLike[str]) -> bool | None:
    """True/False for "inside a real installation path"; ``None`` = unknown."""
    roots = windows_protected_roots()
    if not roots:
        return None
    candidate = canonical_path(path)
    if candidate is None:
        return None
    for root in roots:
        if candidate == root or candidate.startswith(root + os.sep):
            return True
    return False


# ── secret availability and protection ──────────────────────────────────


def secret_acl_problem(path: Path, *, reader=None) -> str:
    """'' when the secret file is readable only by trusted principals.

    The DACL must be protected (no inherited ACEs) and must not grant
    anyone, ordinary users or guests.  Any doubt is a problem: the caller
    then refuses TEST mode.
    """
    if os.name != "nt":  # pragma: no cover - this product is Windows-only
        return ""
    read_sddl = reader
    if read_sddl is None:
        try:
            from app.core.acl import read_sddl
        except Exception as exc:  # noqa: BLE001 - cannot check means "no"
            return f"the ACL of {path} cannot be checked ({exc.__class__.__name__})"
    try:
        sddl = read_sddl(path)
    except Exception as exc:  # noqa: BLE001
        return f"the ACL of {path} cannot be read ({exc.__class__.__name__})"
    text = (sddl or "").strip()
    if not text.upper().startswith("D:P"):
        return (
            f"the ACL of {path} is not protected (inherited permissions are "
            "still in place), so the secret is not private"
        )
    upper = text.upper()
    for code in _RISKY_SDDL:
        if f";;;{code})" in upper:
            return f"the ACL of {path} grants {code}, so the secret is not private"
    for sid in _RISKY_SIDS:
        if f";;;{sid})" in upper:
            return f"the ACL of {path} grants {sid}, so the secret is not private"
    return ""


# ── the decision ────────────────────────────────────────────────────────


def _identity_file(
    data_dir: Path, install_root: Path
) -> tuple[Path | None, str]:
    """Where the install identity lives, and why when it cannot be found.

    The packaged layout keeps it in the install root; an isolated test tree
    that sits outside a packaged app keeps it in its own config folder.
    Both present is fine only when they say the same thing.
    """
    candidates = [Path(install_root) / IDENTITY_NAME, Path(data_dir) / "config" / IDENTITY_NAME]
    present = [path for path in candidates if path.is_file()]
    if not present:
        return None, (
            f"no install identity file at {candidates[0]} or {candidates[1]}"
        )
    if len(present) > 1:
        first, second = (read_identity(path)[0] for path in present)
        if first != second:
            return None, (
                "the install identity files disagree "
                f"({present[0]} and {present[1]})"
            )
    return present[0], ""


def verify_test_identity(
    *,
    data_dir: Path,
    install_root: Path,
    secret: str,
    secret_path: Path,
    acl_reader=None,
) -> Decision:
    """Grant TEST mode only for a fully proven, isolated installation."""
    if not (secret or "").strip():
        return _production("APP_SECRET_KEY is not available for identity checks")

    real_data = canonical_path(data_dir)
    real_root = canonical_path(install_root)
    if real_data is None or real_root is None:
        return _production(
            "the data or install path could not be resolved safely"
        )

    for label, value in (("DATA_DIR", real_data), ("install root", real_root)):
        inside = is_protected_path(value)
        if inside is None:
            return _production(
                "the Windows system folders could not be resolved, so the "
                f"{label} cannot be checked"
            )
        if inside:
            return _production(
                f"the {label} is inside Program Files, ProgramData or "
                "Windows, so this is a production installation"
            )

    problem = secret_acl_problem(Path(secret_path), reader=acl_reader)
    if problem:
        return _production(problem)

    marker_path = Path(data_dir) / "config" / MARKER_NAME
    marker, problem = read_identity(marker_path)
    if marker is None:
        return _production(f"TEST identity rejected: {problem}")
    if marker["mode"] != "TEST":
        return _production(
            f"the marker mode is {marker['mode']!r}, not 'TEST'"
        )

    identity_path, problem = _identity_file(Path(data_dir), Path(install_root))
    if identity_path is None:
        return _production(f"TEST identity rejected: {problem}")
    identity, problem = read_identity(identity_path)
    if identity is None:
        return _production(f"TEST identity rejected: {problem}")
    if identity["mode"] != "TEST":
        return _production(
            f"the install identity mode is {identity['mode']!r}, not 'TEST'"
        )
    if identity["data_dir"] and canonical_path(identity["data_dir"]) != real_data:
        return _production(
            "the install identity does not describe this data directory"
        )

    # The signed fields come from the CLAIM, but the paths are compared with
    # the process's real paths, and the identity fields must match too.
    claimed: dict[str, str] = {key: marker[key] for key in SIGNED_FIELDS}
    for key in ("install_id", "version", "seq"):
        if identity.get(key, "") != marker[key]:
            return _production(
                f"the marker and the install identity disagree on {key}"
            )
    if canonical_path(marker["data_dir"]) != real_data:
        return _production("the marker data_dir does not match this data root")
    if canonical_path(marker["install_root"]) != real_root:
        return _production("the marker install_root does not match this install")

    expected = dict(claimed)
    expected["data_dir"] = real_data
    expected["install_root"] = real_root
    if not verify_signature(secret, expected, marker["sig"]):
        return _production(
            "the TEST identity signature is not valid for this installation "
            "(a copied marker from another installation is rejected)"
        )

    return Decision(MODE_TEST, "authenticated TEST identity", True)


def resolve_runtime_mode(
    *,
    requested: bool,
    data_dir: Path,
    install_root: Path,
    secret: str,
    secret_path: Path,
    acl_reader=None,
) -> Decision:
    """``test`` only for an explicit request that proves itself."""
    if not requested:
        return Decision(MODE_PRODUCTION, "", False)
    return verify_test_identity(
        data_dir=data_dir,
        install_root=install_root,
        secret=secret,
        secret_path=secret_path,
        acl_reader=acl_reader,
    )


def write_identity(
    path: Path,
    *,
    mode: str,
    data_dir: Path,
    install_root: Path,
    install_id: str,
    version: str,
    seq: str,
    secret: str,
) -> Path:
    """Write a signed identity file (used by tests and isolated tooling)."""
    fields = {
        "mode": mode.upper(),
        "data_dir": canonical_path(data_dir) or str(data_dir),
        "install_root": canonical_path(install_root) or str(install_root),
        "install_id": install_id,
        "version": version,
        "seq": seq,
    }
    signature = sign(secret, fields)
    lines = [f"{key}={fields[key]}" for key in SIGNED_FIELDS]
    lines.append(f"sig={signature}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path
