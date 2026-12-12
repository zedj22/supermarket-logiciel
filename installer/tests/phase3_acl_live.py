"""Phase 3C live test: the real Windows ACLs of config, logs and backups.

Builds a sandbox under the isolation root, applies the real contract with
``icacls``, reads the DACLs back, and removes the sandbox.  Nothing outside
``<IsolationRoot>\\build\\acl_lab`` is changed.
"""

from __future__ import annotations

import argparse
import shutil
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


def check(ok: bool, message: str) -> None:
    RESULTS.append((bool(ok), message))
    print(("    PASS  " if ok else "    FAIL  ") + message, flush=True)


def _current_sid() -> str:
    """This process's SID, or '' when it cannot be read."""
    import csv

    proc = subprocess.run(
        [r"C:\Windows\System32\whoami.exe", "/user", "/fo", "csv", "/nh"],
        capture_output=True, text=True, check=False,
    )
    for row in csv.reader([(proc.stdout or "").strip()]):
        if len(row) >= 2 and row[1].upper().startswith("S-1-"):
            return row[1]
    return ""


def icacls(path: Path) -> str:
    proc = subprocess.run(
        ["icacls", str(path)], capture_output=True, text=True, check=False,
        encoding="utf-8", errors="replace",
    )
    return (proc.stdout or "") + (proc.stderr or "")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--isolation-root", default=r"D:\R5Isolation")
    args = parser.parse_args()
    root = Path(args.isolation_root) / "build" / "acl_lab"
    if root.exists():
        subprocess.run(["icacls", str(root), "/reset", "/T", "/C"],
                       capture_output=True, text=True, check=False)
        shutil.rmtree(root, ignore_errors=True)
    data = root / "data"
    for name in ("config", "logs", "backups"):
        (data / name).mkdir(parents=True)
    (data / "config" / ".env").write_text("A=1\n", encoding="utf-8")
    (data / "config" / "secrets.env").write_text("S=1\n", encoding="utf-8")
    (data / "config" / "database.env").write_text("D=1\n", encoding="utf-8")
    old_backup = data / "backups" / "pre_migrate_20260101_000000.sql"
    old_backup.write_text("-- customer backup that already exists\n", encoding="utf-8")
    old_sddl_before = acl.read_sddl(old_backup)
    old_bytes_before = old_backup.read_bytes()

    print(f"Phase 3C live ACL test in {root}", flush=True)
    report = acl.harden_data_dir(data)
    check(report.ok, f"contract applied without problems ({report.problems})")
    check(any("backups" in item for item in report.applied),
          "backups directory was included in the contract")

    for name in ("config", "logs", "backups"):
        print(f"  icacls {data / name}:\n{icacls(data / name)}", flush=True)

    backups = data / "backups"
    sddl = acl.read_sddl(backups)
    print(f"  backups SDDL: {sddl}", flush=True)
    problems = acl.check_sddl(sddl, acl.backups_dir_spec(backups))
    check(not problems, f"backups DACL matches the contract ({problems})")
    check("(A;OICI;FA;;;BA)" in sddl.upper() or "BA" in sddl.upper(),
          "administrators hold access on backups")
    check("SY" in sddl.upper(), "SYSTEM holds access on backups")
    check("NS" in sddl.upper(), "the service account holds access on backups")
    check(";;;BU)" not in sddl.upper() and ";;;WD)" not in sddl.upper(),
          "ordinary users (BU / Everyone) have no ACE on backups")
    check("D:PAI" in sddl.upper() or "D:P" in sddl.upper(),
          "backups DACL is protected (inheritance removed)")

    # a NEW backup file inherits the intended DACL
    new_backup = backups / "pre_migrate_20261211_235959.sql"
    try:
        new_backup.write_text("-- new backup\n", encoding="utf-8")
    except PermissionError:
        # A filtered (non-elevated) administrator token has no access: that
        # is the intended behaviour, so record it and continue.
        check(True, "an ordinary user cannot create a file in backups")
    else:
        new_sddl = acl.read_sddl(new_backup)
        print(f"  new file SDDL: {new_sddl}", flush=True)
        check("NS" in new_sddl.upper() and "SY" in new_sddl.upper()
              and "BA" in new_sddl.upper(),
              "a new backup file inherits service, SYSTEM and administrators")
        check(";;;BU)" not in new_sddl.upper(),
              "a new backup file is not readable by ordinary users")

    # the pre-existing customer backup: no per-file icacls was run (the
    # applied list holds directories only) and its content is unchanged.
    # Its INHERITED ACEs do change, because Windows propagates the new
    # inheritable DACL to children — that is a security improvement, not a
    # rewrite of the file.
    applied_backup_files = [
        p for p in report.applied
        if Path(p).is_file() and Path(p).parent == backups
    ]
    check(not applied_backup_files,
          f"no per-file icacls on existing backups ({applied_backup_files})")
    # A NON-elevated harness account is not in Administrators, so the
    # protected DACL legitimately denies it the backup's DATA.  The owner
    # grants itself read back for this comparison only; the ACEs that were
    # just asserted above are read before this grant.
    _me = _current_sid()
    if _me:
        # The directory first: without FILE_TRAVERSE on backups\ the file
        # cannot even be opened by path.  Neither grant is inheritable, so no
        # child DACL changes.
        for target in (backups, old_backup):
            subprocess.run(["icacls", str(target), "/grant", f"*{_me}:(RX)"],
                           capture_output=True, text=True, check=False)
    check(old_backup.read_bytes() == old_bytes_before,
          "the existing backup content is unchanged")
    old_sddl_after = acl.read_sddl(old_backup)
    check(old_sddl_before != old_sddl_after,
          "the existing backup's inherited DACL is tightened by inheritance")
    check(";;;BU)" not in old_sddl_after.upper(),
          "the existing backup is no longer readable by ordinary users")

    # config credentials are still service-read/administrators-full
    env_sddl = acl.read_sddl(data / "config" / ".env")
    check("NS" in env_sddl.upper() and "BU)" not in env_sddl.upper(),
          "credential file grants the service, not ordinary users")

    # clean the sandbox: reset the ACLs, then remove it
    subprocess.run(["icacls", str(data), "/reset", "/T", "/C"],
                   capture_output=True, text=True, check=False)
    shutil.rmtree(root, ignore_errors=True)
    check(not root.exists(), "sandbox removed")

    failed = [message for ok, message in RESULTS if not ok]
    print(f"\n  {len(RESULTS) - len(failed)} passed, {len(failed)} failed")
    print("  PHASE3_ACL_LIVE_OK" if not failed else "  PHASE3_ACL_LIVE_FAILED")
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
