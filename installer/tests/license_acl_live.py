"""Live test: the licence/trial state directory ACL (default and custom roots).

Reproduces the reported exposure with REAL Windows ACLs, then proves the
contract removes it:

1. a sandbox parent is created whose DACL carries the inherited ordinary-user
   ACEs an installation gets from ``C:\\ProgramData`` (``BUILTIN\\Users`` and
   ``NT AUTHORITY\\Authenticated Users`` Modify, inheritable);
2. ``license\\trial.state`` / ``license.state`` / ``hmac.key`` are created there
   and are shown to inherit those ordinary-user ACEs;
3. ``app.core.acl.harden_data_dir`` is run (the same call the installer's
   pre-service self-check uses);
4. the state files must then have a PROTECTED DACL with SYSTEM, Administrators
   and the backend service identity only — no ``BU`` (Users), no ``AU``
   (Authenticated Users), no ``WD`` (Everyone);
5. their bytes must be unchanged (the licence, its device binding and
   ``APP_SECRET_KEY`` are never rewritten);
6. the whole sequence is repeated on a second, differently shaped root to show
   that the contract has no hard-coded DATA_DIR.

Nothing outside ``<IsolationRoot>\\build\\license_acl_lab`` is created, changed
or read.  The real installation's ``C:\\ProgramData\\SupermarketPro`` and its
licence files are never touched.

Privileges: this test runs with the account that started it (no elevation).  It
owns the sandbox, so Windows always lets it read and write the DACLs; reading
the file DATA and traversing into ``license\\`` need a temporary, explicitly
marked self-grant, made only AFTER every protection assertion has been read.

Usage:
    python installer/tests/license_acl_live.py --isolation-root D:\\R5Isolation
"""

from __future__ import annotations

import argparse
import csv
import subprocess
import sys
from pathlib import Path

try:  # a localized Windows console cannot print every group name
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:  # pragma: no cover
    pass

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "new_app" / "backend"))

from app.core import acl  # noqa: E402

RESULTS: list[tuple[bool, str]] = []

STATE_FILES = {
    "trial.state": b'{"issued": "2026-12-12T00:00:00Z", "days": 10}',
    "license.state": b'{"activation": "none", "device": "abcdef"}',
    "hmac.key": bytes(range(32)),
}


def check(ok: bool, message: str) -> None:
    RESULTS.append((bool(ok), message))
    print(("    PASS  " if ok else "    FAIL  ") + message, flush=True)


def icacls(*args: str) -> str:
    proc = subprocess.run(
        ["icacls", *args], capture_output=True, text=True, check=False,
        encoding="utf-8", errors="replace",
    )
    return (proc.stdout or "") + (proc.stderr or "")


def current_user_sid() -> str:
    proc = subprocess.run(
        [r"C:\Windows\System32\whoami.exe", "/user", "/fo", "csv", "/nh"],
        capture_output=True, text=True, check=False,
    )
    for row in csv.reader([proc.stdout.strip()]):
        if len(row) >= 2 and row[1].upper().startswith("S-1-"):
            return row[1]
    raise RuntimeError(f"cannot read the current SID: {proc.stdout!r}{proc.stderr!r}")


def has_ordinary_user_ace(sddl: str) -> bool:
    upper = sddl.upper()
    return any(code in upper for code in (";;;BU)", ";;;WD)", ";;;AU)"))


def rmdir(path: Path) -> None:
    icacls(str(path), "/reset", "/T", "/C", "/Q")
    subprocess.run(
        ["cmd", "/C", "rmdir", "/S", "/Q", str(path)],
        capture_output=True, text=True, check=False,
    )


def run_case(label: str, parent: Path) -> None:
    """One complete apply / verify / prove cycle under ``parent``."""
    print(f"\n  -- {label}: {parent}", flush=True)

    # The ACEs an installation inherits from C:\ProgramData: Users and
    # Authenticated Users hold an inheritable Modify ACE, so every file created
    # below inherits it.  This is the state the finding describes.
    parent.mkdir(parents=True, exist_ok=True)
    icacls(str(parent), "/grant", "*S-1-5-32-545:(OI)(CI)M")
    icacls(str(parent), "/grant", "*S-1-5-11:(OI)(CI)M")
    check(
        has_ordinary_user_ace(acl.read_sddl(parent)),
        "sandbox parent carries the ordinary-user ACEs ProgramData grants",
    )

    data = parent / "SupermarketPro"
    license_dir = data / "license"
    for name in ("config", "logs", "backups", "license"):
        (data / name).mkdir(parents=True, exist_ok=True)
    for name in acl.CREDENTIAL_FILES:
        (data / "config" / name).write_text("X=1\n", encoding="utf-8")
    for name, payload in STATE_FILES.items():
        (license_dir / name).write_bytes(payload)

    # 1. the reported state: the state files inherit the ordinary-user ACEs
    before = {name: acl.read_sddl(license_dir / name) for name in STATE_FILES}
    for name, sddl in before.items():
        print(f"    before  {name}: {sddl}", flush=True)
    check(
        all(has_ordinary_user_ace(sddl) for sddl in before.values()),
        "the pre-fix state files inherit ordinary-user ACEs (finding reproduced)",
    )
    bytes_before = {name: (license_dir / name).read_bytes() for name in STATE_FILES}

    # 2. the contract the installer applies before the service starts
    report = acl.harden_data_dir(data)
    applied = {Path(p).resolve() for p in report.applied}
    check(report.ok, f"contract applied without problems ({report.problems})")
    check(
        license_dir.resolve() in applied,
        "the licence directory is part of the contract",
    )
    check(
        acl.license_dir_spec(license_dir).include_children is True,
        "the spec covers the state files that already exist (include_children)",
    )

    verified = acl.verify_data_dir(data)
    check(verified.ok, f"verify_data_dir is clean ({verified.problems})")

    # 3. the directory: protected, inheritable, no ordinary-user ACE.
    #    Read BEFORE any self-grant, so the DACL is the contract's own.
    dir_sddl = acl.read_sddl(license_dir)
    print(f"    after   license\\: {dir_sddl}", flush=True)
    upper = dir_sddl.upper()
    spec = acl.license_dir_spec(license_dir)
    check(upper.startswith("D:PAI"), "license\\ DACL is protected (D:PAI)")
    check(not has_ordinary_user_ace(dir_sddl), "license\\ has no Users/Everyone ACE")
    check("(A;OICI;" in upper, "license\\ grants are inheritable (new files get them)")
    check(not acl.check_sddl(dir_sddl, spec), "license\\ DACL matches license_dir_spec")

    # 4. verification-only self-grant (traverse + read on the directory itself,
    #    NOT inheritable, so no child DACL changes), then the state files.
    me = current_user_sid()
    icacls(str(license_dir), "/grant", f"*{me}:RX")
    after = {name: acl.read_sddl(license_dir / name) for name in STATE_FILES}
    for name, sddl in after.items():
        print(f"    after   {name}: {sddl}", flush=True)
        upper = sddl.upper()
        check(upper.startswith("D:PAI"), f"{name}: DACL is protected (D:PAI)")
        check(not has_ordinary_user_ace(sddl),
              f"{name}: no Users/Authenticated Users/Everyone ACE")
        check(";;;SY)" in upper, f"{name}: SYSTEM still has an ACE")
        check(";;;BA)" in upper, f"{name}: Administrators still have an ACE")
        check(";;;NS)" in upper,
              f"{name}: the backend service identity still has an ACE")
        problems = acl.check_sddl(sddl, spec)
        check(not problems, f"{name}: DACL matches license_dir_spec ({problems})")

    # 5. contents, licence and cryptographic material untouched.  The state
    #    files are protected, so a grant on the directory does not reach them:
    #    the owner grants read back on each file for this comparison only.
    for name in STATE_FILES:
        icacls(str(license_dir / name), "/grant", f"*{me}:F")
    bytes_after = {name: (license_dir / name).read_bytes() for name in STATE_FILES}
    check(bytes_after == bytes_before, "state file contents are byte-identical")

    rmdir(parent)
    check(not parent.exists(), f"sandbox removed ({parent})")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--isolation-root", default=r"D:\R5Isolation")
    args = parser.parse_args()

    lab = Path(args.isolation_root) / "build" / "license_acl_lab"
    if lab.exists():
        rmdir(lab)

    print(f"Licence ACL live test in {lab}", flush=True)
    # custom DATA_DIR (the isolation root's own shape)
    run_case("custom DATA_DIR", lab / "custom_shape" / "sandbox")
    # default DATA_DIR shape: <root>\SupermarketPro, exactly like
    # C:\ProgramData\SupermarketPro (same relative layout, same inherited ACEs)
    run_case("default-shaped DATA_DIR", lab / "default_shape" / "sandbox")

    failed = [message for ok, message in RESULTS if not ok]
    print(f"\n  {len(RESULTS) - len(failed)} passed, {len(failed)} failed")
    for message in failed:
        print(f"  FAILED: {message}")
    print("  LICENSE_ACL_LIVE_OK" if not failed else "  LICENSE_ACL_LIVE_FAILED")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
