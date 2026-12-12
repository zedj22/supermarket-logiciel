"""Phase 3.1C — measure what first-upgrade ACL propagation costs.

Creates a throw-away tree under the isolation root, fills ``backups`` with
many small files, applies the real ``harden_data_dir`` contract and times it.
The per-file cost lets the release notes give a shop a realistic estimate
("a folder of N backups takes about N x ms").

Never touches a real data directory: the sandbox lives under
``<isolation-root>\\build\\acl_scale`` and is removed at the end.

Usage::

    python installer/tests/phase31_acl_scale.py --isolation-root D:\\R5Isolation \
        --files 1500
"""

from __future__ import annotations

import argparse
import shutil
import sys
import time
from pathlib import Path

BACKEND_ROOT = Path(__file__).resolve().parents[2] / "new_app" / "backend"
sys.path.insert(0, str(BACKEND_ROOT))

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:  # pragma: no cover
    pass

from app.core import acl  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--isolation-root", required=True)
    parser.add_argument("--files", type=int, default=1500)
    args = parser.parse_args()

    root = Path(args.isolation_root) / "build" / "acl_scale"
    data = root / "data"
    backups = data / "backups"
    if root.exists():
        shutil.rmtree(root, ignore_errors=True)
    backups.mkdir(parents=True)
    (data / "config").mkdir()
    (data / "logs").mkdir()

    failures: list[str] = []

    def check(ok: bool, message: str) -> None:
        print(f"    {'PASS' if ok else 'FAIL'}  {message}", flush=True)
        if not ok:
            failures.append(message)

    print(f"Phase 3.1C ACL propagation measurement in {data}", flush=True)

    # 1. the cost with an empty backups folder
    started = time.perf_counter()
    empty_report = acl.harden_data_dir(data)
    empty_ms = (time.perf_counter() - started) * 1000
    check(empty_report.ok, f"contract applied to an empty tree ({empty_report.problems})")

    # 2. fill the folder, then measure again.  The DACL only has to change on
    #    the directory; Windows then propagates the new inheritable ACEs.
    payload = b"-- backup file for the ACL cost measurement\n"
    for index in range(args.files):
        (backups / f"pre_migrate_20260101_{index:06d}.sql").write_bytes(payload)
    written = len(list(backups.iterdir()))
    check(written == args.files, f"{written} backup files in the sandbox")

    # Remove inheritance from the folder first, so the second pass has real
    # work to do and the propagation is measured, not skipped.
    import subprocess

    subprocess.run(
        ["icacls", str(backups), "/inheritance:e"],
        capture_output=True,
        check=False,
    )

    started = time.perf_counter()
    full_report = acl.harden_data_dir(data)
    full_ms = (time.perf_counter() - started) * 1000
    check(full_report.ok, f"contract applied with {args.files} backup files "
                          f"({full_report.problems})")

    per_file_ms = (full_ms - empty_ms) / max(1, args.files)
    print(f"  empty tree: {empty_ms:.0f} ms", flush=True)
    print(f"  {args.files} files: {full_ms:.0f} ms", flush=True)
    print(
        f"  measured propagation cost: about {per_file_ms:.3f} ms per file "
        f"({full_ms - empty_ms:.0f} ms for {args.files} files)",
        flush=True,
    )
    print(
        "  estimate (linear): 1000 files ~ "
        f"{1000 * per_file_ms / 1000:.2f} s, 10000 files ~ "
        f"{10000 * per_file_ms / 1000:.2f} s",
        flush=True,
    )

    # 3. the new DACL really is the protected one, and new files inherit it.
    sddl = acl.read_sddl(backups)
    check("PAI" in sddl, f"backups DACL is protected ({sddl})")
    check(";;;BU)" not in sddl.upper(), "ordinary users have no ACE on backups")
    probe = backups / "pre_migrate_20260101_999999.sql"
    probe.write_bytes(payload)
    probe_sddl = acl.read_sddl(probe)
    check(";;;NS)" in probe_sddl.upper(), "a new file inherits the service ACE")
    check(";;;BU)" not in probe_sddl.upper(),
          "a new file is not readable by ordinary users")

    shutil.rmtree(root, ignore_errors=True)
    check(not root.exists(), "sandbox removed")

    print(
        f"\n  {len(failures)} failed, {6 - len(failures)} passed",
        flush=True,
    )
    print("  PHASE31_ACL_SCALE_OK" if not failures else "  PHASE31_ACL_SCALE_FAILED",
          flush=True)
    return 0 if not failures else 1


if __name__ == "__main__":
    raise SystemExit(main())
