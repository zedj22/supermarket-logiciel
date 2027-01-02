"""Security and behaviour tests for the least-privilege restore helper."""

from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from app.business_backup import crypto
from app.business_backup.helper_client import load_configured_client
from app.business_backup.helper_config import (
    HelperConfigError,
    HelperDbConfig,
    HelperServerConfig,
    load_client_config,
    load_server_config,
    pipe_sddl,
)
from app.business_backup.helper_protocol import (
    ACTION_CREATE_RESTORE_DATABASE,
    ACTION_PING,
    ERR_ALREADY_EXISTS,
    ERR_CREATE_FAILED,
    ERR_HELPER_UNAVAILABLE,
    ERR_INVALID_REQUEST,
    ERR_REPLAY,
    ERR_UNAUTHORIZED,
    HelperError,
    ReplayGuard,
    build_request,
    build_response,
    validate_token,
    verify_request,
    verify_response,
)
from app.business_backup.helper_server import (
    DuplicateDatabaseError,
    RestoreHelperService,
)
from app.business_backup.maintenance import MaintenanceGate
from app.business_backup.service import (
    RESTORE_HELPER_UNAVAILABLE,
    BusinessBackupService,
)
from app.core.config import settings
from app.core.db_dump import DbParams
from app.core.exceptions import BusinessRuleError

PASSWORD = "correct-horse-9"
KEY = bytes.fromhex("11" * 32)


@pytest.fixture(autouse=True)
def _fast_kdf(monkeypatch):
    monkeypatch.setattr(crypto, "DEFAULT_SCRYPT_N", 2**12)


def _config(tmp_path: Path, **overrides) -> HelperServerConfig:
    key_file = tmp_path / "restore_helper.key"
    key_file.write_text(KEY.hex() + "\n", encoding="utf-8")
    values = {
        "pipe_name": "kpos_restore_helper_test",
        "client_key_file": key_file,
        "client_sid": "S-1-5-20",
        "client_exe": str(tmp_path / "SupermarketProBackend.exe"),
        "owner_role": "app_user",
        "destination_database": "shop",
        "audit_log": tmp_path / "helper_logs" / "audit.jsonl",
        "db": HelperDbConfig(
            host="127.0.0.1",
            port=5432,
            dbname="postgres",
            user="kpos_restore_helper",
            password="helper-db-secret",
        ),
        "request_timeout_seconds": 5,
    }
    values.update(overrides)
    return HelperServerConfig(**values)


def _call(service: RestoreHelperService, key: bytes, action: str, **kwargs) -> dict:
    request = build_request(action, key, **kwargs)
    raw = json.dumps(request).encode("utf-8")
    reply = service.handle_payload(raw, {"pid": 123, "sid": "S-1-5-20", "exe": "x"})
    return json.loads(reply.decode("utf-8"))


# -- protocol ------------------------------------------------------------


def test_token_and_field_validation():
    for bad in ("", "abc", "ABCDEF012345", "0123456789ab\n", "../123456789abc", 123):
        with pytest.raises(HelperError) as exc:
            validate_token(bad)
        assert exc.value.code == ERR_INVALID_REQUEST
    assert validate_token("0123456789ab") == "0123456789ab"

    request = build_request(ACTION_PING, KEY)
    request["sql"] = "DROP DATABASE postgres"
    with pytest.raises(HelperError) as exc:
        verify_request(request, KEY)
    assert exc.value.code == ERR_INVALID_REQUEST

    bad_mac = build_request(ACTION_PING, KEY)
    bad_mac["mac"] = "0" * 64
    with pytest.raises(HelperError) as exc:
        verify_request(bad_mac, KEY)
    assert exc.value.code == ERR_UNAUTHORIZED

    stale = build_request(ACTION_PING, KEY, now=time.time() - 600)
    with pytest.raises(HelperError) as exc:
        verify_request(stale, KEY)
    assert exc.value.code == ERR_REPLAY

    wrong_version = build_request(ACTION_PING, KEY)
    wrong_version["version"] = 99
    with pytest.raises(HelperError) as exc:
        verify_request(wrong_version, KEY)
    assert exc.value.code != ""


def test_response_authentication_requires_same_key_and_request_id():
    request = build_request(ACTION_PING, KEY)
    response = build_response(request["id"], KEY, ok=True, result={"a": 1})
    assert verify_response(response, KEY, expected_id=request["id"])["ok"] is True
    with pytest.raises(HelperError):
        verify_response(response, bytes.fromhex("22" * 32), expected_id=request["id"])
    with pytest.raises(HelperError):
        verify_response(response, KEY, expected_id="f" * 32)


def test_replay_guard_rejects_duplicate_nonce_within_ttl():
    guard = ReplayGuard(ttl_seconds=60)
    guard.check_and_record("a" * 32, "b" * 32)
    with pytest.raises(HelperError) as exc:
        guard.check_and_record("a" * 32, "b" * 32)
    assert exc.value.code == ERR_REPLAY


# -- server handler ------------------------------------------------------


def test_ping_and_create_only_fixed_namespace(tmp_path):
    calls: list[tuple[str, str]] = []
    config = _config(tmp_path)
    service = RestoreHelperService(
        config, create_db=lambda name, owner: calls.append((name, owner))
    )
    pong = _call(service, KEY, ACTION_PING)
    assert pong["ok"] is True
    created = _call(service, KEY, ACTION_CREATE_RESTORE_DATABASE, token="abcdef012345")
    assert created["ok"] is True
    assert created["result"]["database"] == "kpos_restore_abcdef012345"
    assert created["result"]["owner"] == "app_user"
    assert calls == [("kpos_restore_abcdef012345", "app_user")]

    # Invalid token never reaches the database creator (validly signed
    # malformed request, e.g. a compromised/wrong client).
    from app.business_backup.helper_protocol import _mac

    forged = build_request(ACTION_CREATE_RESTORE_DATABASE, KEY, token="abcdef012345")
    forged["token"] = "not-a-token"
    forged["mac"] = _mac(KEY, forged)
    bad = json.loads(
        service.handle_payload(json.dumps(forged).encode(), {}).decode()
    )
    assert bad["ok"] is False
    assert bad["error_code"] == ERR_INVALID_REQUEST
    assert len(calls) == 1


def test_replayed_request_is_rejected(tmp_path):
    config = _config(tmp_path)
    service = RestoreHelperService(config, create_db=lambda name, owner: None)
    request = build_request(ACTION_PING, KEY)
    raw = json.dumps(request).encode("utf-8")
    first = json.loads(service.handle_payload(raw, {}).decode())
    second = json.loads(service.handle_payload(raw, {}).decode())
    assert first["ok"] is True
    assert second["ok"] is False
    assert second["error_code"] == ERR_REPLAY


def test_unauthenticated_request_is_refused(tmp_path):
    config = _config(tmp_path)
    service = RestoreHelperService(config, create_db=lambda name, owner: None)
    request = build_request(ACTION_PING, bytes.fromhex("33" * 32))
    reply = json.loads(service.handle_payload(json.dumps(request).encode(), {}).decode())
    assert reply["ok"] is False
    assert reply["error_code"] == ERR_UNAUTHORIZED
    reply_bad_json = json.loads(service.handle_payload(b"{not json", {}).decode())
    assert reply_bad_json["ok"] is False


def test_database_errors_are_mapped_and_never_leak(tmp_path):
    config = _config(tmp_path)

    def duplicate(name, owner):
        raise DuplicateDatabaseError("already there")

    service = RestoreHelperService(config, create_db=duplicate)
    reply = _call(service, KEY, ACTION_CREATE_RESTORE_DATABASE, token="abcdef012345")
    assert reply["ok"] is False
    assert reply["error_code"] == ERR_ALREADY_EXISTS
    assert "already" not in reply["error_message"]

    def broken(name, owner):
        raise RuntimeError("password authentication failed for user helper; secret detail")

    service2 = RestoreHelperService(config, create_db=broken)
    reply2 = _call(service2, KEY, ACTION_CREATE_RESTORE_DATABASE, token="abcdef012345")
    assert reply2["ok"] is False
    assert reply2["error_code"] == ERR_CREATE_FAILED
    assert reply2["error_message"] == ""
    assert "secret" not in json.dumps(reply2)


def test_audit_log_is_structured_and_contains_no_secrets(tmp_path):
    config = _config(tmp_path)
    service = RestoreHelperService(config, create_db=lambda name, owner: None)
    _call(service, KEY, ACTION_CREATE_RESTORE_DATABASE, token="abcdef012345")
    lines = config.audit_log.read_text(encoding="utf-8").strip().splitlines()
    assert len(lines) == 1
    record = json.loads(lines[0])
    assert record["action"] == ACTION_CREATE_RESTORE_DATABASE
    assert record["token"] == "abcdef012345"
    assert record["outcome"] == "ok"
    assert record["caller_pid"] == 123
    text = json.dumps(record).lower()
    assert "helper-db-secret" not in text
    assert KEY.hex() not in text
    assert "password" not in text


# -- configuration / ACL -------------------------------------------------


def test_pipe_sddl_is_narrow():
    sddl = pipe_sddl("S-1-5-20")
    assert sddl.startswith("D:P")
    assert "(A;;GA;;;SY)" in sddl
    assert "(A;;GA;;;BA)" in sddl
    assert "(A;;0x12019b;;;S-1-5-20)" in sddl
    for broad in ("WD", "AU", "BU", "S-1-1-0", "S-1-5-11", "S-1-5-32-545"):
        assert broad not in sddl
    for bad_sid in ("S-1-1-0", "S-1-5-11", "S-1-5-32-545", "everyone"):
        with pytest.raises(HelperConfigError):
            pipe_sddl(bad_sid)


def test_config_loaders_reject_invalid_values_and_do_not_echo_secrets(tmp_path):
    key_file = tmp_path / "key"
    key_file.write_text("not-hex", encoding="utf-8")
    client = tmp_path / "client.json"
    client.write_text(
        json.dumps(
            {
                "pipe_name": "bad pipe name!",
                "key_file": str(key_file),
                "server_exe": "C:/helper/python.exe",
            }
        ),
        encoding="utf-8",
    )
    with pytest.raises(HelperConfigError):
        load_client_config(client)

    server = tmp_path / "server.json"
    server.write_text(
        json.dumps(
            {
                "pipe_name": "kpos_restore_helper",
                "client_key_file": str(key_file),
                "client_sid": "S-1-5-20",
                "client_exe": "C:/backend/python.exe",
                "owner_role": "app_user",
                "destination_database": "shop",
                "audit_log": str(tmp_path / "a.jsonl"),
                "db": {
                    "host": "127.0.0.1",
                    "port": 5432,
                    "dbname": "postgres",
                    "user": "kpos_restore_helper",
                    "password": "super-secret",
                },
            }
        ),
        encoding="utf-8",
    )
    loaded = load_server_config(server)
    assert loaded.db.password == "super-secret"
    data = json.loads(server.read_text(encoding="utf-8"))
    data["db"]["user"] = "Bad User; DROP"
    server.write_text(json.dumps(data), encoding="utf-8")
    with pytest.raises(HelperConfigError) as exc:
        load_server_config(server)
    assert "super-secret" not in str(exc.value)


def test_client_fails_closed_when_disabled_or_misconfigured(tmp_path, monkeypatch):
    monkeypatch.setattr(settings, "RESTORE_HELPER_ENABLED", False)
    assert load_configured_client(settings) is None
    monkeypatch.setattr(settings, "RESTORE_HELPER_ENABLED", True)
    monkeypatch.setattr(
        settings, "RESTORE_HELPER_CLIENT_CONFIG", str(tmp_path / "missing.json")
    )
    with pytest.raises(HelperError) as exc:
        load_configured_client(settings)
    assert exc.value.code == ERR_HELPER_UNAVAILABLE


# -- service integration (unit, fake gateway) ----------------------------


class _FakeGateway:
    params = DbParams("localhost", 5432, "shop", "u", "p")
    head = "rev_head"

    def __init__(self):
        from tests.unit.test_business_backup import _empty_inventory

        self.dbs = {
            "shop": {
                "revision": self.head,
                "tables": {
                    **_empty_inventory(),
                    "customers": {
                        "rows": 2,
                        "fingerprint": "cust",
                        "data_included": True,
                    },
                },
            }
        }
        self.create_calls = 0
        self.renamed = []

    def role_can_create_database(self):
        return False

    def business_name(self, dbname=None):
        return "Test Market"

    def current_revision(self, dbname=None):
        return self.dbs[dbname or "shop"]["revision"]

    def revision_is_ancestor(self, a, b):
        return a == b

    def database_exists(self, name):
        return name in self.dbs

    def active_transaction_count(self, dbname):
        return 0

    def wait_for_no_active_transactions(self, dbname, wait_seconds=10.0):
        return True

    def dump_database(self, destination, *, excluded_tables=None, timeout=None):
        state = self.dbs["shop"]
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(
            "-- FAKE_DUMP "
            + json.dumps(
                {"revision": state["revision"], "tables": state["tables"]}
            )
            + "\n",
            encoding="utf-8",
        )
        return {
            "schema_revision": state["revision"],
            "tables": state["tables"],
            "pg_dump_version": "pg_dump fake",
        }

    def create_database(self, name):
        self.create_calls += 1
        raise AssertionError("application role must not create databases")

    def drop_database(self, name):
        self.dbs.pop(name, None)

    def restore_dump(self, dbname, dump_path):
        payload = json.loads(
            dump_path.read_text(encoding="utf-8").split("-- FAKE_DUMP ", 1)[1]
        )
        self.dbs[dbname] = {
            "revision": payload["revision"],
            "tables": payload["tables"],
        }

    def migrate_database(self, dbname):
        self.dbs[dbname]["revision"] = self.head

    def rename_database(self, old, new):
        self.dbs[new] = self.dbs.pop(old)
        self.renamed.append((old, new))

    def terminate_connections(self, dbname):
        return 0

    def capture_ownership(self, dbname):
        return {
            "database": {"owner": "app_user", "acl_is_null": True, "grants": []},
            "schemas": {"public": {"owner": "app_user", "acl_is_null": True}},
            "schema_grants": [],
            "objects": {},
            "object_grants": [],
        }

    def apply_ownership(self, dbname, snapshot):
        pass

    def verify_database(
        self,
        dbname,
        *,
        expected_tables=None,
        required_tables=None,
        compare_fingerprints=True,
    ):
        tables = dict(self.dbs[dbname]["tables"])
        missing = [
            name
            for name in (required_tables or ())
            if name != "alembic_version" and name not in tables
        ]
        return {
            "database": dbname,
            "connected": True,
            "schema_revision": self.dbs[dbname]["revision"],
            "missing_tables": missing,
            "tables": tables,
            "count_mismatches": [],
            "fingerprint_mismatches": [],
            "foreign_key_violations": [],
            "sequence_mismatches": [],
        }


class _FakeHelper:
    def __init__(self, fail_ping=False, fail_create=False):
        self.fail_ping = fail_ping
        self.fail_create = fail_create
        self.pinged = 0
        self.tokens: list[str] = []
        self.renames: list[tuple[str, str]] = []

    def ping(self):
        self.pinged += 1
        if self.fail_ping:
            raise HelperError(ERR_HELPER_UNAVAILABLE)
        return {"destination_database": "shop"}

    def create_restore_database(self, token):
        self.tokens.append(token)
        if self.fail_create:
            raise HelperError(ERR_CREATE_FAILED)
        return {"database": f"kpos_restore_{token}", "owner": "app_user"}

    def rename_for_restore(self, old, new, live_dbname):
        self.renames.append((old, new))
        gateway = getattr(self, "gateway", None)
        if gateway is not None:
            gateway.dbs[new] = gateway.dbs.pop(old)
        return {"renamed": True}


def _service(gateway, tmp_path, helper):
    return BusinessBackupService(
        gateway=gateway,
        backup_dir=tmp_path / "business_backups",
        assets_dir=tmp_path / "business_assets",
        gate=MaintenanceGate(),
        restore_helper=helper,
    )


def test_restore_uses_helper_when_app_role_lacks_createdb(tmp_path):
    gateway = _FakeGateway()
    helper = _FakeHelper()
    service = _service(gateway, tmp_path, helper)
    info = service.create_backup(password=PASSWORD)
    result = service.restore_file(
        service.directory / info.filename, password=PASSWORD, confirm=True
    )
    assert result["restored"] is True
    assert helper.pinged == 1
    assert len(helper.tokens) == 1
    assert gateway.create_calls == 0
    # Both switch renames also went through the helper (the application
    # role cannot rename databases without CREATEDB).
    assert [(old.split("_")[0], new.split("_")[0]) for old, new in helper.renames] == [
        ("shop", "kpos"),
        ("kpos", "shop"),
    ]
    assert result["previous_database"].startswith("kpos_prev_")


def test_restore_fails_safely_when_helper_unavailable(tmp_path):
    gateway = _FakeGateway()
    service = _service(gateway, tmp_path, _FakeHelper(fail_ping=True))
    info = service.create_backup(password=PASSWORD)
    backups_before = set(p.name for p in service.directory.iterdir())
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(
            service.directory / info.filename, password=PASSWORD, confirm=True
        )
    assert exc.value.code == RESTORE_HELPER_UNAVAILABLE
    assert gateway.renamed == []
    assert gateway.create_calls == 0
    assert set(p.name for p in service.directory.iterdir()) == backups_before


def test_recovery_uses_helper_for_switch_renames(tmp_path):
    from app.business_backup.journal import (
        DESTINATION_RENAMED,
        RestoreJournal,
    )

    gateway = _FakeGateway()
    helper = _FakeHelper()
    helper.gateway = gateway
    service = _service(gateway, tmp_path, helper)
    token = "abcdef012345"
    original = gateway.dbs.pop("shop")
    gateway.dbs[f"kpos_prev_{token}"] = original
    gateway.dbs[f"kpos_restore_{token}"] = {
        "revision": gateway.head,
        "tables": original["tables"],
    }
    journal = RestoreJournal(service.directory)
    journal.start(
        {
            "state": DESTINATION_RENAMED,
            "destination_db": "shop",
            "temp_db": f"kpos_restore_{token}",
            "previous_db": f"kpos_prev_{token}",
            "failed_db": f"kpos_failed_{token}",
            "token": token,
            "assets_dir": str(service.assets_directory.resolve()),
            "assets_had_previous": False,
            "previous_assets_dir": str(
                service.assets_directory.with_name(
                    f"{service.assets_directory.name}.previous_{token}"
                ).resolve()
            ),
            "staging_assets_dir": str(
                service.assets_directory.with_name(
                    f"{service.assets_directory.name}.staging_{token}"
                ).resolve()
            ),
        }
    )

    outcome = service.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert "shop" in gateway.dbs
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 2
    assert f"kpos_prev_{token}" not in gateway.dbs
    assert f"kpos_restore_{token}" not in gateway.dbs
    # The application role cannot rename without CREATEDB; recovery used
    # the helper's fixed rollback rename.
    assert service._restore_helper.renames == [
        (f"kpos_prev_{token}", "shop")
    ]


def test_restore_fails_safely_when_helper_create_fails(tmp_path):
    gateway = _FakeGateway()
    service = _service(gateway, tmp_path, _FakeHelper(fail_create=True))
    info = service.create_backup(password=PASSWORD)
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(
            service.directory / info.filename, password=PASSWORD, confirm=True
        )
    assert exc.value.code == RESTORE_HELPER_UNAVAILABLE
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []
