"""PostgreSQL primitives for the complete business backup subsystem.

All database access here is narrow and explicit:

* backup reads use ONE ``REPEATABLE READ READ ONLY`` transaction with an
  exported snapshot shared with ``pg_dump --snapshot`` — the dump, the
  table counts and the fingerprints therefore describe one consistent
  state, and nothing in the business database is written;
* restore writes ONLY to an isolated temporary database, and the live
  database is touched only by the final database-name switch after every
  verification passed;
* credentials travel in ``PG*`` environment variables / libpq URL, never
  in a command line, and the password is never logged.
"""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import quote, urlparse

import psycopg2
import structlog
from psycopg2 import sql

from app.core.config import BACKEND_ROOT, settings
from app.core.db_dump import DbParams, find_pg_tool
from app.core.exceptions import ServiceUnavailableError

from .catalog import is_excluded_data_table

logger = structlog.get_logger(__name__)

_DB_NAME_RE = re.compile(r"^[a-z][a-z0-9_]{0,62}$")
_RESTORE_TEMP_RE = re.compile(r"^kpos_restore_[0-9a-f]{12}$")
_RESTORE_PREV_RE = re.compile(r"^kpos_prev_[0-9a-f]{12}$")
_RESTORE_FAILED_RE = re.compile(r"^kpos_failed_[0-9a-f]{12}$")

#: Environment variables that could inject client options or credentials
#: into pg_dump/psql/alembic subprocesses.  The connection parameters are
#: always set explicitly from DbParams instead.
_STRIPPED_PG_ENV = (
    "PGOPTIONS",
    "PGSERVICE",
    "PGSERVICEFILE",
    "PGPASSFILE",
    "PGSYSCONFDIR",
    "PGTZ",
)

#: Privileges accepted when replaying captured ACLs (PostgreSQL grammar).
_ALLOWED_ACL_PRIVILEGES = frozenset(
    {
        "SELECT",
        "INSERT",
        "UPDATE",
        "DELETE",
        "TRUNCATE",
        "REFERENCES",
        "TRIGGER",
        "USAGE",
        "CREATE",
        "CONNECT",
        "TEMPORARY",
        "EXECUTE",
        "MAINTAIN",
    }
)
_USER_SCHEMAS_SQL = (
    "n.nspname NOT IN ('pg_catalog', 'information_schema')"
    " AND n.nspname NOT LIKE 'pg_toast%'"
    " AND n.nspname NOT LIKE 'pg_temp%'"
)
_OBJECT_KINDS_SQL = "c.relkind IN ('r', 'p', 'S', 'v', 'm', 'f')"


class GatewayError(RuntimeError):
    """A PostgreSQL operation failed; the message is safe for operators."""


def validate_database_name(name: str) -> str:
    if not _DB_NAME_RE.fullmatch(name or ""):
        raise GatewayError(f"unsafe database name: {name!r}")
    return name


def _role_ident(role: str | None):
    """SQL identifier for a grantee; ``None`` means PUBLIC."""
    if role is None:
        return sql.SQL("PUBLIC")
    if not isinstance(role, str) or not role or "\x00" in role:
        raise GatewayError("invalid role name in ownership snapshot")
    return sql.Identifier(role)


def _priv_sql(privilege: str):
    value = str(privilege or "").upper()
    if value not in _ALLOWED_ACL_PRIVILEGES:
        raise GatewayError(f"unsupported privilege in ownership snapshot: {value!r}")
    return sql.SQL(value)


def _object_kind_sql(relkind: str):
    mapping = {
        "r": sql.SQL("TABLE"),
        "p": sql.SQL("TABLE"),
        "f": sql.SQL("TABLE"),
        "S": sql.SQL("SEQUENCE"),
        "v": sql.SQL("VIEW"),
        "m": sql.SQL("MATERIALIZED VIEW"),
    }
    kind = mapping.get(relkind)
    if kind is None:
        raise GatewayError(f"unsupported relation kind: {relkind!r}")
    return kind


def _url_for_params(params: DbParams, dbname: str) -> str:
    auth = quote(params.user, safe="")
    if params.password:
        auth += ":" + quote(params.password, safe="")
    return f"postgresql://{auth}@{params.host}:{params.port}/{dbname}"


class PostgresGateway:
    """Real PostgreSQL implementation of the backup/restore primitives."""

    def __init__(self, params: DbParams | None = None, *, timeout: int | None = None):
        self._params = params
        self._timeout = timeout or settings.BACKUP_TIMEOUT_SECONDS

    @property
    def params(self) -> DbParams:
        if self._params is None:
            self._params = DbParams.from_url(settings.DATABASE_URL)
        return self._params

    def for_db(self, dbname: str) -> DbParams:
        """Same server/credentials, different database name."""
        base = self.params
        return DbParams(
            host=base.host,
            port=base.port,
            dbname=dbname,
            user=base.user,
            password=base.password,
        )

    # -- connections -------------------------------------------------------

    @contextmanager
    def _connect(self, dbname: str, *, autocommit: bool = True):
        validate_database_name(dbname)
        params = self.params
        conn = psycopg2.connect(
            host=params.host,
            port=params.port,
            dbname=dbname,
            user=params.user,
            password=params.password,
            connect_timeout=5,
        )
        conn.autocommit = autocommit
        try:
            yield conn
        finally:
            try:
                conn.close()
            except Exception:  # pragma: no cover - defensive
                pass

    def _tool(self, name: str, override: str = "") -> Path:
        tool = find_pg_tool(name, override)
        if tool is None:
            raise GatewayError(
                f"{name} was not found on this server. Install PostgreSQL "
                f"client tools, or set {name.upper()}_PATH."
            )
        return tool

    def _run_pg_tool(
        self,
        tool: Path,
        arguments: list[str],
        params: DbParams,
        *,
        timeout: int | None = None,
    ) -> str:
        command = [str(tool), *arguments]
        env = params.tool_env()
        for key in _STRIPPED_PG_ENV:
            env.pop(key, None)
        try:
            completed = subprocess.run(
                command,
                env=env,
                capture_output=True,
                text=True,
                timeout=timeout or self._timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise GatewayError(
                f"{tool.name} timed out after {timeout or self._timeout}s"
            ) from exc
        except OSError as exc:
            raise GatewayError(f"{tool.name} could not be started: {exc}") from exc
        if completed.returncode != 0:
            detail = (completed.stderr or completed.stdout).strip()
            raise GatewayError(
                f"{tool.name} failed ({completed.returncode}): {detail[-1200:]}"
            )
        return completed.stdout

    # -- read-only metadata ------------------------------------------------

    def role_can_create_database(self) -> bool:
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT coalesce(rolcreatedb OR rolsuper, false) "
                "FROM pg_roles WHERE rolname = current_user"
            )
            row = cur.fetchone()
            return bool(row and row[0])

    def database_exists(self, dbname: str) -> bool:
        validate_database_name(dbname)
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT 1 FROM pg_database WHERE datname = %s", (dbname,)
            )
            return cur.fetchone() is not None

    def business_name(self, dbname: str | None = None) -> str | None:
        """Store name recorded in the destination's app_settings (read-only)."""
        target = dbname or self.params.dbname
        try:
            with self._connect(target) as conn, conn.cursor() as cur:
                cur.execute(
                    "SELECT to_regclass('public.app_settings') IS NOT NULL"
                )
                if not cur.fetchone()[0]:
                    return None
                cur.execute(
                    "SELECT store_name FROM public.app_settings WHERE id = 1"
                )
                row = cur.fetchone()
                return str(row[0]) if row and row[0] else None
        except psycopg2.Error:
            return None

    def current_revision(self, dbname: str | None = None) -> str | None:
        target = dbname or self.params.dbname
        with self._connect(target) as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT to_regclass('public.alembic_version') IS NOT NULL"
            )
            if not cur.fetchone()[0]:
                return None
            cur.execute("SELECT version_num FROM public.alembic_version")
            row = cur.fetchone()
            return str(row[0]) if row else None

    def _public_tables(self, cur) -> list[str]:
        cur.execute(
            "SELECT table_name FROM information_schema.tables "
            "WHERE table_schema = 'public' AND table_type = 'BASE TABLE' "
            "ORDER BY table_name"
        )
        return [str(row[0]) for row in cur.fetchall()]

    @staticmethod
    def _fingerprint(cur, table: str) -> dict:
        ident = sql.Identifier("public", table)
        cur.execute(
            sql.SQL("SELECT count(*) FROM {}").format(ident)
        )
        rows = int(cur.fetchone()[0])
        cur.execute(
            sql.SQL(
                "SELECT md5(coalesce(string_agg(row_to_json(t)::text, "
                "E'\\n' ORDER BY row_to_json(t)::text), '')) "
                "FROM {} t"
            ).format(ident)
        )
        digest = str(cur.fetchone()[0])
        return {"rows": rows, "fingerprint": digest}

    def _inventory(self, cur) -> dict[str, dict]:
        tables: dict[str, dict] = {}
        for table in self._public_tables(cur):
            if is_excluded_data_table(table):
                tables[table] = {
                    "rows": None,
                    "fingerprint": None,
                    "data_included": False,
                }
            else:
                entry = self._fingerprint(cur, table)
                entry["data_included"] = True
                tables[table] = entry
        return tables

    # -- consistent dump ---------------------------------------------------

    def dump_database(
        self,
        destination: Path,
        *,
        excluded_tables: tuple[str, ...] | None = None,
        timeout: int | None = None,
    ) -> dict:
        """Consistent read-only dump plus inventory of the same snapshot.

        Returns ``{"schema_revision": ..., "tables": {...},
        "pg_dump_version": ...}``.
        """
        pg_dump = self._tool("pg_dump", settings.PG_DUMP_PATH)
        destination.parent.mkdir(parents=True, exist_ok=True)
        temp = destination.with_suffix(destination.suffix + ".partial")
        if temp.exists():
            temp.unlink()
        params = self.params
        excluded = (
            excluded_tables
            if excluded_tables is not None
            else ("auth_sessions", "devices")
        )
        conn = psycopg2.connect(
            host=params.host,
            port=params.port,
            dbname=params.dbname,
            user=params.user,
            password=params.password,
            connect_timeout=5,
        )
        conn.autocommit = False
        try:
            with conn.cursor() as cur:
                cur.execute(
                    "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, "
                    "READ ONLY"
                )
                cur.execute("SELECT pg_export_snapshot()")
                snapshot_id = str(cur.fetchone()[0])
                arguments = [
                    "--format=plain",
                    "--clean",
                    "--if-exists",
                    "--no-owner",
                    "--no-privileges",
                    f"--snapshot={snapshot_id}",
                ]
                for table in excluded:
                    arguments.append(
                        f"--exclude-table-data=public.{table}"
                    )
                arguments += ["--file", str(temp)]
                self._run_pg_tool(
                    pg_dump, arguments, params, timeout=timeout
                )
                tables = self._inventory(cur)
                try:
                    cur.execute(
                        "SELECT to_regclass('public.alembic_version') "
                        "IS NOT NULL"
                    )
                    if cur.fetchone()[0]:
                        cur.execute(
                            "SELECT version_num FROM public.alembic_version"
                        )
                        row = cur.fetchone()
                        revision = str(row[0]) if row else None
                    else:
                        revision = None
                except psycopg2.Error:
                    revision = None
                version = self._run_pg_tool(
                    pg_dump, ["--version"], params, timeout=30
                ).strip()
            conn.rollback()
            if not temp.is_file() or temp.stat().st_size == 0:
                raise GatewayError("pg_dump produced an empty file.")
            os.replace(temp, destination)
            return {
                "schema_revision": revision,
                "tables": tables,
                "pg_dump_version": version,
            }
        except Exception:
            if temp.exists():
                temp.unlink(missing_ok=True)
            raise
        finally:
            conn.close()

    # -- ownership / permissions preservation ------------------------------

    @staticmethod
    def _acl_rows(cur, query: str, params: tuple) -> list[dict]:
        cur.execute(query, params)
        grants: list[dict] = []
        for row in cur.fetchall():
            role, privilege, grantable = row[-3], row[-2], row[-1]
            value = str(privilege or "").upper()
            if value not in _ALLOWED_ACL_PRIVILEGES:
                raise GatewayError(
                    f"unsupported privilege in database ACL: {value!r}"
                )
            grants.append(
                {
                    "role": str(role) if role is not None else None,
                    "privilege": value,
                    "grantable": bool(grantable),
                }
            )
        return grants

    def capture_ownership(self, dbname: str) -> dict:
        """Read-only snapshot of owners and explicit ACLs of a database.

        Used before a restore so the restored database keeps the same
        database/schema/table/sequence owners and explicit grants (the
        dump itself is ``--no-owner --no-privileges``).
        """
        validate_database_name(dbname)
        with self._connect(dbname) as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT pg_get_userbyid(datdba), datacl IS NOT NULL "
                "FROM pg_database WHERE datname = %s",
                (dbname,),
            )
            row = cur.fetchone()
            if row is None:
                raise GatewayError("database does not exist")
            db_owner, db_acl_explicit = str(row[0]), bool(row[1])
            db_grants = self._acl_rows(
                cur,
                "SELECT NULL, NULL, r.rolname, a.privilege_type, "
                "a.is_grantable FROM pg_database d "
                "CROSS JOIN LATERAL aclexplode(d.datacl) a "
                "LEFT JOIN pg_roles r ON r.oid = a.grantee "
                "WHERE d.datname = %s",
                (dbname,),
            )
            cur.execute(
                f"SELECT n.nspname, pg_get_userbyid(n.nspowner), "
                f"n.nspacl IS NULL FROM pg_namespace n "
                f"WHERE {_USER_SCHEMAS_SQL}"
            )
            schemas = {
                str(name): {"owner": str(owner), "acl_is_null": bool(is_null)}
                for name, owner, is_null in cur.fetchall()
            }
            cur.execute(
                "SELECT n.nspname, r.rolname, a.privilege_type, a.is_grantable "
                "FROM pg_namespace n "
                "CROSS JOIN LATERAL aclexplode(n.nspacl) a "
                "LEFT JOIN pg_roles r ON r.oid = a.grantee "
                f"WHERE {_USER_SCHEMAS_SQL}"
            )
            schema_grants = []
            for schema_name, role, privilege, grantable in cur.fetchall():
                value = str(privilege or "").upper()
                if value not in _ALLOWED_ACL_PRIVILEGES:
                    raise GatewayError(
                        f"unsupported privilege in schema ACL: {value!r}"
                    )
                schema_grants.append(
                    {
                        "schema": str(schema_name),
                        "role": str(role) if role is not None else None,
                        "privilege": value,
                        "grantable": bool(grantable),
                    }
                )
            cur.execute(
                "SELECT n.nspname, c.relname, c.relkind, "
                "pg_get_userbyid(c.relowner), c.relacl IS NULL "
                "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                f"WHERE {_USER_SCHEMAS_SQL} AND {_OBJECT_KINDS_SQL} "
                "ORDER BY n.nspname, c.relname"
            )
            objects: dict[str, dict] = {}
            for schema_name, relname, relkind, owner, acl_is_null in cur.fetchall():
                key = f"{schema_name}.{relname}"
                objects[key] = {
                    "schema": str(schema_name),
                    "name": str(relname),
                    "kind": str(relkind),
                    "owner": str(owner),
                    "acl_is_null": bool(acl_is_null),
                }
            cur.execute(
                "SELECT n.nspname, c.relname, r.rolname, "
                "a.privilege_type, a.is_grantable "
                "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                "CROSS JOIN LATERAL aclexplode(c.relacl) a "
                "LEFT JOIN pg_roles r ON r.oid = a.grantee "
                f"WHERE {_USER_SCHEMAS_SQL} AND {_OBJECT_KINDS_SQL}"
            )
            object_grants: list[dict] = []
            for schema_name, relname, role, privilege, grantable in cur.fetchall():
                value = str(privilege or "").upper()
                if value not in _ALLOWED_ACL_PRIVILEGES:
                    raise GatewayError(
                        f"unsupported privilege in object ACL: {value!r}"
                    )
                object_grants.append(
                    {
                        "key": f"{schema_name}.{relname}",
                        "role": str(role) if role is not None else None,
                        "privilege": value,
                        "grantable": bool(grantable),
                    }
                )
            return {
                "database": {
                    "owner": db_owner,
                    "acl_is_null": not db_acl_explicit,
                    "grants": db_grants,
                },
                "schemas": schemas,
                "schema_grants": schema_grants,
                "objects": objects,
                "object_grants": object_grants,
            }

    def apply_ownership(self, dbname: str, snapshot: dict) -> None:
        """Re-apply captured owners and explicit ACLs to a restored DB.

        Objects that did not exist in the destination before the restore
        (added by an older-schema migration) get the destination's database
        owner, so the application role keeps access to them.
        """
        validate_database_name(dbname)
        if not isinstance(snapshot, dict):
            raise GatewayError("ownership snapshot is invalid")
        db_meta = snapshot.get("database") or {}
        db_owner = db_meta.get("owner")
        if not isinstance(db_owner, str) or not db_owner:
            raise GatewayError("ownership snapshot has no database owner")
        _role_ident(db_owner)
        schemas_snap = snapshot.get("schemas") or {}
        schema_grants = snapshot.get("schema_grants") or []
        objects_snap = snapshot.get("objects") or {}
        object_grants = snapshot.get("object_grants") or []

        grants_by_key: dict[str, list[dict]] = {}
        for grant in object_grants:
            grants_by_key.setdefault(str(grant.get("key")), []).append(grant)
        schema_grants_by_name: dict[str, list[dict]] = {}
        for grant in schema_grants:
            schema_grants_by_name.setdefault(str(grant.get("schema")), []).append(
                grant
            )

        with self._connect(dbname) as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT n.nspname, c.relname, c.relkind "
                "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                f"WHERE {_USER_SCHEMAS_SQL} AND {_OBJECT_KINDS_SQL} "
                "ORDER BY n.nspname, c.relname"
            )
            current_objects = cur.fetchall()
            for schema_name, relname, relkind in current_objects:
                key = f"{schema_name}.{relname}"
                kind = _object_kind_sql(str(relkind))
                ident = sql.Identifier(str(schema_name), str(relname))
                expected = objects_snap.get(key)
                owner = expected.get("owner") if expected else db_owner
                cur.execute(
                    sql.SQL("ALTER {} {} OWNER TO {}").format(
                        kind, ident, _role_ident(owner)
                    )
                )
                if expected is not None and not expected.get("acl_is_null", True):
                    cur.execute(
                        sql.SQL("REVOKE ALL PRIVILEGES ON {} {} FROM PUBLIC").format(
                            kind, ident
                        )
                    )
                    for grant in grants_by_key.get(key, []):
                        stmt = sql.SQL("GRANT {} ON {} {} TO {}").format(
                            _priv_sql(grant.get("privilege", "")),
                            kind,
                            ident,
                            _role_ident(grant.get("role")),
                        )
                        if grant.get("grantable"):
                            stmt = stmt + sql.SQL(" WITH GRANT OPTION")
                        cur.execute(stmt)
            cur.execute(
                f"SELECT n.nspname, pg_get_userbyid(n.nspowner) "
                f"FROM pg_namespace n WHERE {_USER_SCHEMAS_SQL}"
            )
            for schema_name, _current_owner in cur.fetchall():
                expected_schema = schemas_snap.get(str(schema_name)) or {}
                owner = expected_schema.get("owner", db_owner)
                sch_ident = sql.Identifier(str(schema_name))
                cur.execute(
                    sql.SQL("ALTER SCHEMA {} OWNER TO {}").format(
                        sch_ident, _role_ident(owner)
                    )
                )
                if expected_schema and not expected_schema.get(
                    "acl_is_null", True
                ):
                    cur.execute(
                        sql.SQL(
                            "REVOKE ALL PRIVILEGES ON SCHEMA {} FROM PUBLIC"
                        ).format(sch_ident)
                    )
                    for grant in schema_grants_by_name.get(str(schema_name), []):
                        stmt = sql.SQL("GRANT {} ON SCHEMA {} TO {}").format(
                            _priv_sql(grant.get("privilege", "")),
                            sch_ident,
                            _role_ident(grant.get("role")),
                        )
                        if grant.get("grantable"):
                            stmt = stmt + sql.SQL(" WITH GRANT OPTION")
                        cur.execute(stmt)

        with self._connect("postgres") as conn, conn.cursor() as cur:
            db_ident = sql.Identifier(dbname)
            cur.execute(
                sql.SQL("ALTER DATABASE {} OWNER TO {}").format(
                    db_ident, _role_ident(db_owner)
                )
            )
            if db_meta.get("acl_is_null") is False:
                cur.execute(
                    sql.SQL(
                        "REVOKE ALL PRIVILEGES ON DATABASE {} FROM PUBLIC"
                    ).format(db_ident)
                )
                for grant in db_meta.get("grants") or []:
                    stmt = sql.SQL("GRANT {} ON DATABASE {} TO {}").format(
                        _priv_sql(grant.get("privilege", "")),
                        db_ident,
                        _role_ident(grant.get("role")),
                    )
                    if grant.get("grantable"):
                        stmt = stmt + sql.SQL(" WITH GRANT OPTION")
                    cur.execute(stmt)

        # Verify the destination's database owner kept its access.
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT has_database_privilege(%s, %s, 'CONNECT')",
                (db_owner, dbname),
            )
            if not cur.fetchone()[0]:
                raise GatewayError(
                    "ownership preservation check failed: database owner "
                    "lost CONNECT"
                )
        with self._connect(dbname) as conn, conn.cursor() as cur:
            for schema_name in schemas_snap:
                cur.execute(
                    "SELECT has_schema_privilege(%s, %s, 'USAGE')",
                    (db_owner, schema_name),
                )
                if not cur.fetchone()[0]:
                    raise GatewayError(
                        "ownership preservation check failed: database owner "
                        f"lost USAGE on schema {schema_name}"
                    )
            for key, entry in objects_snap.items():
                if entry.get("kind") not in ("r", "p", "f"):
                    continue
                cur.execute(
                    "SELECT has_table_privilege(%s, %s, 'SELECT')",
                    (db_owner, key),
                )
                if not cur.fetchone()[0]:
                    raise GatewayError(
                        "ownership preservation check failed: database owner "
                        f"lost SELECT on {key}"
                    )

    # -- restore database lifecycle ----------------------------------------

    def create_database(self, name: str) -> None:
        validate_database_name(name)
        if not _RESTORE_TEMP_RE.fullmatch(name):
            raise GatewayError(
                "refusing to create a database outside the restore namespace"
            )
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                sql.SQL("CREATE DATABASE {}").format(sql.Identifier(name))
            )

    def terminate_connections(self, dbname: str) -> int:
        validate_database_name(dbname)
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT count(*) FROM pg_stat_activity "
                "WHERE datname = %s AND pid <> pg_backend_pid()",
                (dbname,),
            )
            count = int(cur.fetchone()[0])
            cur.execute(
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
                "WHERE datname = %s AND pid <> pg_backend_pid()",
                (dbname,),
            )
            return count

    def drop_database(self, name: str) -> None:
        validate_database_name(name)
        if name == self.params.dbname:
            raise GatewayError("refusing to drop the live database")
        if not (
            _RESTORE_TEMP_RE.fullmatch(name)
            or _RESTORE_FAILED_RE.fullmatch(name)
        ):
            raise GatewayError(
                "refusing to drop a database outside the restore namespace"
            )
        self.terminate_connections(name)
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                sql.SQL("DROP DATABASE IF EXISTS {}").format(
                    sql.Identifier(name)
                )
            )

    def rename_database(self, old: str, new: str) -> None:
        validate_database_name(old)
        validate_database_name(new)
        live = self.params.dbname
        allowed = (
            (old == live and bool(_RESTORE_PREV_RE.fullmatch(new)))
            or (bool(_RESTORE_TEMP_RE.fullmatch(old)) and new == live)
            or (bool(_RESTORE_PREV_RE.fullmatch(old)) and new == live)
            or (old == live and bool(_RESTORE_FAILED_RE.fullmatch(new)))
        )
        if not allowed:
            raise GatewayError(
                "refusing an unsafe database rename outside the restore flow"
            )
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                sql.SQL("ALTER DATABASE {} RENAME TO {}").format(
                    sql.Identifier(old), sql.Identifier(new)
                )
            )

    def active_transaction_count(self, dbname: str) -> int:
        validate_database_name(dbname)
        with self._connect("postgres") as conn, conn.cursor() as cur:
            cur.execute(
                "SELECT count(*) FROM pg_stat_activity "
                "WHERE datname = %s AND pid <> pg_backend_pid() "
                "AND state IN ('active', 'idle in transaction', "
                "'idle in transaction (aborted)')",
                (dbname,),
            )
            return int(cur.fetchone()[0])

    def wait_for_no_active_transactions(
        self, dbname: str, *, wait_seconds: float = 10.0
    ) -> bool:
        deadline = time.monotonic() + wait_seconds
        while True:
            if self.active_transaction_count(dbname) == 0:
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.25)

    def restore_dump(self, dbname: str, dump_path: Path) -> None:
        validate_database_name(dbname)
        psql = self._tool("psql", settings.PSQL_PATH)
        if not dump_path.is_file():
            raise GatewayError("the database dump file is missing")
        target = self.for_db(dbname)
        self._run_pg_tool(
            psql,
            [
                "--single-transaction",
                "--no-psqlrc",
                "--no-password",
                "--set=ON_ERROR_STOP=1",
                "--file",
                str(dump_path),
            ],
            target,
            timeout=max(self._timeout, 600),
        )

    def migrate_database(self, dbname: str) -> None:
        validate_database_name(dbname)
        env = dict(os.environ)
        for key in _STRIPPED_PG_ENV:
            env.pop(key, None)
        env["DATABASE_URL"] = _url_for_params(self.params, dbname)
        try:
            completed = subprocess.run(
                [sys.executable, "-m", "alembic", "upgrade", "head"],
                cwd=str(BACKEND_ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=max(self._timeout, 600),
                check=False,
            )
        except (subprocess.TimeoutExpired, OSError) as exc:
            raise GatewayError(f"database migration failed: {exc}") from exc
        if completed.returncode != 0:
            detail = (completed.stderr or completed.stdout).strip()
            raise GatewayError(
                f"database migration failed ({completed.returncode}): "
                f"{detail[-1200:]}"
            )

    def revision_is_ancestor(self, from_rev: str, to_rev: str) -> bool:
        """True when ``from_rev`` can be upgraded to ``to_rev``."""
        if from_rev == to_rev:
            return True
        try:
            from alembic.config import Config
            from alembic.script import ScriptDirectory

            config = Config(str(BACKEND_ROOT / "alembic.ini"))
            config.set_main_option(
                "script_location", str(BACKEND_ROOT / "migrations")
            )
            script = ScriptDirectory.from_config(config)
            for revision in script.iterate_revisions(to_rev, "base"):
                if revision.revision == from_rev:
                    return True
        except Exception:  # noqa: BLE001 - unknown revision / missing chain
            return False
        return False

    # -- verification ------------------------------------------------------

    def _foreign_key_violations(self, cur) -> list[dict]:
        cur.execute(
            """
            SELECT con.conname,
                   child.relname AS child_table,
                   parent.relname AS parent_table,
                   array_agg(ca.attname ORDER BY u.ord) AS child_cols,
                   array_agg(pa.attname ORDER BY u.ord) AS parent_cols
            FROM pg_constraint con
            JOIN pg_class child ON child.oid = con.conrelid
            JOIN pg_class parent ON parent.oid = con.confrelid
            JOIN pg_namespace n ON n.oid = con.connamespace
            JOIN LATERAL unnest(con.conkey, con.confkey)
                 WITH ORDINALITY AS u(child_attnum, parent_attnum, ord) ON true
            JOIN pg_attribute ca ON ca.attrelid = con.conrelid
                 AND ca.attnum = u.child_attnum
            JOIN pg_attribute pa ON pa.attrelid = con.confrelid
                 AND pa.attnum = u.parent_attnum
            WHERE con.contype = 'f' AND n.nspname = 'public'
            GROUP BY con.conname, child.relname, parent.relname
            ORDER BY con.conname
            """
        )
        violations: list[dict] = []
        for name, child, parent, child_cols, parent_cols in cur.fetchall():
            child_not_null = sql.SQL(" AND ").join(
                sql.SQL("c.{} IS NOT NULL").format(sql.Identifier(col))
                for col in child_cols
            )
            join = sql.SQL(" AND ").join(
                sql.SQL("p.{} = c.{}").format(
                    sql.Identifier(parent_col), sql.Identifier(child_col)
                )
                for parent_col, child_col in zip(parent_cols, child_cols)
            )
            cur.execute(
                sql.SQL(
                    "SELECT count(*) FROM public.{} c WHERE {} "
                    "AND NOT EXISTS (SELECT 1 FROM public.{} p WHERE {})"
                ).format(
                    sql.Identifier(child),
                    child_not_null,
                    sql.Identifier(parent),
                    join,
                )
            )
            orphans = int(cur.fetchone()[0])
            if orphans:
                violations.append(
                    {
                        "constraint": name,
                        "table": child,
                        "parent": parent,
                        "orphans": orphans,
                    }
                )
        return violations

    def _sequence_mismatches(self, cur) -> list[dict]:
        cur.execute(
            """
            SELECT seq.relname AS sequence_name,
                   tbl.relname AS table_name,
                   att.attname AS column_name,
                   n.nspname AS schema_name
            FROM pg_class seq
            JOIN pg_namespace n ON n.oid = seq.relnamespace
            JOIN pg_depend dep ON dep.objid = seq.oid
                 AND dep.classid = 'pg_class'::regclass
                 AND dep.deptype IN ('a', 'i')
            JOIN pg_class tbl ON tbl.oid = dep.refobjid
            JOIN pg_attribute att ON att.attrelid = tbl.oid
                 AND att.attnum = dep.refobjsubid
            WHERE seq.relkind = 'S' AND n.nspname = 'public'
            ORDER BY seq.relname
            """
        )
        mismatches: list[dict] = []
        for seq_name, table, column, schema in cur.fetchall():
            cur.execute(
                sql.SQL("SELECT last_value, is_called FROM {}").format(
                    sql.Identifier(schema, seq_name)
                )
            )
            last_value, is_called = cur.fetchone()
            cur.execute(
                sql.SQL("SELECT max({}) FROM {}").format(
                    sql.Identifier(column), sql.Identifier(schema, table)
                )
            )
            maximum = cur.fetchone()[0]
            if maximum is None:
                continue
            expected = int(maximum)
            if not is_called:
                expected = max(int(maximum) - 1, 0)
            if int(last_value) < expected:
                mismatches.append(
                    {
                        "sequence": seq_name,
                        "table": table,
                        "column": column,
                        "last_value": int(last_value),
                        "max_value": int(maximum),
                    }
                )
        return mismatches

    def verify_database(
        self,
        dbname: str,
        *,
        expected_tables: dict | None = None,
        required_tables: tuple[str, ...] | None = None,
        compare_fingerprints: bool = True,
    ) -> dict:
        """Read-only integrity verification of one database."""
        validate_database_name(dbname)
        with self._connect(dbname) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT 1")
                cur.execute(
                    "SELECT to_regclass('public.alembic_version') IS NOT NULL"
                )
                if cur.fetchone()[0]:
                    cur.execute(
                        "SELECT version_num FROM public.alembic_version"
                    )
                    row = cur.fetchone()
                    revision = str(row[0]) if row else None
                else:
                    revision = None
                tables_now = set(self._public_tables(cur))
                missing = sorted(
                    set(required_tables or ()) - tables_now
                )
                table_report: dict[str, dict] = {}
                count_mismatches: list[dict] = []
                fingerprint_mismatches: list[dict] = []
                for table in sorted(tables_now):
                    if table == "alembic_version":
                        continue
                    if is_excluded_data_table(table):
                        table_report[table] = {
                            "rows": None,
                            "fingerprint": None,
                            "data_included": False,
                        }
                        cur.execute(
                            sql.SQL("SELECT count(*) FROM {}").format(
                                sql.Identifier("public", table)
                            )
                        )
                        excluded_rows = int(cur.fetchone()[0])
                        if excluded_rows:
                            count_mismatches.append(
                                {
                                    "table": table,
                                    "expected": 0,
                                    "actual": excluded_rows,
                                    "reason": "credential data must not be restored",
                                }
                            )
                        continue
                    entry = self._fingerprint(cur, table)
                    entry["data_included"] = True
                    table_report[table] = entry
                    if expected_tables is not None and table in expected_tables:
                        expected = expected_tables[table]
                        if expected.get("data_included", True):
                            if expected.get("rows") != entry["rows"]:
                                count_mismatches.append(
                                    {
                                        "table": table,
                                        "expected": expected.get("rows"),
                                        "actual": entry["rows"],
                                    }
                                )
                            elif (
                                compare_fingerprints
                                and expected.get("fingerprint")
                                and expected["fingerprint"]
                                != entry["fingerprint"]
                            ):
                                fingerprint_mismatches.append(
                                    {
                                        "table": table,
                                        "expected": expected.get(
                                            "fingerprint"
                                        ),
                                        "actual": entry["fingerprint"],
                                    }
                                )
                fk_violations = self._foreign_key_violations(cur)
                sequence_mismatches = self._sequence_mismatches(cur)
        return {
            "database": dbname,
            "connected": True,
            "schema_revision": revision,
            "missing_tables": missing,
            "tables": table_report,
            "count_mismatches": count_mismatches,
            "fingerprint_mismatches": fingerprint_mismatches,
            "foreign_key_violations": fk_violations,
            "sequence_mismatches": sequence_mismatches,
        }


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()
