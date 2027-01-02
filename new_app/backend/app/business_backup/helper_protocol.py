"""Authenticated protocol for the local least-privilege restore helper.

The helper exposes exactly two fixed actions over a Windows named pipe:
``ping`` and ``create_restore_database``.  A request carries a random
request id, nonce and timestamp plus an HMAC-SHA256 tag computed with the
per-install client key.  The helper never accepts SQL, database names,
paths, executable names or arbitrary commands.

Only tokens matching the restore namespace (12 lowercase hexadecimal
characters) are accepted; the helper prepends ``kpos_restore_`` itself and
uses a fixed owner role from its protected configuration.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import re
import secrets
import threading
import time
from typing import Any

PROTOCOL_VERSION = 1
ACTION_PING = "ping"
ACTION_CREATE_RESTORE_DATABASE = "create_restore_database"
# Fixed, namespace-scoped switch steps.  PostgreSQL requires CREATEDB to
# rename a database, so the least-privilege helper performs the four fixed
# renames of the restore switch.  Names are derived only from the
# validated token and the helper's configured destination database.
ACTION_RENAME_LIVE_TO_PREVIOUS = "rename_live_to_previous"
ACTION_ACTIVATE_RESTORED = "activate_restored"
ACTION_RENAME_LIVE_TO_FAILED = "rename_live_to_failed"
ACTION_ROLLBACK_PREVIOUS = "rollback_previous"
TOKEN_ACTIONS = frozenset(
    {
        ACTION_CREATE_RESTORE_DATABASE,
        ACTION_RENAME_LIVE_TO_PREVIOUS,
        ACTION_ACTIVATE_RESTORED,
        ACTION_RENAME_LIVE_TO_FAILED,
        ACTION_ROLLBACK_PREVIOUS,
    }
)
ACTIONS = frozenset({ACTION_PING}) | TOKEN_ACTIONS

TOKEN_RE = re.compile(r"^[0-9a-f]{12}$")
PIPE_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
SID_RE = re.compile(r"^S-1-\d+(?:-\d+)*$")
ROLE_RE = re.compile(r"^[a-z][a-z0-9_]{0,62}$")
REQUEST_ID_RE = re.compile(r"^[0-9a-f]{32}$")
NONCE_RE = re.compile(r"^[0-9a-f]{32}$")

MAX_MESSAGE_BYTES = 16 * 1024
MAX_CLOCK_SKEW_SECONDS = 90
REPLAY_TTL_SECONDS = 180

# Fixed, operator-safe error codes.  Detailed database errors stay in the
# helper audit log and are never sent to the API or UI.
ERR_INVALID_REQUEST = "INVALID_REQUEST"
ERR_UNAUTHORIZED = "UNAUTHORIZED"
ERR_REPLAY = "REPLAY"
ERR_UNSUPPORTED_VERSION = "UNSUPPORTED_VERSION"
ERR_CREATE_FAILED = "CREATE_FAILED"
ERR_OPERATION_FAILED = "OPERATION_FAILED"
ERR_ALREADY_EXISTS = "ALREADY_EXISTS"
ERR_HELPER_DB_UNAVAILABLE = "HELPER_DB_UNAVAILABLE"
ERR_INTERNAL = "INTERNAL"
#: Client-side safe codes (the helper never sends these).
ERR_HELPER_UNAVAILABLE = "HELPER_UNAVAILABLE"
ERR_HELPER_TIMEOUT = "HELPER_TIMEOUT"


class HelperError(RuntimeError):
    """A safe error from the helper protocol or client."""

    def __init__(self, code: str, message: str = "") -> None:
        self.code = code
        super().__init__(message or code)


def validate_token(token: Any) -> str:
    if not isinstance(token, str) or not TOKEN_RE.fullmatch(token):
        raise HelperError(ERR_INVALID_REQUEST, "invalid restore token")
    return token


def validate_pipe_name(name: Any) -> str:
    if not isinstance(name, str) or not PIPE_NAME_RE.fullmatch(name):
        raise HelperError(ERR_INVALID_REQUEST, "invalid helper pipe name")
    return name


def validate_sid(sid: Any) -> str:
    if not isinstance(sid, str) or not SID_RE.fullmatch(sid):
        raise HelperError(ERR_INVALID_REQUEST, "invalid Windows SID")
    return sid


def validate_role(role: Any) -> str:
    if not isinstance(role, str) or not ROLE_RE.fullmatch(role):
        raise HelperError(ERR_INVALID_REQUEST, "invalid owner role")
    return role


def _canonical(payload: dict[str, Any]) -> bytes:
    body = {key: value for key, value in payload.items() if key != "mac"}
    return json.dumps(
        body, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")


def _mac(key: bytes, payload: dict[str, Any]) -> str:
    return hmac.new(key, _canonical(payload), hashlib.sha256).hexdigest()


def build_request(
    action: str,
    key: bytes,
    *,
    token: str | None = None,
    now: float | None = None,
    request_id: str | None = None,
    nonce: str | None = None,
) -> dict[str, Any]:
    if action not in ACTIONS:
        raise HelperError(ERR_INVALID_REQUEST, "unsupported helper action")
    payload: dict[str, Any] = {
        "version": PROTOCOL_VERSION,
        "id": request_id or secrets.token_hex(16),
        "action": action,
        "nonce": nonce or secrets.token_hex(16),
        "timestamp": int(time.time() if now is None else now),
    }
    if action in TOKEN_ACTIONS:
        payload["token"] = validate_token(token)
    payload["mac"] = _mac(key, payload)
    return payload


def verify_request(
    payload: Any, key: bytes, *, now: float | None = None
) -> dict[str, Any]:
    """Validate structure, authenticate and check action-specific fields.

    Timestamp/nonce replay checks are separate (``ReplayGuard``) so callers
    can authenticate before recording the nonce.
    """
    if not isinstance(payload, dict):
        raise HelperError(ERR_INVALID_REQUEST, "request must be an object")
    allowed = {"version", "id", "action", "nonce", "timestamp", "mac"}
    if payload.get("action") in TOKEN_ACTIONS:
        allowed.add("token")
    if set(payload) - allowed:
        raise HelperError(ERR_INVALID_REQUEST, "unexpected request field")
    if payload.get("version") != PROTOCOL_VERSION:
        raise HelperError(ERR_UNSUPPORTED_VERSION, "unsupported protocol version")
    if not isinstance(payload.get("id"), str) or not REQUEST_ID_RE.fullmatch(
        payload["id"]
    ):
        raise HelperError(ERR_INVALID_REQUEST, "invalid request id")
    if not isinstance(payload.get("nonce"), str) or not NONCE_RE.fullmatch(
        payload["nonce"]
    ):
        raise HelperError(ERR_INVALID_REQUEST, "invalid nonce")
    action = payload.get("action")
    if action not in ACTIONS:
        raise HelperError(ERR_INVALID_REQUEST, "unsupported helper action")
    timestamp = payload.get("timestamp")
    if not isinstance(timestamp, int) or isinstance(timestamp, bool):
        raise HelperError(ERR_INVALID_REQUEST, "invalid timestamp")
    mac = payload.get("mac")
    if not isinstance(mac, str) or len(mac) != 64:
        raise HelperError(ERR_UNAUTHORIZED, "not authenticated")
    expected = _mac(key, payload)
    if not hmac.compare_digest(mac, expected):
        raise HelperError(ERR_UNAUTHORIZED, "not authenticated")
    current = time.time() if now is None else now
    if abs(current - timestamp) > MAX_CLOCK_SKEW_SECONDS:
        raise HelperError(ERR_REPLAY, "stale request")
    if action in TOKEN_ACTIONS:
        validate_token(payload.get("token"))
    return payload


def build_response(
    request_id: str,
    key: bytes,
    *,
    ok: bool,
    result: dict[str, Any] | None = None,
    error_code: str | None = None,
    error_message: str | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "version": PROTOCOL_VERSION,
        "id": request_id,
        "ok": bool(ok),
        "result": result or {},
        "error_code": error_code,
        "error_message": error_message or "",
    }
    payload["mac"] = _mac(key, payload)
    return payload


def verify_response(
    payload: Any, key: bytes, *, expected_id: str
) -> dict[str, Any]:
    if not isinstance(payload, dict):
        raise HelperError(ERR_UNAUTHORIZED, "invalid helper response")
    if payload.get("version") != PROTOCOL_VERSION:
        raise HelperError(ERR_UNSUPPORTED_VERSION, "unsupported response version")
    if payload.get("id") != expected_id:
        raise HelperError(ERR_UNAUTHORIZED, "response id mismatch")
    mac = payload.get("mac")
    if not isinstance(mac, str) or not hmac.compare_digest(mac, _mac(key, payload)):
        raise HelperError(ERR_UNAUTHORIZED, "helper response not authenticated")
    return payload


class ReplayGuard:
    """In-memory nonce/request-id cache with bounded lifetime."""

    def __init__(self, ttl_seconds: int = REPLAY_TTL_SECONDS) -> None:
        self._ttl = ttl_seconds
        self._seen: dict[tuple[str, str], float] = {}
        self._lock = threading.Lock()

    def check_and_record(self, request_id: str, nonce: str) -> None:
        now = time.time()
        with self._lock:
            expired = [
                key
                for key, expires in self._seen.items()
                if expires <= now
            ]
            for key in expired:
                self._seen.pop(key, None)
            key = (request_id, nonce)
            if key in self._seen:
                raise HelperError(ERR_REPLAY, "replayed request")
            self._seen[key] = now + self._ttl
