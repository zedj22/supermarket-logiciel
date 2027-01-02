"""Configuration loading and validation for the local restore helper.

Two files keep the two trust domains apart:

* **client config** (readable by the backend service account):
  ``{"pipe_name", "key_file", "server_exe"}``.  It carries no database
  credentials.
* **server config** (readable only by the helper service account,
  SYSTEM and Administrators): named pipe name, expected client SID/exe,
  fixed owner role and the helper PostgreSQL credentials.  It is never
  readable by the backend service account.

Both files are small JSON objects with strict field validation.  Secrets
are never placed in error messages.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .helper_protocol import (
    HelperError,
    validate_pipe_name,
    validate_role,
    validate_sid,
)

CLIENT_CONFIG_ENV = "RESTORE_HELPER_CLIENT_CONFIG"
DEFAULT_PIPE_NAME = "kpos_restore_helper"
DEFAULT_HELPER_ROLE = "kpos_restore_helper"
DEFAULT_OWNER_ROLE = "app_user"

_HOST_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,255}$")
_KEY_HEX_RE = re.compile(r"^[0-9a-f]{64}$")


class HelperConfigError(RuntimeError):
    """The helper configuration is missing or invalid (fail closed)."""


def _checked(value, validator, label: str):
    try:
        return validator(value)
    except HelperError as exc:
        raise HelperConfigError(f"invalid helper configuration: {label}") from exc


def read_key_file(path: Path) -> bytes:
    try:
        raw = Path(path).read_text(encoding="utf-8").strip()
    except OSError as exc:
        raise HelperConfigError("helper key file cannot be read") from exc
    if not _KEY_HEX_RE.fullmatch(raw):
        raise HelperConfigError("helper key file is invalid")
    return bytes.fromhex(raw)


@dataclass(frozen=True)
class HelperClientConfig:
    pipe_name: str
    key_file: Path
    server_exe: str
    timeout_seconds: int = 20

    @property
    def key(self) -> bytes:
        return read_key_file(self.key_file)


def load_client_config(path: Path) -> HelperClientConfig:
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise HelperConfigError("helper client configuration is unavailable") from exc
    if not isinstance(data, dict):
        raise HelperConfigError("helper client configuration is invalid")
    pipe_name = _checked(data.get("pipe_name"), validate_pipe_name, "pipe name")
    key_file_raw = data.get("key_file")
    if not isinstance(key_file_raw, str) or not key_file_raw.strip():
        raise HelperConfigError("helper client key file is not configured")
    server_exe = data.get("server_exe")
    if not isinstance(server_exe, str) or not server_exe.strip():
        raise HelperConfigError("helper server executable is not configured")
    timeout = data.get("timeout_seconds", 20)
    if not isinstance(timeout, int) or isinstance(timeout, bool) or not 1 <= timeout <= 120:
        raise HelperConfigError("helper timeout is invalid")
    return HelperClientConfig(
        pipe_name=pipe_name,
        key_file=Path(key_file_raw),
        server_exe=str(Path(server_exe)),
        timeout_seconds=timeout,
    )


@dataclass(frozen=True)
class HelperDbConfig:
    host: str
    port: int
    dbname: str
    user: str
    password: str

    def as_connect_kwargs(self) -> dict[str, Any]:
        return {
            "host": self.host,
            "port": self.port,
            "dbname": self.dbname,
            "user": self.user,
            "password": self.password,
            "connect_timeout": 5,
            "application_name": "kpos_restore_helper",
        }


@dataclass(frozen=True)
class HelperServerConfig:
    pipe_name: str
    client_key_file: Path
    client_sid: str
    client_exe: str
    owner_role: str
    destination_database: str
    audit_log: Path
    db: HelperDbConfig
    request_timeout_seconds: int = 15

    @property
    def key(self) -> bytes:
        return read_key_file(self.client_key_file)


def load_server_config(path: Path) -> HelperServerConfig:
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise HelperConfigError("helper server configuration is unavailable") from exc
    if not isinstance(data, dict):
        raise HelperConfigError("helper server configuration is invalid")
    pipe_name = _checked(data.get("pipe_name"), validate_pipe_name, "pipe name")
    client_sid = _checked(data.get("client_sid"), validate_sid, "client SID")
    owner_role = _checked(data.get("owner_role"), validate_role, "owner role")
    destination_database = data.get("destination_database")
    if not isinstance(destination_database, str) or not re.fullmatch(
        r"[a-z][a-z0-9_]{0,62}", destination_database
    ):
        raise HelperConfigError("helper destination database is invalid")
    key_file_raw = data.get("client_key_file")
    audit_raw = data.get("audit_log")
    client_exe = data.get("client_exe")
    if not all(
        isinstance(v, str) and v.strip()
        for v in (key_file_raw, audit_raw, client_exe)
    ):
        raise HelperConfigError("helper server paths are incomplete")
    db_raw = data.get("db")
    if not isinstance(db_raw, dict):
        raise HelperConfigError("helper database configuration is missing")
    host = db_raw.get("host")
    port = db_raw.get("port")
    dbname = db_raw.get("dbname")
    user = db_raw.get("user")
    password = db_raw.get("password")
    if not isinstance(host, str) or not _HOST_RE.fullmatch(host):
        raise HelperConfigError("helper database host is invalid")
    if not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
        raise HelperConfigError("helper database port is invalid")
    if not isinstance(dbname, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,62}", dbname):
        raise HelperConfigError("helper database name is invalid")
    if not isinstance(user, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,62}", user):
        raise HelperConfigError("helper database user is invalid")
    if not isinstance(password, str) or not password:
        raise HelperConfigError("helper database credential is missing")
    timeout = data.get("request_timeout_seconds", 15)
    if not isinstance(timeout, int) or isinstance(timeout, bool) or not 1 <= timeout <= 60:
        raise HelperConfigError("helper request timeout is invalid")
    return HelperServerConfig(
        pipe_name=pipe_name,
        client_key_file=Path(key_file_raw),
        client_sid=client_sid,
        client_exe=str(Path(client_exe)),
        owner_role=owner_role,
        destination_database=destination_database,
        audit_log=Path(audit_raw),
        db=HelperDbConfig(
            host=host,
            port=port,
            dbname=dbname,
            user=user,
            password=password,
        ),
        request_timeout_seconds=timeout,
    )


def pipe_sddl(client_sid: str) -> str:
    """Protected DACL for the helper named pipe.

    Grants SYSTEM and Builtin Administrators full control plus exactly the
    configured backend service SID read/write access (0x12019b =
    FILE_GENERIC_READ | FILE_GENERIC_WRITE).  No Everyone, no
    Authenticated Users, no interactive user group.
    """
    _checked(client_sid, validate_sid, "client SID")
    if client_sid in ("S-1-1-0", "S-1-5-11", "S-1-5-32-545"):
        raise HelperConfigError("helper client SID is too broad")
    return (
        "D:P"
        "(A;;GA;;;SY)"
        "(A;;GA;;;BA)"
        f"(A;;0x12019b;;;{client_sid})"
    )
