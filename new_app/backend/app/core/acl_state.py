"""Read an object's DACL as SDDL, in-process (no ``icacls`` spawn).

Why this module exists
----------------------
``run_production.py`` re-applies the whole ACL contract on every start
(``app.core.acl.harden_data_dir``).  That is ~13 ``icacls`` spawns: four
credential/admin files, the ``logs`` directory and seven log files, plus the
endpoint grant.  Measured at 9-16 ms per spawn warm (STARTUP_DELAY_REPORT.md
F-05 / QW-04), i.e. a few hundred milliseconds of pure process creation on
every boot, spent rewriting DACLs that are almost always already correct.

The check cannot be done with ``icacls /save`` — that is another spawn per
object, so nothing would be saved.  ``GetNamedSecurityInfoW`` +
``ConvertSecurityDescriptorToStringSecurityDescriptorW`` read the same SDDL
``icacls /save`` prints (``D:PAI(A;;FA;;;BA)…``) straight from the object, so
``app.core.acl.check_sddl`` — the *existing*, locale-proof contract check — can
compare it with no process at all.

Safety rule: this module only ever says "this object already matches" or
"this object still needs work".  Anything it cannot read, or any doubt at
all, counts as needing work, so the caller runs the normal ``apply_spec`` /
``harden_data_dir`` pass.  A skip can therefore never weaken the ACL
contract; it can only avoid a redundant write.
"""

from __future__ import annotations

import ctypes
import ctypes.wintypes as wintypes
from pathlib import Path
from typing import Callable

from app.core import acl

#: ``SE_OBJECT_TYPE.SE_FILE_OBJECT``.
_SE_FILE_OBJECT = 1
#: ``SECURITY_INFORMATION.DACL_SECURITY_INFORMATION``.
_DACL_SECURITY_INFORMATION = 0x00000004
#: ``SDDL_REVISION_1``.
_SDDL_REVISION_1 = 1


def _advapi32() -> "ctypes.WinDLL":
    """``advapi32`` with the exact prototypes (pointer-safe on x64)."""
    lib = ctypes.WinDLL("advapi32", use_last_error=True)
    lib.GetNamedSecurityInfoW.restype = wintypes.DWORD
    lib.GetNamedSecurityInfoW.argtypes = [
        wintypes.LPCWSTR,          # pObjectName
        wintypes.INT,              # ObjectType (SE_OBJECT_TYPE)
        wintypes.DWORD,            # SecurityInfo
        ctypes.c_void_p,           # ppsidOwner
        ctypes.c_void_p,           # ppsidGroup
        ctypes.c_void_p,           # ppDacl
        ctypes.c_void_p,           # ppSacl
        ctypes.POINTER(ctypes.c_void_p),  # ppSecurityDescriptor
    ]
    lib.ConvertSecurityDescriptorToStringSecurityDescriptorW.restype = wintypes.BOOL
    lib.ConvertSecurityDescriptorToStringSecurityDescriptorW.argtypes = [
        ctypes.c_void_p,           # SecurityDescriptor
        wintypes.DWORD,            # SecurityDescriptor revision
        wintypes.DWORD,            # SecurityInfo
        ctypes.POINTER(wintypes.LPWSTR),  # StringSecurityDescriptor
        ctypes.POINTER(wintypes.DWORD),   # StringSecurityDescriptorLen
    ]
    return lib


def read_sddl(path: Path | str) -> str:
    """The DACL of ``path`` as an SDDL string (``"D:PAI(A;…)"``).

    Raises ``OSError`` when Windows refuses to hand the descriptor over (a
    caller without READ_CONTROL on the object); callers treat that as "cannot
    verify" and fall back to the ``icacls`` path.
    """
    lib = _advapi32()
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.LocalFree.restype = ctypes.c_void_p
    kernel32.LocalFree.argtypes = [ctypes.c_void_p]

    descriptor = ctypes.c_void_p()
    rc = lib.GetNamedSecurityInfoW(
        str(path),
        _SE_FILE_OBJECT,
        _DACL_SECURITY_INFORMATION,
        None,
        None,
        None,
        None,
        ctypes.byref(descriptor),
    )
    if rc != 0:
        raise OSError(rc, f"GetNamedSecurityInfoW failed for {path}")
    try:
        text = wintypes.LPWSTR()
        length = wintypes.DWORD(0)
        if not lib.ConvertSecurityDescriptorToStringSecurityDescriptorW(
            descriptor,
            _SDDL_REVISION_1,
            _DACL_SECURITY_INFORMATION,
            ctypes.byref(text),
            ctypes.byref(length),
        ):
            raise OSError(
                ctypes.get_last_error(),
                f"ConvertSecurityDescriptorToStringSecurityDescriptorW failed for {path}",
            )
        try:
            return text.value or ""
        finally:
            kernel32.LocalFree(text)
    finally:
        kernel32.LocalFree(descriptor)


def contract_targets(data_dir: Path | str) -> list[tuple[Path, acl.AclSpec]]:
    """Exactly what ``harden_data_dir`` would touch for this data root.

    Kept in step with ``acl.harden_data_dir``: the credential files, the
    admin-only file, the ``logs`` directory (with its direct children), the
    ``backups`` directory and the ``license`` directory (with its direct
    children, so ``trial.state`` / ``license.state`` are covered too).
    ``config\\`` itself and the ``postgres\\`` tree are never re-ACLed there,
    so they are not checked here either.
    """
    root = Path(data_dir)
    config = root / "config"
    logs = root / "logs"

    targets: list[tuple[Path, acl.AclSpec]] = []
    if config.is_dir():
        for name in acl.CREDENTIAL_FILES:
            path = config / name
            if path.is_file():
                targets.append((path, acl.credential_file_spec(path)))
        for name in acl.ADMIN_ONLY_FILES:
            path = config / name
            if path.is_file():
                targets.append((path, acl.admin_file_spec(path)))
    if logs.is_dir():
        targets.append((logs, acl.logs_dir_spec(logs)))
    backups = root / "backups"
    if backups.is_dir():
        targets.append((backups, acl.backups_dir_spec(backups)))
    license_dir = root / "license"
    if license_dir.is_dir():
        targets.append((license_dir, acl.license_dir_spec(license_dir)))
    return targets


def targets_needing_acl(
    data_dir: Path | str, *, reader: Callable[[Path], str] = read_sddl
) -> list[tuple[Path, acl.AclSpec]]:
    """The contract targets whose DACL does NOT satisfy the spec yet.

    Per object, not all-or-nothing.  This matters on a real install: the
    installer sets ``config\\.env`` and ``logs\\`` to the contract once, and a
    backend that runs as ``NetworkService`` may not rewrite them afterwards
    (``icacls`` exit **5**, access denied — the service does not own those
    objects; measured with the identity harness).  Re-applying them on every
    start produced two ``Access denied`` warnings per boot for DACLs that were
    already correct.  Only objects that really differ are applied, and the ones
    the service itself just created (``secrets.env``) are owned by it, so the
    write succeeds.

    An object whose DACL cannot be read is returned too: it cannot be
    verified, so it must be applied.
    """
    pending: list[tuple[Path, acl.AclSpec]] = []
    for path, spec in contract_targets(data_dir):
        try:
            sddl = reader(path)
            problems = acl.check_sddl(sddl, spec)
        except Exception:  # noqa: BLE001 - cannot verify -> must apply
            pending.append((path, spec))
            continue
        if problems:
            pending.append((path, spec))
    return pending


def data_dir_acl_matches(
    data_dir: Path | str, *, reader: Callable[[Path], str] = read_sddl
) -> bool:
    """True only when every target already satisfies the ACL contract.

    Conservative by design: no targets (nothing created yet) or any difference
    returns ``False``.
    """
    targets = contract_targets(data_dir)
    if not targets:
        return False
    return not targets_needing_acl(data_dir, reader=reader)
