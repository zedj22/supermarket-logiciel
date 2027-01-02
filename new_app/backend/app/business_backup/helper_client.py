"""Client for the local least-privilege restore helper.

The backend uses this client only when its own database role cannot
create the isolated temporary restore database.  The client:

* reads a secret-free client configuration plus a per-install key file;
* verifies the helper server process identity (exact executable path)
  and authenticates the response with HMAC-SHA256;
* bounds every call with a timeout;
* sends only a fixed action and a 12-hex restore token — never SQL,
  database names, paths or credentials;
* fails closed with a safe error code when the helper is unavailable.
"""

from __future__ import annotations

import json
import os
import queue
import re
import threading
from pathlib import Path
from typing import Any

from .helper_config import (
    HelperClientConfig,
    HelperConfigError,
    load_client_config,
)
from .helper_protocol import (
    ACTION_ACTIVATE_RESTORED,
    ACTION_CREATE_RESTORE_DATABASE,
    ACTION_PING,
    ACTION_RENAME_LIVE_TO_FAILED,
    ACTION_RENAME_LIVE_TO_PREVIOUS,
    ACTION_ROLLBACK_PREVIOUS,
    ERR_HELPER_TIMEOUT,
    ERR_HELPER_UNAVAILABLE,
    ERR_INVALID_REQUEST,
    ERR_INTERNAL,
    HelperError,
    build_request,
    validate_token,
    verify_response,
)


class RestoreHelperClient:
    """Authenticated, timeout-bounded client for one helper configuration."""

    def __init__(self, config: HelperClientConfig) -> None:
        self._config = config
        self._key = config.key

    @property
    def pipe_name(self) -> str:
        return self._config.pipe_name

    def ping(self) -> dict:
        return self._call(ACTION_PING)

    def create_restore_database(self, token: str) -> dict:
        validate_token(token)
        return self._call(ACTION_CREATE_RESTORE_DATABASE, token=token)

    def rename_for_restore(self, old: str, new: str, live_dbname: str) -> dict:
        """Perform one fixed restore-switch rename through the helper.

        Only the four namespace transitions are accepted.  The helper
        re-derives and re-validates the real names from its own protected
        configuration; only a validated 12-hex token is sent.
        """
        previous = re.compile(r"^kpos_prev_([0-9a-f]{12})$")
        restored = re.compile(r"^kpos_restore_([0-9a-f]{12})$")
        failed = re.compile(r"^kpos_failed_([0-9a-f]{12})$")
        match_prev = previous.fullmatch(new or "")
        match_rest = restored.fullmatch(old or "")
        match_prev_old = previous.fullmatch(old or "")
        match_failed = failed.fullmatch(new or "")
        if old == live_dbname and match_prev:
            action = ACTION_RENAME_LIVE_TO_PREVIOUS
            token = match_prev.group(1)
        elif match_rest and new == live_dbname:
            action = ACTION_ACTIVATE_RESTORED
            token = match_rest.group(1)
        elif old == live_dbname and match_failed:
            action = ACTION_RENAME_LIVE_TO_FAILED
            token = match_failed.group(1)
        elif match_prev_old and new == live_dbname:
            action = ACTION_ROLLBACK_PREVIOUS
            token = match_prev_old.group(1)
        else:
            raise HelperError(ERR_INVALID_REQUEST, "unsafe rename request")
        validate_token(token)
        return self._call(action, token=token)

    def _call(self, action: str, *, token: str | None = None) -> dict:
        request = build_request(action, self._key, token=token)
        request_id = request["id"]
        raw = json.dumps(request, sort_keys=True, separators=(",", ":")).encode(
            "utf-8"
        )
        timeout = float(self._config.timeout_seconds)
        result: queue.Queue[tuple[str, Any]] = queue.Queue(maxsize=1)

        def worker() -> None:
            try:
                result.put(("ok", self._exchange(raw, request_id, timeout)))
            except BaseException as exc:  # noqa: BLE001 - passed to caller
                result.put(("err", exc))

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        try:
            kind, value = result.get(timeout=timeout + 1.0)
        except queue.Empty as exc:
            raise HelperError(ERR_HELPER_TIMEOUT) from exc
        if kind == "err":
            if isinstance(value, HelperError):
                raise value
            raise HelperError(ERR_HELPER_UNAVAILABLE) from value
        return value

    def _exchange(self, raw: bytes, request_id: str, timeout: float) -> dict:
        from . import helper_winapi as win

        if not win.IS_WINDOWS:
            raise HelperError(ERR_HELPER_UNAVAILABLE)
        try:
            handle = win.open_pipe_client(self._config.pipe_name, timeout)
        except (OSError, TimeoutError) as exc:
            raise HelperError(ERR_HELPER_UNAVAILABLE) from exc
        try:
            try:
                pid = win.server_pid(handle)
                image = win.process_image(pid)
            except OSError as exc:
                raise HelperError(ERR_HELPER_UNAVAILABLE) from exc
            expected = os.path.normcase(os.path.abspath(self._config.server_exe))
            if os.path.normcase(os.path.abspath(image)) != expected:
                raise HelperError(ERR_HELPER_UNAVAILABLE)
            try:
                win.pipe_send(handle, raw)
                reply_raw = win.pipe_receive(handle, timeout)
            except TimeoutError as exc:
                raise HelperError(ERR_HELPER_TIMEOUT) from exc
            except (OSError, EOFError, ValueError) as exc:
                raise HelperError(ERR_HELPER_UNAVAILABLE) from exc
        finally:
            win.close_handle(handle)
        try:
            reply = json.loads(reply_raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise HelperError(ERR_HELPER_UNAVAILABLE) from exc
        verified = verify_response(reply, self._key, expected_id=request_id)
        if not verified.get("ok"):
            code = verified.get("error_code")
            if not isinstance(code, str) or not code:
                code = ERR_INTERNAL
            raise HelperError(code)
        result = verified.get("result")
        if not isinstance(result, dict):
            raise HelperError(ERR_HELPER_UNAVAILABLE)
        return result


def default_client_config_path(settings_obj: Any) -> Path:
    raw = (getattr(settings_obj, "RESTORE_HELPER_CLIENT_CONFIG", "") or "").strip()
    if raw:
        path = Path(raw)
        if not path.is_absolute():
            root = (
                Path(settings_obj.DATA_DIR)
                if getattr(settings_obj, "DATA_DIR", "")
                else Path(__file__).resolve().parents[2]
            )
            path = root / path
        return path
    data_dir = (getattr(settings_obj, "DATA_DIR", "") or "").strip()
    if data_dir:
        return Path(data_dir) / "config" / "restore_helper_client.json"
    return Path(__file__).resolve().parents[2] / "config" / "restore_helper_client.json"


def load_configured_client(settings_obj: Any) -> RestoreHelperClient | None:
    """Return a client when the helper is enabled, else ``None``.

    Enabled but misconfigured/unreadable always raises
    ``HelperError(ERR_HELPER_UNAVAILABLE)`` — fail closed.
    """
    if not bool(getattr(settings_obj, "RESTORE_HELPER_ENABLED", False)):
        return None
    try:
        config = load_client_config(default_client_config_path(settings_obj))
        return RestoreHelperClient(config)
    except (HelperConfigError, OSError, ValueError) as exc:
        raise HelperError(ERR_HELPER_UNAVAILABLE) from exc
