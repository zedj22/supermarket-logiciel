#!/usr/bin/env python3
"""Installer self-check: ACLs before the service starts, health after.

The installer used to declare success as soon as WinSW accepted ``start``,
while the backend was in fact crash-looping on an unreadable
``config\\secrets.env``.  This script is the missing gate and runs twice:

``--phase pre-service``
    Apply the ACL contract (:mod:`app.core.acl`) to ``config\\`` and
    ``logs\\``, verify it, and print the exact ``icacls`` command lines
    that were used.  PostgreSQL's data directory is never touched.

``--phase post-service``
    Wait for ``/api/v1/health`` to answer ``{"database": "connected"}``.
    On timeout, write the tails of the WinSW error log, ``backend.log``
    and the PostgreSQL log into ``<DATA_DIR>\\logs\\selfcheck.txt`` (the
    installer copies them into ``install_steps.log``) and exit non-zero,
    so the wizard cannot report success.

``--phase pg-service-env``
    Record the exact name of the PostgreSQL service this product owns in
    ``<DATA_DIR>\\config\\.env`` (``PG_SERVICE_NAME=``).  The edit is
    byte-exact: only that one line changes, the encoding and the line
    endings are kept, and the file is NOT written at all when the value is
    already correct.  Every other setting survives an upgrade unchanged.

Exit codes: 0 ok, 1 self-check failed, 2 usage.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

DIAGNOSTICS_NAME = "selfcheck.txt"
TAIL_LINES = 40

#: The ONE access-control entry this product ever adds to a PostgreSQL
#: service: ``SERVICE_START`` (RP) + ``SERVICE_QUERY_STATUS`` (LC) for
#: ``NT AUTHORITY\\NETWORK SERVICE`` (S-1-5-20).  Stop, pause, change-config
#: and DACL-write are deliberately absent.
RECOVERY_ACE = "(A;;LCRP;;;S-1-5-20)"
RECOVERY_SID = "S-1-5-20"


def _stamp(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


# ─────────────────────────────────────────────────────────────────────────
# pre-service: ACLs
# ─────────────────────────────────────────────────────────────────────────


def _describe_commands(data_dir: Path) -> list[str]:
    """The exact icacls command lines the contract applies (for the log)."""
    from app.core import acl

    lines: list[str] = []
    config = data_dir / "config"
    logs = data_dir / "logs"
    pairs: list[tuple[Path, "acl.AclSpec"]] = []
    if config.is_dir():
        for name in acl.CREDENTIAL_FILES:
            path = config / name
            if path.is_file():
                pairs.append((path, acl.credential_file_spec(path)))
        for name in acl.ADMIN_ONLY_FILES:
            path = config / name
            if path.is_file():
                pairs.append((path, acl.admin_file_spec(path)))
    if logs.is_dir():
        pairs.append((logs, acl.logs_dir_spec(logs)))
    backups = data_dir / "backups"
    if backups.is_dir():
        pairs.append((backups, acl.backups_dir_spec(backups)))
    # The licence/trial state directory is part of the same contract: its
    # protected DACL is what keeps trial.state and license.state out of reach
    # of an ordinary user account.
    license_dir = data_dir / "license"
    if license_dir.is_dir():
        pairs.append((license_dir, acl.license_dir_spec(license_dir)))
    for path, spec in pairs:
        lines.append(" ".join(acl.icacls_argv(path, spec)))
    return lines


def run_pre_service(data_dir: Path) -> int:
    from app.core import acl

    _stamp(f"ACL contract for {data_dir}")
    report = acl.harden_data_dir(data_dir)
    for line in _describe_commands(data_dir):
        print(f"  icacls> {line}")
    for path in report.applied:
        print(f"  applied  {path}")
    for problem in report.problems:
        print(f"  FAILED   {problem}", file=sys.stderr)

    admin = data_dir / "config" / "pg_admin.env"
    if admin.is_file():
        for problem in acl.verify_admin_file_not_readable_by_service(admin):
            print(f"  FAILED   {problem}", file=sys.stderr)
            report.problems.append(problem)

    verified = acl.verify_data_dir(data_dir)
    for path in verified.applied:
        print(f"  verified {path}")
    for problem in verified.problems:
        print(f"  FAILED   {problem}", file=sys.stderr)

    ok = report.ok and verified.ok
    print(
        "ACL-SELF-CHECK " + ("OK" if ok else "FAILED"),
        flush=True,
    )
    print(
        "note: postgres/ and data/ keep their own ACLs; no recursive "
        "(/T) grant is ever issued",
        flush=True,
    )
    return 0 if ok else 1


# ─────────────────────────────────────────────────────────────────────────
# post-service: health gate + diagnostics
# ─────────────────────────────────────────────────────────────────────────


def probe_health(url: str, timeout: float = 5.0) -> tuple[bool, str]:
    """One health probe: ``(connected, description)``."""
    try:
        with urllib.request.urlopen(url, timeout=timeout) as response:
            body = response.read().decode("utf-8", errors="replace")
            status = response.status
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}"
    except Exception as exc:  # noqa: BLE001 - any transport failure is "not up"
        return False, f"{exc.__class__.__name__}: {exc}"
    try:
        payload = json.loads(body)
    except ValueError:
        return False, f"non-JSON answer ({status}): {body[:120]}"
    database = str(payload.get("database", "")).lower()
    if status == 200 and database == "connected":
        return True, "database connected"
    return False, f"HTTP {status}, database={payload.get('database')!r}"


def wait_for_health(url: str, timeout: float) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    attempt = 0
    last = "no attempt"
    while True:
        attempt += 1
        connected, detail = probe_health(url)
        if connected:
            _stamp(f"health OK after {attempt} attempt(s): {detail}")
            return True, detail
        last = detail
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            _stamp(f"health FAILED after {attempt} attempt(s): {last}")
            return False, last
        _stamp(f"waiting for {url} (attempt {attempt}): {detail}")
        time.sleep(min(3.0, remaining))


def _candidate_logs(data_dir: Path) -> list[Path]:
    """The logs that explain a failed start, newest first."""
    candidates: list[Path] = []
    logs = data_dir / "logs"
    for name in (
        "SupermarketProBackend.err.log",
        "SupermarketProBackend.out.log",
        "backend.log",
    ):
        path = logs / name
        if path.is_file():
            candidates.append(path)
    for pattern in ("logs/*.err.log", "logs/backend*.log"):
        for path in data_dir.glob(pattern):
            if path.is_file() and path not in candidates:
                candidates.append(path)
    pg_logs = data_dir / "postgres" / "data" / "log"
    if pg_logs.is_dir():
        files = sorted(
            (p for p in pg_logs.iterdir() if p.is_file()),
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        candidates.extend(files[:1])
    return candidates


def _tail(path: Path, lines: int = TAIL_LINES) -> str:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return f"<cannot read {path}: {exc}>"
    return "\n".join(text.splitlines()[-lines:])


def write_diagnostics(data_dir: Path, url: str, detail: str) -> Path:
    """Collect the evidence the installer quotes in ``install_steps.log``."""
    target = data_dir / "logs" / DIAGNOSTICS_NAME
    target.parent.mkdir(parents=True, exist_ok=True)
    parts = [
        f"self-check failed at {time.strftime('%Y-%m-%d %H:%M:%S')}",
        f"health url: {url}",
        f"last answer: {detail}",
        "",
    ]
    for path in _candidate_logs(data_dir):
        parts.append(f"--- tail of {path} ---")
        parts.append(_tail(path))
        parts.append("")
    try:
        target.write_text("\n".join(parts) + "\n", encoding="utf-8", errors="replace")
    except OSError as exc:  # pragma: no cover - disk problem
        print(f"warning: cannot write {target}: {exc}", file=sys.stderr)
    return target


def run_post_service(data_dir: Path, url: str, timeout: float) -> int:
    ok, detail = wait_for_health(url, timeout)
    if ok:
        print("HEALTH-SELF-CHECK OK", flush=True)
        return 0
    target = write_diagnostics(data_dir, url, detail)
    print(f"HEALTH-SELF-CHECK FAILED: {detail}", file=sys.stderr, flush=True)
    print(f"diagnostics written to {target}", file=sys.stderr, flush=True)
    return 1


# ─────────────────────────────────────────────────────────────────────────
# pg-service-env: record the owned service name, change nothing else
#
# The backend watchdog may only start the PostgreSQL service recorded in
# ``PG_SERVICE_NAME``.  Older releases wrote that line empty, and an
# externally managed server must never appear there at all.  The edit is
# therefore narrow: a byte-level patch of one key, no re-encoding, no
# line-ending normalisation, and no write when the value already matches.
# ─────────────────────────────────────────────────────────────────────────

ENV_FILE_NAME = ".env"
PG_SERVICE_KEY = "PG_SERVICE_NAME"


def _preferred_eol(raw: bytes) -> bytes:
    """The line ending the file already uses (for an appended line only)."""
    if b"\r\n" in raw:
        return b"\r\n"
    if b"\n" in raw:
        return b"\n"
    if b"\r" in raw:
        return b"\r"
    return b"\r\n"


def ensure_env_setting(raw: bytes, key: str, value: str) -> tuple[bytes, str]:
    """Set one ``KEY=value`` line in ``raw`` without touching any other byte.

    Returns ``(new_bytes, status)`` where status is ``unchanged`` (the file
    must not be written), ``updated`` or ``appended``.  Lines that are
    comments (start with ``#``) are never matched.  Duplicate active lines
    are all set, so no earlier value can win in a dotenv parser.
    """
    prefix = (key + "=").encode("ascii")
    wanted = value.encode("ascii")
    out: list[bytes] = []
    edited = 0
    already = 0
    for line in raw.splitlines(keepends=True):
        content = line.rstrip(b"\r\n")
        ending = line[len(content) :]
        if content.startswith(prefix):
            if content[len(prefix) :] == wanted:
                already += 1
                out.append(line)
                continue
            out.append(prefix + wanted + ending)
            edited += 1
            continue
        out.append(line)
    if edited:
        return b"".join(out), "updated"
    if already:
        return raw, "unchanged"
    eol = _preferred_eol(raw)
    separator = b""
    if raw and not raw.endswith((b"\n", b"\r")):
        separator = eol
    return raw + separator + prefix + wanted + eol, "appended"


def run_pg_service_env(data_dir: Path, service: str) -> int:
    """Write ``PG_SERVICE_NAME`` into ``config\\.env``; never create the file."""
    service = (service or "").strip()
    if not service:
        print("PG-SERVICE-ENV SKIPPED: no service name given", file=sys.stderr)
        return 2
    env_file = data_dir / "config" / ENV_FILE_NAME
    if not env_file.is_file():
        print(
            f"PG-SERVICE-ENV SKIPPED: {env_file} does not exist; "
            "no configuration is created here",
            file=sys.stderr,
        )
        return 0
    try:
        raw = env_file.read_bytes()
    except OSError as exc:
        print(f"PG-SERVICE-ENV FAILED: cannot read {env_file}: {exc}", file=sys.stderr)
        return 1

    new, status = ensure_env_setting(raw, PG_SERVICE_KEY, service)
    if status == "unchanged":
        print(
            f"PG-SERVICE-ENV OK (unchanged; {PG_SERVICE_KEY}={service} already "
            "set; file not written, every other byte kept)",
            flush=True,
        )
        return 0

    # Write a sibling file and rename it into place: an interrupted write
    # can never leave a truncated .env behind.  The installer applies the
    # credential-file ACLs after this phase, so the new file is covered too.
    temp_file = env_file.with_name(env_file.name + ".pg-service.tmp")
    try:
        temp_file.write_bytes(new)
        os.replace(temp_file, env_file)
    except OSError as exc:
        try:
            temp_file.unlink()
        except OSError:
            pass
        print(f"PG-SERVICE-ENV FAILED: cannot write {env_file}: {exc}", file=sys.stderr)
        return 1
    print(
        f"PG-SERVICE-ENV OK ({status}; {PG_SERVICE_KEY}={service}; only that "
        "line changed, all other settings kept)",
        flush=True,
    )
    return 0


# ─────────────────────────────────────────────────────────────────────────
# recovery-acl: the single ACE that lets the backend start its own PostgreSQL
#
# The operation is deliberately NOT a "save and restore the whole SDDL"
# design: an administrator (or third-party tooling) may legitimately change
# the service DACL after installation, and uninstall must never overwrite
# those changes.  Both directions are therefore surgical and idempotent:
#
#   install : append RECOVERY_ACE only if that exact ACE is absent
#   uninstall: remove RECOVERY_ACE only, leaving every other entry intact
#
# Before either direction the service is proven to be the PostgreSQL
# instance THIS installer provisioned, by comparing its ``sc qc`` data
# directory with the product's own data directory.  A shared/external
# server never matches and its DACL is never touched (decision D2).
# ─────────────────────────────────────────────────────────────────────────


class SddlError(ValueError):
    """The service security descriptor could not be parsed safely."""


class RecoveryAclError(RuntimeError):
    """The ACL operation could not be completed or verified."""


def _split_dacl(sddl: str) -> tuple[str, str, list[str], str]:
    """Split an SDDL string into ``(prefix, dacl_flags, entries, tail)``.

    Only the DACL component is ever rewritten.  Owner/group (``O:``/``G:``),
    the SACL (``S:``) and the DACL's own flags (``AI``, ``P``, …) are carried
    through byte-for-byte.
    """
    index = sddl.find("D:")
    if index < 0:
        raise SddlError("the security descriptor has no DACL (D:) component")
    prefix = sddl[:index]
    rest = sddl[index + 2 :]
    tail_index = rest.find("S:")
    dacl = rest if tail_index < 0 else rest[:tail_index]
    tail = "" if tail_index < 0 else rest[tail_index:]

    body = dacl.lstrip()
    flags_len = 0
    while flags_len < len(body) and body[flags_len] != "(":
        flags_len += 1
    flags = body[:flags_len]
    entries = re.findall(r"\([^()]*\)", body[flags_len:])
    return prefix, flags, entries, tail


def _render_dacl(prefix: str, flags: str, entries: list[str], tail: str) -> str:
    return f"{prefix}D:{flags}{''.join(entries)}{tail}"


def _ace_sid(entry: str) -> str:
    parts = entry.strip("()").split(";")
    return parts[-1] if parts else ""


def _has_recovery_ace(entries: list[str]) -> bool:
    return any(entry.upper() == RECOVERY_ACE.upper() for entry in entries)


def ensure_recovery_ace(sddl: str) -> tuple[str, bool, str]:
    """Add the recovery ACE once; never duplicate it or any SID entry."""
    prefix, flags, entries, tail = _split_dacl(sddl)
    if _has_recovery_ace(entries):
        return sddl, False, "present"
    if any(_ace_sid(entry).upper() == RECOVERY_SID for entry in entries):
        # Another ACE already covers this account with different rights.
        # Adding a second one would duplicate the SID and silently widen or
        # contradict the existing grant, so the DACL is left untouched.
        return sddl, False, "sid_present_other_rights"
    return _render_dacl(prefix, flags, [*entries, RECOVERY_ACE], tail), True, "added"


def strip_recovery_ace(sddl: str) -> tuple[str, bool, str]:
    """Remove ONLY the exact ACE this product added; keep everything else."""
    prefix, flags, entries, tail = _split_dacl(sddl)
    kept = [entry for entry in entries if entry.upper() != RECOVERY_ACE.upper()]
    if len(kept) == len(entries):
        return sddl, False, "absent"
    return _render_dacl(prefix, flags, kept, tail), True, "removed"


def _same_path(left: str, right: str) -> bool:
    return os.path.normcase(os.path.normpath(left)) == os.path.normcase(
        os.path.normpath(right)
    )


def _run_sc(argv: list[str]) -> tuple[int, str]:
    try:
        completed = subprocess.run(
            argv, capture_output=True, text=True, timeout=30, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return 1, str(exc)
    output = (completed.stdout or "") + (completed.stderr or "")
    return completed.returncode, output


def _conf_port(pg_data_dir: str) -> int | None:
    """Port declared by the instance's own postgresql.conf (read-only)."""
    try:
        for raw in (
            (Path(pg_data_dir) / "postgresql.conf")
            .read_text(encoding="utf-8", errors="replace")
            .splitlines()
        ):
            line = raw.split("#", 1)[0].strip()
            if not line.lower().startswith("port"):
                continue
            _, _, value = line.partition("=")
            value = value.strip().strip("'\"")
            if value.isdigit():
                return int(value)
    except OSError:
        return None
    return None


def run_recovery_acl(
    service: str,
    pg_data_dir: str,
    *,
    pg_port: int = 0,
    remove: bool = False,
    runner=_run_sc,
) -> int:
    """Apply or revoke the recovery ACE on the product's own service."""
    action = "remove" if remove else "grant"
    if not service or not pg_data_dir:
        print(
            f"RECOVERY-ACL FAILED: --service and --pg-data-dir are required ({action})",
            file=sys.stderr,
        )
        return 2

    from app.core.postgres_discovery import parse_sc_qc

    rc, output = runner(["sc.exe", "qc", service])
    if rc != 0:
        print(
            f"RECOVERY-ACL FAILED: service {service!r} does not exist ({action})",
            file=sys.stderr,
        )
        return 3
    facts = parse_sc_qc(output)
    actual_data_dir = facts.get("data_dir")
    if not actual_data_dir or not _same_path(actual_data_dir, pg_data_dir):
        # D2: an externally managed / shared PostgreSQL is never modified.
        print(
            "RECOVERY-ACL SKIPPED: service is not the KlickPOS-provisioned "
            f"PostgreSQL (data dir {actual_data_dir!r}); DACL left untouched",
            file=sys.stderr,
        )
        return 3

    # The data directory alone is not enough: the instance must also serve
    # the port this installation's clients use (a shared server reusing the
    # same folder would still be somebody else's).
    if pg_port:
        actual_port = _conf_port(str(actual_data_dir))
        if actual_port is not None and actual_port != pg_port:
            print(
                "RECOVERY-ACL SKIPPED: the instance listens on port "
                f"{actual_port}, expected {pg_port}; DACL left untouched",
                file=sys.stderr,
            )
            return 3

    rc, sddl_before = runner(["sc.exe", "sdshow", service])
    if rc != 0:
        print("RECOVERY-ACL FAILED: cannot read the service DACL", file=sys.stderr)
        return 1
    before = sddl_before.strip()
    try:
        _, _, before_entries, _ = _split_dacl(before)
        after, changed, note = (
            strip_recovery_ace(before) if remove else ensure_recovery_ace(before)
        )
    except SddlError as exc:
        print(f"RECOVERY-ACL FAILED: {exc}", file=sys.stderr)
        return 1

    if changed:
        rc, output = runner(["sc.exe", "sdset", service, after])
        if rc != 0:
            print(
                "RECOVERY-ACL FAILED: sc sdset was refused "
                "(the installer must run elevated)",
                file=sys.stderr,
            )
            return 1

    # Verify the result AND prove that no unrelated entry moved.
    rc, sddl_after = runner(["sc.exe", "sdshow", service])
    if rc != 0:
        print("RECOVERY-ACL FAILED: cannot re-read the service DACL", file=sys.stderr)
        return 1
    try:
        _, _, after_entries, _ = _split_dacl(sddl_after.strip())
    except SddlError as exc:
        print(f"RECOVERY-ACL FAILED: {exc}", file=sys.stderr)
        return 1

    unrelated_before = [e for e in before_entries if not _has_recovery_ace([e])]
    unrelated_after = [e for e in after_entries if not _has_recovery_ace([e])]
    preserved = unrelated_before == unrelated_after
    count = sum(1 for entry in after_entries if _has_recovery_ace([entry]))
    ok = preserved and (count == 0 if remove else count == 1)

    if ok:
        print(
            f"RECOVERY-ACL OK ({action}; {note}; ACE count {count}; "
            f"{len(unrelated_after)} unrelated entries preserved)",
            flush=True,
        )
        return 0
    if not preserved:
        print(
            "RECOVERY-ACL FAILED: unrelated DACL entries changed during the "
            f"operation ({action})",
            file=sys.stderr,
            flush=True,
        )
    else:
        print(
            f"RECOVERY-ACL FAILED: expected ACE count "
            f"{0 if remove else 1}, found {count} ({action}; {note})",
            file=sys.stderr,
            flush=True,
        )
    return 1


# ─────────────────────────────────────────────────────────────────────────
# CLI
# ─────────────────────────────────────────────────────────────────────────


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="installer_selfcheck.py",
        description="Installer self-check (ACLs before start, health after).",
    )
    parser.add_argument("--data-dir", required=True)
    parser.add_argument(
        "--phase",
        choices=("pre-service", "post-service", "recovery-acl", "pg-service-env"),
        required=True,
    )
    parser.add_argument("--url", default="http://127.0.0.1:8000/api/v1/health")
    parser.add_argument("--health-timeout", type=float, default=60.0)
    parser.add_argument(
        "--service",
        default="",
        help="Windows service name (recovery-acl phase)",
    )
    parser.add_argument(
        "--pg-data-dir",
        default="",
        help="data directory that proves the service belongs to this install",
    )
    parser.add_argument(
        "--pg-port",
        type=int,
        default=0,
        help="port the owned instance must serve (recovery-acl ownership proof)",
    )
    parser.add_argument(
        "--remove",
        action="store_true",
        help="remove only the KlickPOS recovery ACE (uninstall)",
    )
    args = parser.parse_args(argv)

    # Staged next to the application package (<app>ackendpp), so the
    # script's own directory is where `app.core.acl` resolves from.
    script_dir = str(Path(__file__).resolve().parent)
    for candidate in (script_dir, os.getcwd()):
        if candidate not in sys.path:
            sys.path.insert(0, candidate)

    data_dir = Path(args.data_dir)
    if not data_dir.is_dir():
        print(f"data dir not found: {data_dir}", file=sys.stderr)
        return 2
    if args.phase == "pre-service":
        return run_pre_service(data_dir)
    if args.phase == "pg-service-env":
        return run_pg_service_env(data_dir, args.service)
    if args.phase == "recovery-acl":
        return run_recovery_acl(
            args.service,
            args.pg_data_dir,
            pg_port=args.pg_port,
            remove=args.remove,
        )
    return run_post_service(data_dir, args.url, args.health_timeout)


if __name__ == "__main__":
    sys.exit(main())
