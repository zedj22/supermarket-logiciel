"""Helpers for the authenticated TEST identity tests (not a test module).

A TEST identity is an HMAC-signed marker, an agreeing install identity and a
secret file with a protected Windows ACL.  These helpers build exactly that
inside a temporary directory, so no test has to touch a real installation.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

from app.core import runtime_identity

#: A fixed, URL-safe secret for tests (>= 32 chars, as secrets.py requires).
FIXED_SECRET = "t" * 48
OTHER_SECRET = "o" * 48

INSTALL_ID = "11111111-2222-3333-4444-555555555555"


def secure_file(path: Path) -> bool:
    """Remove inheritance and grant only this account + SYSTEM.

    The production contract keeps ``secrets.env`` private; a temporary file
    inherits ``BUILTIN\\Users``, which the identity check must reject.  An
    owner may always change the DACL of its own file, so this needs no
    elevation.
    """
    if os.name != "nt":
        return True
    user = os.environ.get("USERNAME") or ""
    domain = os.environ.get("USERDOMAIN") or ""
    account = f"{domain}\\{user}" if domain and user else user
    if not account:
        return False
    commands = [
        ["icacls", str(path), "/inheritance:r"],
        ["icacls", str(path), "/grant:r", f"{account}:F"],
        ["icacls", str(path), "/grant", "*S-1-5-18:F"],
    ]
    for argv in commands:
        done = subprocess.run(argv, capture_output=True, text=True, check=False)
        if done.returncode != 0:
            return False
    return True


def write_secret_file(data_dir: Path, secret: str = FIXED_SECRET) -> Path:
    """A valid ``config/secrets.env`` with a protected DACL."""
    path = data_dir / "config" / "secrets.env"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"APP_SECRET_KEY={secret}\nJWT_SECRET_KEY={FIXED_SECRET[::-1]}\n",
        encoding="utf-8",
    )
    secure_file(path)
    return path


def enable_test_identity(
    data_dir: Path,
    install_root: Path,
    *,
    secret: str = FIXED_SECRET,
    identity_secret: str | None = None,
    mode: str = "TEST",
    install_id: str = INSTALL_ID,
) -> Path:
    """Write the marker and the install identity, signed with ``secret``.

    ``identity_secret`` signs but is not the one in ``secrets.env``: that is
    how a marker copied from another installation is simulated.
    """
    signing = secret if identity_secret is None else identity_secret
    write_secret_file(data_dir, secret)
    marker = runtime_identity.write_identity(
        data_dir / "config" / runtime_identity.MARKER_NAME,
        mode=mode,
        data_dir=data_dir,
        install_root=install_root,
        install_id=install_id,
        version="1.0.1",
        seq="1",
        secret=signing,
    )
    runtime_identity.write_identity(
        data_dir / "config" / runtime_identity.IDENTITY_NAME,
        mode=mode,
        data_dir=data_dir,
        install_root=install_root,
        install_id=install_id,
        version="1.0.1",
        seq="1",
        secret=signing,
    )
    return marker
