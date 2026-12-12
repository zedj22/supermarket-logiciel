"""Read-only runtime schema guard (Phase 3).

The installer owns migrations.  The production launcher must never migrate,
downgrade or otherwise change the schema; it must only *check* that the
database is the one this build expects, and refuse to serve when it is not.

How the check works
-------------------
1. The expected revision is read from the SHIPPED Alembic chain
   (``migrations/versions``), never from the database and never from a
   hard-coded constant.
2. The actual revision is read from ``alembic_version`` on the configured
   database with one read-only ``SELECT``.
3. Equal -> start.  Any other answer (behind, unknown, missing table,
   unreachable database, more than one head in the shipped chain) fails
   closed with a code and a message that a technician can act on.

No password ever reaches a log or a message: only ``host:port/database`` is
reported, and the password is scrubbed from driver text.
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass
from pathlib import Path

#: The backend root (``new_app/backend``): holds ``migrations`` and
#: ``alembic.ini``.  ``app/core/schema_guard.py`` -> three hops up.
BACKEND_ROOT = Path(__file__).resolve().parents[2]

#: The migration package the installer shipped next to this build.
MIGRATIONS_DIRNAME = "migrations"

#: Result codes.  ``match`` is the only one that allows serving.
CODE_MATCH = "match"
CODE_BEHIND = "behind"
CODE_UNKNOWN = "unknown"
CODE_MISSING = "missing_alembic_version"
CODE_UNREACHABLE = "database_unreachable"
CODE_MULTIPLE_HEADS = "multiple_heads"
CODE_NO_HEAD = "no_head"
CODE_CHAIN_UNREADABLE = "migration_chain_unreadable"
#: A supported non-PostgreSQL URL in EXPLICIT TEST mode (sqlite only).  It
#: is never reachable from a Production install.
CODE_NOT_APPLICABLE = "not_postgresql"
#: Production (or an unknown mode) met a URL that is not PostgreSQL.
CODE_UNSUPPORTED_BACKEND = "unsupported_backend"
#: No usable URL at all: empty, whitespace, or no ``scheme://``.
CODE_MALFORMED_URL = "malformed_database_url"

#: Accepted PostgreSQL base schemes.  A SQLAlchemy driver suffix
#: (``postgresql+psycopg2``) names the SAME backend, so it is accepted too;
#: it is stripped before the driver connects.
_POSTGRES_SCHEMES = ("postgres", "postgresql")
#: The ONLY non-PostgreSQL backend a test workflow may use.
_TEST_SCHEMES = ("sqlite",)

#: Runtime modes the guard understands.  Everything else is treated as
#: Production, so a tampered or missing mode can never open the guard up.
MODE_PRODUCTION = "production"
MODE_TEST = "test"
_MODE_NAMES = (MODE_PRODUCTION, MODE_TEST)


@dataclass(frozen=True)
class SchemaCheck:
    """Outcome of one read-only schema check."""

    ok: bool
    code: str
    expected: str | None
    actual: str | None
    detail: str
    #: The mode the decision was taken in (Production unless explicitly test).
    mode: str = MODE_PRODUCTION
    #: Set when the mode could not be read; Production rules applied.
    mode_note: str = ""

    def as_dict(self) -> dict:
        return {
            "ok": self.ok,
            "code": self.code,
            "expected": self.expected,
            "actual": self.actual,
            "detail": self.detail,
            "mode": self.mode,
            "mode_note": self.mode_note,
        }


def resolve_mode(mode: str | None = None) -> tuple[str, str]:
    """``(mode, note)`` — an explicit, validated runtime mode.

    Only ``production`` and ``test`` are recognised.  A missing, misspelled
    or tampered value resolves to ``production`` with a note, so the
    fail-closed rules always win; an unknown mode never becomes permissive.
    """
    raw = (mode if mode is not None else os.environ.get("APP_ENV", "")).strip().lower()
    if raw == MODE_PRODUCTION:
        return MODE_PRODUCTION, ""
    if raw == MODE_TEST:
        return MODE_TEST, ""
    return (
        MODE_PRODUCTION,
        f"runtime mode {raw or 'unset'!r} is not one of "
        f"{', '.join(_MODE_NAMES)}; production rules apply",
    )


def _scheme(url: str) -> str:
    """The URL scheme, or ``""`` when the value has no ``scheme://``."""
    text = (url or "").strip()
    if "://" not in text:
        return ""
    return text.split("://", 1)[0].lower()


def _base_scheme(scheme: str) -> str:
    """``postgresql+psycopg2`` -> ``postgresql`` (the backend it names)."""
    return (scheme or "").split("+", 1)[0].lower()


def _driver_free_url(url: str) -> str:
    """The same URL without the SQLAlchemy ``+driver`` suffix.

    ``psycopg2.connect`` (and every DB-API driver) refuses
    ``postgresql+psycopg2://``; the scheme is a SQLAlchemy spelling, not a
    libpq one.  Only the scheme token changes, so host, port, database and
    credentials are untouched.
    """
    text = (url or "").strip()
    scheme, sep, rest = text.partition("://")
    if not sep:
        return text
    base = _base_scheme(scheme)
    return f"{base}{sep}{rest}" if base != scheme else text


def _safe_target(url: str) -> str:
    """``host:port/db`` for messages; the password and user stay out."""
    text = (url or "").strip()
    match = re.match(
        r"^[a-zA-Z0-9+]+://(?:[^@/]*@)?(?P<host>[^/:?]+)(?::(?P<port>\d+))?"
        r"(?:/(?P<db>[^?]*))?",
        text,
    )
    if not match:
        return "the configured database"
    host = match.group("host") or "?"
    port = match.group("port") or "5432"
    db = (match.group("db") or "").strip("/") or "?"
    return f"{host}:{port}/{db}"


def _scrub(text: str, url: str) -> str:
    """Remove the password from driver text (never log a credential)."""
    match = re.match(r"^[a-zA-Z0-9+]+://[^:/@]+:(?P<pw>[^@]*)@", url or "")
    if match and match.group("pw"):
        text = text.replace(match.group("pw"), "***") if match.group("pw") else text
    return text


def _script_directory(script_dir: Path | None = None):
    from alembic.config import Config
    from alembic.script import ScriptDirectory

    location = Path(script_dir) if script_dir else (BACKEND_ROOT / MIGRATIONS_DIRNAME)
    config = Config()
    config.set_main_option("script_location", str(location))
    return ScriptDirectory.from_config(config)


def expected_head(script_dir: Path | None = None) -> tuple[str | None, str, str]:
    """``(head, code, detail)`` from the shipped migration chain.

    More than one head is a packaging defect: the guard cannot know which
    schema is correct, so it fails closed.
    """
    try:
        script = _script_directory(script_dir)
    except Exception as exc:  # noqa: BLE001 - any failure means "cannot check"
        return (
            None,
            CODE_CHAIN_UNREADABLE,
            f"the shipped Alembic chain could not be read "
            f"({exc.__class__.__name__}: {exc})",
        )
    try:
        heads = list(script.get_heads())
    except Exception as exc:  # noqa: BLE001
        return (
            None,
            CODE_CHAIN_UNREADABLE,
            f"the shipped Alembic chain has no readable heads "
            f"({exc.__class__.__name__}: {exc})",
        )
    if len(heads) > 1:
        return (
            None,
            CODE_MULTIPLE_HEADS,
            "the shipped migration package has more than one head "
            f"({', '.join(sorted(heads))}); the database cannot be checked",
        )
    if not heads:
        return None, CODE_NO_HEAD, "the shipped migration package has no head"
    return heads[0], "", ""


def _parents(script) -> dict[str, tuple[str, ...]]:
    parents: dict[str, tuple[str, ...]] = {}
    for revision in script.walk_revisions():
        down = revision.down_revision
        if down is None:
            parents[revision.revision] = ()
        elif isinstance(down, (tuple, list)):
            parents[revision.revision] = tuple(str(item) for item in down)
        else:
            parents[revision.revision] = (str(down),)
    return parents


def _is_ancestor(
    candidate: str, head: str, parents: dict[str, tuple[str, ...]]
) -> bool:
    """True when ``candidate`` is on the path from ``head`` back to root."""
    if candidate == head:
        return True
    seen: set[str] = set()
    stack = [head]
    while stack:
        current = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        for parent in parents.get(current, ()):
            if parent == candidate:
                return True
            stack.append(parent)
    return False


def read_revision(url: str, *, connect=None) -> tuple[str | None, str, str]:
    """``(revision, code, detail)`` with one read-only query.

    ``connect`` is injectable for tests.  A missing ``alembic_version`` is
    reported as such (never created, never stamped).
    """
    if not (url or "").strip():
        return None, CODE_UNREACHABLE, "no database URL is configured"
    connector = connect
    if connector is None:
        import psycopg2

        connector = psycopg2.connect
    try:
        conn = connector(_driver_free_url(url), connect_timeout=10)
    except Exception as exc:  # noqa: BLE001 - any driver error is "unreachable"
        return (
            None,
            CODE_UNREACHABLE,
            f"the database {_safe_target(url)} could not be reached "
            f"({exc.__class__.__name__})",
        )
    try:
        with conn.cursor() as cursor:
            try:
                cursor.execute("SELECT version_num FROM alembic_version")
            except Exception as exc:  # noqa: BLE001
                if getattr(exc, "pgcode", None) == "42P01" or (
                    "alembic_version" in str(exc)
                ):
                    return (
                        None,
                        CODE_MISSING,
                        f"the database {_safe_target(url)} has no "
                        "alembic_version table; the installer has not "
                        "prepared it",
                    )
                return (
                    None,
                    CODE_UNREACHABLE,
                    f"the schema could not be read from "
                    f"{_safe_target(url)} ({exc.__class__.__name__})",
                )
            rows = cursor.fetchall()
    finally:
        try:
            conn.close()
        except Exception:  # pragma: no cover
            pass

    revisions = {str(row[0]) for row in rows if row and row[0]}
    if not revisions:
        return None, CODE_MISSING, "alembic_version is empty"
    if len(revisions) > 1:
        return (
            sorted(revisions)[0],
            CODE_UNKNOWN,
            "alembic_version holds more than one revision: "
            f"{', '.join(sorted(revisions))}",
        )
    return revisions.pop(), "", ""


def check_schema(
    url: str,
    *,
    mode: str | None = None,
    script_dir: Path | None = None,
    connect=None,
) -> SchemaCheck:
    """Compare the shipped chain head with the configured database.

    The backend policy is environment aware and fail-closed:

    * Production: only ``postgres``/``postgresql`` URLs are accepted.  Any
      other scheme (sqlite, mysql, empty, malformed) stops startup.
    * Test (explicit, validated): PostgreSQL is checked as in Production;
      ``sqlite`` is accepted without a schema check because it is the
      supported unit-test backend.  Nothing else is accepted.

    ``mode`` comes from the caller, never from a data-directory file, so a
    customer cannot make a Production install permissive by editing a marker.
    """
    resolved, mode_note = resolve_mode(mode)

    def fail(code: str, detail: str) -> SchemaCheck:
        return SchemaCheck(
            False, code, None, None, detail, resolved, mode_note
        )

    def allow(code: str, detail: str, expected: str | None = None,
              actual: str | None = None) -> SchemaCheck:
        return SchemaCheck(True, code, expected, actual, detail, resolved,
                           mode_note)

    text = (url or "").strip()
    if not text:
        return fail(
            CODE_MALFORMED_URL,
            "no database URL is configured, so the schema cannot be "
            "checked; refusing to start",
        )
    scheme = _scheme(text)
    if not scheme:
        return fail(
            CODE_MALFORMED_URL,
            "the configured database URL is malformed (it has no "
            "scheme://); refusing to start",
        )
    if _base_scheme(scheme) not in _POSTGRES_SCHEMES:
        if resolved == MODE_TEST and _base_scheme(scheme) in _TEST_SCHEMES:
            return allow(
                CODE_NOT_APPLICABLE,
                f"explicit test mode: {scheme} is the supported unit-test "
                "backend and is not schema-checked",
            )
        return fail(
            CODE_UNSUPPORTED_BACKEND,
            f"the configured database URL uses scheme {scheme!r}; "
            "production accepts PostgreSQL only, so the schema cannot be "
            "checked; refusing to start",
        )

    head, code, detail = expected_head(script_dir)
    if code:
        return SchemaCheck(False, code, head, None, detail, resolved, mode_note)

    actual, code, detail = read_revision(url, connect=connect)
    if code:
        return SchemaCheck(False, code, head, actual, detail, resolved, mode_note)
    if actual == head:
        return allow(
            CODE_MATCH,
            f"database {_safe_target(url)} is at the expected revision {head}",
            head,
            actual,
        )

    try:
        parents = _parents(_script_directory(script_dir))
    except Exception:  # noqa: BLE001
        parents = {}
    if actual not in parents:
        return SchemaCheck(
            False,
            CODE_UNKNOWN,
            head,
            actual,
            f"database {_safe_target(url)} is at revision {actual}, which is "
            f"not in the shipped migration chain (expected {head})",
            resolved,
            mode_note,
        )
    if _is_ancestor(actual, head, parents):
        return SchemaCheck(
            False,
            CODE_BEHIND,
            head,
            actual,
            f"database {_safe_target(url)} is at revision {actual} but this "
            f"build needs {head}; run the Klick POS installer to migrate",
            resolved,
            mode_note,
        )
    return SchemaCheck(
        False,
        CODE_UNKNOWN,
        head,
        actual,
        f"database {_safe_target(url)} is at revision {actual}, which is not "
        f"an ancestor of the expected head {head}",
        resolved,
        mode_note,
    )
