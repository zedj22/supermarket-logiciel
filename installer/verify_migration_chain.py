#!/usr/bin/env python3
"""Verify the Alembic migration chain of a STAGED payload (M1 / Phase C).

Runs inside the release build only.  It reads the staged
``backend/migrations/versions`` directory as text, so it needs neither a
database nor the Alembic runtime, and cannot be confused by the staged
application code.

Checks (all must pass; the exit code is 1 otherwise):

* the versions directory exists and holds at least one migration;
* every file declares a ``revision`` and a ``down_revision``;
* no revision id is declared twice;
* exactly ONE head exists;
* the head is the expected revision (``f3c9a1d7e5b2``);
* the expected head file (slug ``0045_purchase_returns``) is present;
* every ``down_revision`` points at a revision that exists;
* walking down from the head reaches the single root, and the walk covers
  every staged migration file (no orphan, no second, disconnected chain).

Usage::

    python verify_migration_chain.py --versions-dir <stage>/backend/migrations/versions
    python verify_migration_chain.py --versions-dir ... --expected-head f3c9a1d7e5b2

Exit: 0 ok, 1 a check failed, 2 usage.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

EXPECTED_HEAD = "f3c9a1d7e5b2"
EXPECTED_HEAD_SLUG = "0045_purchase_returns"

_REVISION_RE = re.compile(
    r"^revision(?:\s*:\s*[^=]+)?\s*=\s*[\"']([0-9A-Za-z_]+)[\"']", re.MULTILINE
)
_DOWN_RE = re.compile(
    r"^down_revision(?:\s*:\s*[^=]+)?\s*=\s*(.+)$", re.MULTILINE
)
_STRING_RE = re.compile(r"[\"']([0-9A-Za-z_]+)[\"']")


def parse_migration(path: Path) -> tuple[str | None, list[str], str | None]:
    """Return ``(revision, down_revisions, error)`` for one migration file."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:  # pragma: no cover - unreadable file
        return None, [], f"{path.name}: cannot read ({exc})"

    match = _REVISION_RE.search(text)
    if match is None:
        return None, [], f"{path.name}: no revision id found"

    down_match = _DOWN_RE.search(text)
    if down_match is None:
        return None, [], f"{path.name}: no down_revision found"
    raw = down_match.group(1).strip()
    if raw.startswith("None"):
        downs: list[str] = []
    elif raw.startswith("(") or raw.startswith("["):
        downs = _STRING_RE.findall(raw)
    else:
        found = _STRING_RE.search(raw)
        downs = [found.group(1)] if found else []
    if raw.startswith("None") is False and not downs and "None" not in raw:
        return None, [], f"{path.name}: down_revision could not be parsed ({raw!r})"
    return match.group(1), downs, None


def load_chain(versions_dir: Path) -> tuple[dict[str, list[str]], dict[str, Path], list[str]]:
    """Parse every ``*.py`` in ``versions_dir``.

    Returns ``(downs_by_revision, file_by_revision, problems)``.
    """
    problems: list[str] = []
    downs: dict[str, list[str]] = {}
    files: dict[str, Path] = {}
    if not versions_dir.is_dir():
        return {}, {}, [f"migrations directory missing: {versions_dir}"]
    for path in sorted(versions_dir.glob("*.py")):
        if path.name == "__init__.py":
            continue
        revision, down, error = parse_migration(path)
        if error:
            problems.append(error)
            continue
        assert revision is not None
        if revision in downs:
            problems.append(
                f"duplicate revision {revision}: {files[revision].name} and {path.name}"
            )
            continue
        downs[revision] = down
        files[revision] = path
    if not downs:
        problems.append(f"no migration files in {versions_dir}")
    return downs, files, problems


def verify(
    versions_dir: Path,
    expected_head: str = EXPECTED_HEAD,
    expected_slug: str = EXPECTED_HEAD_SLUG,
) -> list[str]:
    """Return every problem found, in a form an operator can act on."""
    downs, files, problems = load_chain(versions_dir)
    if problems:
        return problems

    # every parent must exist
    for revision, parents in downs.items():
        for parent in parents:
            if parent not in downs:
                problems.append(
                    f"{files[revision].name}: down_revision {parent} is not staged"
                )

    # exactly one head
    children: set[str] = set()
    for parents in downs.values():
        children.update(parents)
    heads = sorted(revision for revision in downs if revision not in children)
    if len(heads) != 1:
        listed = ", ".join(
            f"{h} ({files[h].name})" for h in heads
        ) or "none"
        problems.append(f"expected exactly one Alembic head, found {len(heads)}: {listed}")
        return problems
    head = heads[0]
    if head != expected_head:
        problems.append(
            f"expected Alembic head {expected_head}, found {head} "
            f"({files[head].name})"
        )

    if expected_slug and expected_slug not in files[head].name:
        problems.append(
            f"head file {files[head].name} does not carry the expected "
            f"slug {expected_slug!r}"
        )

    # the whole chain must be reachable from the head, and every file used
    seen: set[str] = set()
    current: str | None = head
    while current is not None:
        if current in seen:
            problems.append(f"cycle in migration chain at {current}")
            break
        seen.add(current)
        parents = downs[current]
        if len(parents) > 1:
            problems.append(
                f"{files[current].name}: multiple down_revision values are not "
                "supported by this check"
            )
            break
        current = parents[0] if parents else None
    unreachable = sorted(set(downs) - seen)
    if unreachable:
        names = ", ".join(files[r].name for r in unreachable[:5])
        problems.append(
            f"{len(unreachable)} migration file(s) are not connected to the "
            f"head chain: {names}"
        )
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="verify_migration_chain.py")
    parser.add_argument("--versions-dir", required=True)
    parser.add_argument("--expected-head", default=EXPECTED_HEAD)
    parser.add_argument("--expected-slug", default=EXPECTED_HEAD_SLUG)
    args = parser.parse_args(argv)

    versions_dir = Path(args.versions_dir)
    problems = verify(versions_dir, args.expected_head, args.expected_slug)
    if problems:
        print("MIGRATION_CHAIN_FAILED")
        for problem in problems:
            print(f"  - {problem}")
        return 1
    versions = sorted(p.stem for p in versions_dir.glob("*.py") if p.name != "__init__.py")
    print(
        f"MIGRATION_CHAIN_OK head={args.expected_head} "
        f"migrations={len(versions)} dir={versions_dir}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
