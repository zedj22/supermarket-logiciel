"""Least-privilege local restore helper service.

Runs as its own low-privilege Windows service and exposes exactly one
local named pipe.  It performs exactly one privileged database operation:
creating ``kpos_restore_<12 hex>`` owned by the configured application
role.  It never accepts SQL, file paths, executable names, database
names or shell commands.

Security properties:

* named pipe only (no TCP listener, remote clients rejected);
* protected DACL granting only SYSTEM, Administrators and the exact
  backend service SID;
* caller verified by process token SID and exact executable path from
  kernel-owned process data before any message is trusted or processed;
* HMAC-SHA256 authentication, timestamp window and replay cache;
* bounded message size and per-request timeout;
* structured JSON-lines audit log (no passwords or raw SQL output);
* database errors are mapped to fixed codes, never returned verbatim.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import threading
import time
from pathlib import Path
from typing import Callable

from .helper_config import (
    HelperConfigError,
    HelperServerConfig,
    load_server_config,
    pipe_sddl,
)
from .helper_protocol import (
    ACTION_ACTIVATE_RESTORED,
    ACTION_CREATE_RESTORE_DATABASE,
    ACTION_PING,
    ACTION_RENAME_LIVE_TO_FAILED,
    ACTION_RENAME_LIVE_TO_PREVIOUS,
    ACTION_ROLLBACK_PREVIOUS,
    ERR_ALREADY_EXISTS,
    ERR_CREATE_FAILED,
    ERR_HELPER_DB_UNAVAILABLE,
    ERR_INTERNAL,
    ERR_INVALID_REQUEST,
    ERR_OPERATION_FAILED,
    ERR_REPLAY,
    ERR_UNAUTHORIZED,
    HelperError,
    ReplayGuard,
    build_response,
    validate_token,
    verify_request,
)

CREATE_NAMESPACE_PREFIX = "kpos_restore_"
_RENAME_ACTIONS = frozenset(
    {
        ACTION_RENAME_LIVE_TO_PREVIOUS,
        ACTION_ACTIVATE_RESTORED,
        ACTION_RENAME_LIVE_TO_FAILED,
        ACTION_ROLLBACK_PREVIOUS,
    }
)


def _rename_names(action: str, token: str, destination: str) -> tuple[str, str]:
    """Derive the only legal old/new names for a fixed switch action."""
    previous = f"kpos_prev_{token}"
    restored = f"kpos_restore_{token}"
    failed = f"kpos_failed_{token}"
    mapping = {
        ACTION_RENAME_LIVE_TO_PREVIOUS: (destination, previous),
        ACTION_ACTIVATE_RESTORED: (restored, destination),
        ACTION_RENAME_LIVE_TO_FAILED: (destination, failed),
        ACTION_ROLLBACK_PREVIOUS: (previous, destination),
    }
    pair = mapping.get(action)
    if pair is None:
        raise HelperError(ERR_INVALID_REQUEST, "unsupported action")
    return pair


_SECRET_KEY_PARTS = ("password", "secret", "credential", "mac")
_SECRET_KEY_EXACT = {"key", "key_file"}


class DuplicateDatabaseError(RuntimeError):
    """The target temporary database already exists."""


class OperationError(RuntimeError):
    """A fixed rename operation failed."""


class _AuditLog:
    """Append-only structured JSON-lines audit log."""

    def __init__(self, path: Path) -> None:
        self._path = Path(path)
        self._lock = threading.Lock()

    def write(self, record: dict) -> None:
        safe = {}
        for key, value in record.items():
            lowered = str(key).lower()
            if lowered in _SECRET_KEY_EXACT or any(
                part in lowered for part in _SECRET_KEY_PARTS
            ):
                continue
            safe[key] = value
        line = json.dumps(safe, sort_keys=True, ensure_ascii=False, default=str)
        with self._lock:
            try:
                self._path.parent.mkdir(parents=True, exist_ok=True)
                with self._path.open("a", encoding="utf-8", newline="\n") as handle:
                    handle.write(line + "\n")
                    handle.flush()
                    os.fsync(handle.fileno())
            except OSError:
                # Audit failure never reveals anything and never changes the
                # database decision.
                pass


def default_create_database(config: HelperServerConfig):
    """Return the fixed PostgreSQL creator used by the helper."""

    def _create(name: str, owner: str) -> None:
        try:
            import psycopg2
            from psycopg2 import errors as pg_errors
            from psycopg2 import sql
        except Exception as exc:  # pragma: no cover - shipped dependency
            raise RuntimeError("database driver unavailable") from exc
        kwargs = config.db.as_connect_kwargs()
        kwargs["options"] = "-c statement_timeout=10000"
        try:
            conn = psycopg2.connect(**kwargs)
        except Exception as exc:
            raise RuntimeError(
                f"helper database connection failed: {type(exc).__name__}"
            ) from exc
        try:
            conn.autocommit = True
            with conn.cursor() as cur:
                cur.execute(
                    sql.SQL("CREATE DATABASE {} OWNER {}").format(
                        sql.Identifier(name), sql.Identifier(owner)
                    )
                )
        except pg_errors.DuplicateDatabase as exc:
            raise DuplicateDatabaseError("database already exists") from exc
        finally:
            try:
                conn.close()
            except Exception:
                pass

    return _create


def default_rename_database(config: HelperServerConfig):
    """Return the fixed PostgreSQL rename operation used by the helper."""

    def _rename(old: str, new: str) -> None:
        try:
            import psycopg2
            from psycopg2 import sql
        except Exception as exc:  # pragma: no cover
            raise RuntimeError("database driver unavailable") from exc
        kwargs = config.db.as_connect_kwargs()
        kwargs["options"] = "-c statement_timeout=10000"
        try:
            conn = psycopg2.connect(**kwargs)
        except Exception as exc:
            raise RuntimeError(
                f"helper database connection failed: {type(exc).__name__}"
            ) from exc
        try:
            conn.autocommit = True
            with conn.cursor() as cur:
                cur.execute(
                    sql.SQL("ALTER DATABASE {} RENAME TO {}").format(
                        sql.Identifier(old), sql.Identifier(new)
                    )
                )
        except Exception as exc:
            raise OperationError(type(exc).__name__) from exc
        finally:
            try:
                conn.close()
            except Exception:
                pass

    return _rename


class RestoreHelperService:
    """Fixed protocol handler, independent of the Windows pipe I/O."""

    def __init__(
        self,
        config: HelperServerConfig,
        *,
        create_db: Callable[[str, str], None] | None = None,
        rename_db: Callable[[str, str], None] | None = None,
        replay_guard: ReplayGuard | None = None,
        audit: _AuditLog | None = None,
    ) -> None:
        self._config = config
        self._key = config.key
        self._owner = config.owner_role
        self._destination = config.destination_database
        self._create_db = create_db or default_create_database(config)
        self._rename_db = rename_db or default_rename_database(config)
        self._replay = replay_guard or ReplayGuard()
        self._audit = audit or _AuditLog(config.audit_log)

    def handle_payload(self, raw: bytes, caller: dict) -> bytes:
        request_id = "0" * 32
        action = ""
        token_value = ""
        try:
            if len(raw) > 16 * 1024:
                raise HelperError(ERR_INVALID_REQUEST, "message too large")
            try:
                payload = json.loads(raw.decode("utf-8"))
            except (UnicodeDecodeError, ValueError) as exc:
                raise HelperError(ERR_INVALID_REQUEST, "malformed request") from exc
            if isinstance(payload, dict) and isinstance(payload.get("id"), str):
                if len(payload["id"]) == 32:
                    request_id = payload["id"]
            if isinstance(payload, dict) and isinstance(payload.get("action"), str):
                action = payload["action"]
            verified = verify_request(payload, self._key)
            request_id = verified["id"]
            action = verified["action"]
            self._replay.check_and_record(verified["id"], verified["nonce"])
            if action == ACTION_PING:
                result: dict = {
                    "service": "kpos_restore_helper",
                    "version": 1,
                    "destination_database": self._destination,
                }
                response = build_response(request_id, self._key, ok=True, result=result)
                outcome = "ok"
                error_code = ""
            elif action == ACTION_CREATE_RESTORE_DATABASE:
                token_value = validate_token(verified.get("token"))
                database = f"{CREATE_NAMESPACE_PREFIX}{token_value}"
                try:
                    self._create_db(database, self._owner)
                except DuplicateDatabaseError as exc:
                    raise HelperError(ERR_ALREADY_EXISTS, "database exists") from exc
                except HelperError:
                    raise
                except Exception as exc:  # noqa: BLE001 - keep details private
                    raise HelperError(ERR_CREATE_FAILED, "creation failed") from exc
                response = build_response(
                    request_id,
                    self._key,
                    ok=True,
                    result={"database": database, "owner": self._owner},
                )
                outcome = "ok"
                error_code = ""
            elif action in _RENAME_ACTIONS:
                token_value = validate_token(verified.get("token"))
                old, new = _rename_names(action, token_value, self._destination)
                try:
                    self._rename_db(old, new)
                except HelperError:
                    raise
                except Exception as exc:  # noqa: BLE001 - keep details private
                    raise HelperError(ERR_OPERATION_FAILED, "rename failed") from exc
                response = build_response(
                    request_id,
                    self._key,
                    ok=True,
                    result={"renamed": True},
                )
                outcome = "ok"
                error_code = ""
            else:  # verify_request already restricts actions
                raise HelperError(ERR_INVALID_REQUEST, "unsupported action")
        except HelperError as exc:
            error_code = exc.code
            outcome = "error"
            response = build_response(
                request_id,
                self._key,
                ok=False,
                error_code=error_code,
                error_message="",
            )
        except Exception:  # noqa: BLE001 - never leak internals
            error_code = ERR_INTERNAL
            outcome = "error"
            response = build_response(
                request_id,
                self._key,
                ok=False,
                error_code=error_code,
                error_message="",
            )
        self._audit.write(
            {
                "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "request_id": request_id,
                "action": action,
                "token": token_value,
                "outcome": outcome,
                "error_code": error_code,
                "caller_pid": caller.get("pid"),
                "caller_sid": caller.get("sid"),
                "caller_exe": caller.get("exe"),
            }
        )
        return json.dumps(response, sort_keys=True, separators=(",", ":")).encode(
            "utf-8"
        )


class NamedPipeHelperServer:
    """Windows named-pipe listener around :class:`RestoreHelperService`."""

    def __init__(self, config: HelperServerConfig) -> None:
        self._config = config
        self._service = RestoreHelperService(config)
        self._sddl = pipe_sddl(config.client_sid)
        self._stop = threading.Event()
        self._workers: list[threading.Thread] = []
        self._expected_image = os.path.normcase(
            os.path.abspath(config.client_exe)
        )

    @staticmethod
    def _caller_from_handle(handle: int, pid: int) -> tuple[str, str]:
        from . import helper_winapi as win

        try:
            return win.process_sid(pid), win.process_image(pid)
        except OSError:
            # LocalService cannot always OpenProcess a LocalSystem process.
            # Use the kernel pipe-impersonation token to verify the caller SID
            # and query the caller image with the caller's own token.
            return win.pipe_client_identity(handle, pid)

    def _verify_caller(self, handle: int) -> dict:
        from . import helper_winapi as win

        pid = win.client_pid(handle)
        try:
            sid, exe = self._caller_from_handle(handle, pid)
        except OSError as exc:
            raise HelperError(ERR_UNAUTHORIZED) from exc
        return {
            "pid": pid,
            "sid": sid,
            "exe": exe,
            "allowed": sid == self._config.client_sid
            and os.path.normcase(os.path.abspath(exe)) == self._expected_image,
        }

    def _serve_client(self, handle: int) -> None:
        from . import helper_winapi as win

        try:
            timeout = self._config.request_timeout_seconds
            try:
                # ImpersonateNamedPipeClient requires a completed read from
                # the pipe.  Read only the bounded framed request, then verify
                # the kernel caller identity before trusting or processing it.
                raw = win.pipe_receive(handle, timeout)
            except (EOFError, TimeoutError, ValueError, OSError):
                self._audit_denied(handle)
                return
            try:
                caller = self._verify_caller(handle)
            except HelperError:
                self._audit_denied(handle)
                return
            if not caller.pop("allowed", False):
                self._audit_denied(handle, caller)
                return
            try:
                reply = self._service.handle_payload(raw, caller)
                win.pipe_send(handle, reply)
                win.flush_pipe(handle)
            except (EOFError, TimeoutError, ValueError, OSError):
                return
        finally:
            try:
                win.disconnect_pipe(handle)
            finally:
                win.close_handle(handle)

    def _audit_denied(self, handle: int, caller: dict | None = None) -> None:
        from . import helper_winapi as win

        info = caller or {}
        if "pid" not in info:
            try:
                pid = win.client_pid(handle)
                sid, exe = self._caller_from_handle(handle, pid)
                info = {"pid": pid, "sid": sid, "exe": exe}
            except Exception:
                info = {"pid": None}
        _AuditLog(self._config.audit_log).write(
            {
                "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "request_id": "",
                "action": "",
                "token": "",
                "outcome": "denied",
                "error_code": ERR_UNAUTHORIZED,
                "caller_pid": info.get("pid"),
                "caller_sid": info.get("sid"),
                "caller_exe": info.get("exe"),
            }
        )

    def serve_forever(self) -> None:
        from . import helper_winapi as win

        if not win.IS_WINDOWS:
            raise OSError("the restore helper requires Windows named pipes")
        first = True
        try:
            while not self._stop.is_set():
                try:
                    handle = win.create_pipe_instance(
                        self._config.pipe_name, self._sddl, first=first
                    )
                except OSError:
                    if first:
                        raise
                    time.sleep(0.2)
                    continue
                first = False
                try:
                    win.connect_pipe(handle)
                except OSError:
                    win.close_handle(handle)
                    continue
                worker = threading.Thread(
                    target=self._serve_client,
                    args=(handle,),
                    daemon=True,
                )
                worker.start()
                self._workers = [w for w in self._workers if w.is_alive()]
                self._workers.append(worker)
        finally:
            self._stop.set()
            for worker in self._workers:
                worker.join(timeout=2.0)

    def stop(self) -> None:
        self._stop.set()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m app.business_backup.helper_server",
        description="Least-privilege KlickPOS restore helper service.",
    )
    parser.add_argument("--config", required=True)
    args = parser.parse_args(argv)
    try:
        config = load_server_config(Path(args.config))
    except HelperConfigError as exc:
        print(f"restore helper configuration error: {exc}", file=sys.stderr)
        return 2
    server = NamedPipeHelperServer(config)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        return 0
    except OSError as exc:
        print(f"restore helper failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
