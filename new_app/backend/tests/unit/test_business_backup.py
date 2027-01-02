"""Unit tests for the complete business backup (.kposbackup) subsystem.

No PostgreSQL is needed: :class:`FakeGateway` stands in for the database
while the real crypto, container format, manifest checks and restore
state machine run unchanged.
"""

from __future__ import annotations

import json
import os
import shutil
import uuid
import zipfile
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.business_backup import crypto
from app.business_backup import format as backup_format
from app.business_backup import service as service_module
from app.business_backup.catalog import (
    BUSINESS_TABLES,
    EXCLUDED_DATA_TABLES,
    REQUIRED_TABLES,
)
from app.business_backup.crypto import (
    CORRUPT_ARCHIVE,
    UNSUPPORTED_FORMAT,
    WRONG_PASSWORD,
)
from app.business_backup.gateway import GatewayError
from app.business_backup.maintenance import MaintenanceGate
from app.business_backup.service import (
    RESTORE_CONFIRMATION_REQUIRED,
    RESTORE_POST_SWITCH_FAILED,
    RESTORE_SWITCH_FAILED,
    RESTORE_VERIFICATION_FAILED,
    BusinessBackupService,
)
from app.core.config import settings
from app.core.db_dump import DbParams
from app.core.exceptions import BusinessRuleError, ValidationError
from app.db.base import Base
from app.main import app

PASSWORD = "correct-horse-9"


@pytest.fixture(autouse=True)
def _fast_kdf(monkeypatch):
    """Keep unit tests quick; production parameters stay 2^15."""
    monkeypatch.setattr(crypto, "DEFAULT_SCRYPT_N", 2**12)


def _empty_inventory() -> dict:
    tables = {}
    for name in REQUIRED_TABLES:
        if name == "alembic_version":
            continue
        if name in EXCLUDED_DATA_TABLES:
            tables[name] = {
                "rows": None,
                "fingerprint": None,
                "data_included": False,
            }
        else:
            tables[name] = {
                "rows": 0,
                "fingerprint": "d41d8cd98f00b204e9800998ecf8427e",
                "data_included": True,
            }
    return tables


class FakeGateway:
    """In-memory stand-in for PostgresGateway."""

    def __init__(self):
        self.params = DbParams("localhost", 5432, "shop", "u", "p")
        self.head = "rev_head"
        self.dbs: dict[str, dict] = {
            "shop": {"revision": self.head, "tables": _empty_inventory()}
        }
        self.dropped: list[str] = []
        self.renamed: list[tuple[str, str]] = []
        self.excluded_seen: tuple[str, ...] | None = None
        self.fail_rename_temp = False
        self.fail_temp_verify = False
        self.fail_post_verify = False
        self.fail_restore = False
        self.can_create = True
        self.active_transactions = 0

    # metadata
    def business_name(self, dbname=None):
        return "Test Market"

    def current_revision(self, dbname=None):
        return self.dbs[dbname or self.params.dbname]["revision"]

    def role_can_create_database(self):
        return self.can_create

    def revision_is_ancestor(self, from_rev, to_rev):
        return from_rev == to_rev or (from_rev, to_rev) == ("rev_old", self.head)

    def database_exists(self, name):
        return name in self.dbs

    def active_transaction_count(self, dbname):
        return self.active_transactions

    def wait_for_no_active_transactions(self, dbname, wait_seconds=10.0):
        return self.active_transactions == 0

    # dump/restore
    def dump_database(self, destination: Path, *, excluded_tables=None, timeout=None):
        self.excluded_seen = tuple(excluded_tables or ())
        state = self.dbs[self.params.dbname]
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
            "pg_dump_version": "pg_dump 18 fake",
        }

    def create_database(self, name):
        if name in self.dbs:
            raise GatewayError("database exists")
        self.dbs[name] = {"revision": None, "tables": {}}

    def drop_database(self, name):
        self.dbs.pop(name, None)
        self.dropped.append(name)

    def restore_dump(self, dbname, dump_path: Path):
        if self.fail_restore:
            raise GatewayError("psql failed")
        text = dump_path.read_text(encoding="utf-8")
        payload = json.loads(text.split("-- FAKE_DUMP ", 1)[1])
        self.dbs[dbname] = {
            "revision": payload["revision"],
            "tables": payload["tables"],
        }

    def migrate_database(self, dbname):
        self.dbs[dbname]["revision"] = self.head

    def rename_database(self, old, new):
        if new in self.dbs:
            raise GatewayError("target database exists")
        if old.startswith("kpos_restore_") and self.fail_rename_temp:
            raise GatewayError("rename refused")
        self.dbs[new] = self.dbs.pop(old)
        self.renamed.append((old, new))

    def terminate_connections(self, dbname):
        return 1

    def capture_ownership(self, dbname):
        return {
            "database": {"owner": "app_role", "acl_is_null": True, "grants": []},
            "schemas": {"public": {"owner": "app_role", "acl_is_null": True}},
            "schema_grants": [],
            "objects": {},
            "object_grants": [],
        }

    def apply_ownership(self, dbname, snapshot):
        self.ownership_applied = snapshot

    def verify_database(
        self,
        dbname,
        *,
        expected_tables=None,
        required_tables=None,
        compare_fingerprints=True,
    ):
        state = self.dbs.get(dbname)
        if state is None:
            return {"connected": False}
        tables_now = dict(state["tables"])
        for name in required_tables or ():
            if name == "alembic_version":
                continue
            if name not in tables_now:
                tables_now[name] = {
                    "rows": 0,
                    "fingerprint": "",
                    "data_included": True,
                }
        missing = [
            name
            for name in (required_tables or ())
            if name != "alembic_version" and name not in state["tables"]
        ]
        count_mismatches = []
        fp_mismatches = []
        if expected_tables:
            for table, expected in expected_tables.items():
                if not expected.get("data_included", True):
                    continue
                actual = tables_now.get(table)
                if actual is None:
                    continue
                if actual.get("rows") != expected.get("rows"):
                    count_mismatches.append(
                        {"table": table, "expected": expected.get("rows"), "actual": actual.get("rows")}
                    )
                elif compare_fingerprints and expected.get("fingerprint") and actual.get("fingerprint") != expected.get("fingerprint"):
                    fp_mismatches.append({"table": table})
        if dbname.startswith("kpos_restore_") and self.fail_temp_verify:
            count_mismatches.append({"table": "customers", "expected": 1, "actual": 0})
        if dbname == self.params.dbname and self.fail_post_verify:
            fp_mismatches.append({"table": "customers"})
        return {
            "database": dbname,
            "connected": True,
            "schema_revision": state["revision"],
            "missing_tables": missing,
            "tables": tables_now,
            "count_mismatches": count_mismatches,
            "fingerprint_mismatches": fp_mismatches,
            "foreign_key_violations": [],
            "sequence_mismatches": [],
        }


def _service(gateway: FakeGateway, tmp_path: Path, events: list | None = None):
    events = events if events is not None else []

    def audit(action, details):
        events.append((action, details))

    gate = MaintenanceGate()
    return (
        BusinessBackupService(
            gateway=gateway,
            backup_dir=tmp_path / "business_backups",
            assets_dir=tmp_path / "business_assets",
            audit_sink=audit,
            gate=gate,
        ),
        gate,
    ), events


def _seed_destination(gateway: FakeGateway):
    tables = gateway.dbs["shop"]["tables"]
    tables["customers"] = {"rows": 3, "fingerprint": "cust-fp", "data_included": True}
    tables["products"] = {"rows": 2, "fingerprint": "prod-fp", "data_included": True}
    tables["sales"] = {"rows": 7, "fingerprint": "sale-fp", "data_included": True}


# -- catalog & format ----------------------------------------------------


def test_every_model_table_is_classified():
    import app.models  # noqa: F401 - populate metadata

    # Only application models count: other test modules may define their own
    # scratch models on the shared declarative Base in a full-suite run.
    model_tables = {
        mapper.class_.__tablename__
        for mapper in Base.registry.mappers
        if mapper.class_.__module__.startswith("app.models")
    }
    classified = set(BUSINESS_TABLES) | set(EXCLUDED_DATA_TABLES)
    assert model_tables == classified


def test_unsafe_asset_paths_are_rejected():
    for bad in ("../evil.txt", "/abs.txt", "C:/win.txt", "a/../../b", ""):
        with pytest.raises(ValidationError):
            backup_format._safe_relative_path(bad)
    assert backup_format._safe_relative_path("a/./b\\c.txt") == "a/b/c.txt"


def test_container_header_has_no_secrets(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD, description="note")
    path = service.directory / info.filename
    header = backup_format.inspect_header(path)
    raw = json.dumps(header).lower()
    for forbidden in ("password", "fingerprint", "license", "token", "secret"):
        assert forbidden not in raw
    assert header["encrypted"] is True
    assert header["encryption"] == "AES-256-GCM"
    assert header["kdf"]["name"] == "scrypt"
    assert header["backup_type"] == "kpos_full_business_backup"
    assert info.filename.endswith(".kposbackup")


def test_backup_is_excluded_from_credential_tables(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    assert gateway.excluded_seen == ("auth_sessions", "devices")
    work = backup_format.new_work_dir()
    try:
        opened = backup_format.open_backup_file(
            service.directory / info.filename, PASSWORD, work
        )
        assert opened.manifest["excluded_data_tables"] == [
            "auth_sessions",
            "devices",
        ]
        for table in EXCLUDED_DATA_TABLES:
            assert opened.manifest["tables"][table]["data_included"] is False
        with zipfile.ZipFile(work / "inner.zip") as archive:
            names = archive.namelist()
            assert "database.sql" in names
            assert "data_manifest.json" in names
            for name in names:
                assert "license" not in name.lower()
                assert "fingerprint" not in name.lower()
    finally:
        shutil.rmtree(work, ignore_errors=True)


# -- encryption & integrity ---------------------------------------------


def test_wrong_password_is_rejected(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    path = service.directory / info.filename
    with pytest.raises(ValidationError) as exc:
        service.inspect_file(path, password="wrong-password")
    assert exc.value.code == WRONG_PASSWORD
    with pytest.raises(ValidationError) as exc2:
        service.inspect_file(path, password="")
    assert exc2.value.code == "BACKUP_PASSWORD_REQUIRED"


def test_tampered_ciphertext_is_detected(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    path = service.directory / info.filename
    data = bytearray(path.read_bytes())
    data[-20] ^= 0xFF
    path.write_bytes(bytes(data))
    with pytest.raises(ValidationError) as exc:
        service.inspect_file(path, password=PASSWORD)
    assert exc.value.code in (WRONG_PASSWORD, CORRUPT_ARCHIVE)


def test_tampered_header_breaks_authentication(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    path = service.directory / info.filename
    header, offset = crypto.read_header(path)
    raw = json.dumps(header).replace("Test Market", "Other Store").encode()
    new = (
        crypto.MAGIC
        + len(raw).to_bytes(4, "big")
        + raw
        + path.read_bytes()[offset:]
    )
    path.write_bytes(new)
    with pytest.raises(ValidationError):
        service.inspect_file(path, password=PASSWORD)


def test_truncated_and_non_backup_files_are_rejected(tmp_path):
    path = tmp_path / "bad.kposbackup"
    path.write_bytes(b"not a backup")
    with pytest.raises(ValidationError) as exc:
        crypto.read_header(path)
    assert exc.value.code == CORRUPT_ARCHIVE
    path.write_bytes(crypto.MAGIC + b"\x00\x00\x00\x00")
    with pytest.raises(ValidationError):
        crypto.read_header(path)


def test_newer_container_version_is_refused(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    path = service.directory / info.filename
    header, offset = crypto.read_header(path)
    header["format_version"] = 99
    raw = json.dumps(header).encode()
    path.write_bytes(
        crypto.MAGIC + len(raw).to_bytes(4, "big") + raw + path.read_bytes()[offset:]
    )
    with pytest.raises(ValidationError) as exc:
        backup_format.open_backup_file(path, PASSWORD, tmp_path / "w")
    assert exc.value.code == UNSUPPORTED_FORMAT


def test_unexpected_member_in_inner_archive_is_rejected(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    path = service.directory / info.filename
    work = backup_format.new_work_dir()
    zip_path = work / "inner.zip"
    crypto.decrypt_to_file(path, PASSWORD, zip_path)
    evil_zip = work / "evil.zip"
    with zipfile.ZipFile(zip_path) as src, zipfile.ZipFile(evil_zip, "w") as dst:
        for item in src.infolist():
            dst.writestr(item, src.read(item.filename))
        dst.writestr("evil.sh", "rm -rf /")
    header = backup_format.inspect_header(path)
    out = work / "evil.kposbackup"
    crypto.write_container(evil_zip, out, password=PASSWORD, manifest={
        k: v for k, v in header.items()
        if k not in ("format_version", "encrypted", "encryption", "kdf", "nonce", "payload_sha256", "payload_size", "checksum_algorithm")
    })
    with pytest.raises(ValidationError) as exc:
        backup_format.open_backup_file(out, PASSWORD, work / "x")
    assert exc.value.code == CORRUPT_ARCHIVE
    shutil.rmtree(work, ignore_errors=True)


def test_weak_password_is_refused(tmp_path):
    gateway = FakeGateway()
    (service, _gate), _events = _service(gateway, tmp_path)
    with pytest.raises(ValidationError):
        service.create_backup(password="short")
    assert service.list_backups() == []


# -- inspect -------------------------------------------------------------


def test_inspect_preview_and_verified_preview(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD, description="monthly")
    path = service.directory / info.filename

    preview = service.inspect_file(path)
    assert preview["password_required"] is True
    assert preview["password_verified"] is False
    assert preview["business_name"] == "Test Market"
    assert preview["counts"]["customers"] == 3
    assert preview["counts"]["products"] == 2
    assert preview["counts"]["sales"] == 7
    assert preview["description"] == "monthly"
    assert preview["schema_compatible"] is True

    verified = service.inspect_file(path, password=PASSWORD)
    assert verified["valid"] is True
    assert verified["password_verified"] is True
    assert verified["tables"]["customers"]["rows"] == 3


# -- restore -------------------------------------------------------------


def test_restore_happy_path_is_full_replacement(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, gate), events = _service(gateway, tmp_path)
    assets = service.assets_directory
    assets.mkdir(parents=True)
    (assets / "logo.txt").write_text("original-logo", encoding="utf-8")
    info = service.create_backup(password=PASSWORD, description="before change")

    # Destination drifts after the backup.
    tables = gateway.dbs["shop"]["tables"]
    tables["customers"]["rows"] = 99
    tables["customers"]["fingerprint"] = "drifted"
    (assets / "logo.txt").write_text("changed-logo", encoding="utf-8")
    (assets / "extra.txt").write_text("new-file", encoding="utf-8")

    result = service.restore_file(
        service.directory / info.filename,
        password=PASSWORD,
        confirm=True,
        actor_id=None,
    )
    assert result["restored"] is True
    assert result["safety_backup_id"] > info.id
    assert result["safety_backup_filename"].endswith(".kposbackup")
    assert result["previous_database"].startswith("kpos_prev_")
    assert result["counts"]["customers"] == 3
    assert result["assets_restored"] == 1
    assert result["backup_filename"] == info.filename

    restored = gateway.dbs["shop"]["tables"]
    assert restored["customers"]["rows"] == 3
    assert restored["customers"]["fingerprint"] == "cust-fp"
    assert restored["sales"]["rows"] == 7
    # The previous destination database is preserved, not dropped.
    assert result["previous_database"] in gateway.dbs
    assert gateway.dbs[result["previous_database"]]["tables"]["customers"]["rows"] == 99
    # Assets were replaced by the backup content; old files are kept aside.
    assert (assets / "logo.txt").read_text() == "original-logo"
    assert not (assets / "extra.txt").exists()
    prev_assets = assets.with_name(result["previous_assets_directory"])
    assert (prev_assets / "extra.txt").is_file()
    # Safety backup file exists and is a real encrypted backup.
    safety = service.directory / result["safety_backup_filename"]
    assert safety.is_file()
    assert [a for a, _ in events] == ["backup", "restore"]
    assert gate.active is False
    # The gate is released: ordinary operations work again.
    assert service.create_backup(password=PASSWORD).id > info.id


def test_restore_requires_confirm_and_changes_nothing(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD)
    assert exc.value.code == RESTORE_CONFIRMATION_REQUIRED
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []
    assert [a for a, _ in events] == ["backup"]


def test_restore_wrong_password_changes_nothing(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(ValidationError) as exc:
        service.restore_file(
            service.directory / info.filename,
            password="wrong-password",
            confirm=True,
        )
    assert exc.value.code == WRONG_PASSWORD
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []


def test_restore_without_createdb_privilege_refuses_before_changes(tmp_path):
    gateway = FakeGateway()
    gateway.can_create = False
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == "RESTORE_PRIVILEGE_REQUIRED"
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []


def test_failed_verification_keeps_destination_and_drops_temp(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.fail_temp_verify = True
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == RESTORE_VERIFICATION_FAILED
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []
    assert all(not name.startswith("kpos_restore_") for name in gateway.dbs)


def test_failed_restore_into_temp_keeps_destination(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.fail_restore = True
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == RESTORE_VERIFICATION_FAILED
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []


def test_failed_switch_rolls_back_to_original_database(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.dbs["shop"]["tables"]["customers"]["rows"] = 4  # unbacked change
    gateway.fail_rename_temp = True
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == RESTORE_SWITCH_FAILED
    assert "original destination database was restored" in exc.value.message
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 4
    assert not any(name.startswith("kpos_prev_") for name in gateway.dbs)


def test_failed_post_switch_check_restores_original(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.dbs["shop"]["tables"]["customers"]["rows"] = 4
    gateway.fail_post_verify = True
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == RESTORE_POST_SWITCH_FAILED
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 4
    assert not any(name.startswith("kpos_failed_") for name in gateway.dbs)


def test_restore_blocks_when_business_transaction_active(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.active_transactions = 1
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(BusinessRuleError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == "RESTORE_ACTIVE_TRANSACTIONS"
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before


def test_incompatible_newer_schema_is_refused(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    gateway.dbs["shop"]["revision"] = "rev_future"
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    with pytest.raises(ValidationError) as exc:
        service.restore_file(service.directory / info.filename, password=PASSWORD, confirm=True)
    assert exc.value.code == "BACKUP_SCHEMA_UNSUPPORTED"
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert gateway.renamed == []


def test_older_compatible_schema_requires_migration_path(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    # Source DB is an older revision with the same data.
    gateway.dbs["shop"]["revision"] = "rev_old"
    info = service.create_backup(password=PASSWORD)
    # Destination is at head; restore must migrate the temp DB.
    gateway.dbs["shop"]["revision"] = gateway.head
    gateway.dbs["shop"]["tables"]["customers"]["rows"] = 4
    result = service.restore_file(
        service.directory / info.filename, password=PASSWORD, confirm=True
    )
    assert result["migration_applied"] is True
    assert gateway.dbs["shop"]["revision"] == gateway.head
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 3


# -- license independence ------------------------------------------------


def test_license_state_is_never_in_backup_or_touched(tmp_path, monkeypatch):
    license_dir = tmp_path / "license_state"
    license_dir.mkdir()
    license_file = license_dir / "license.state"
    license_file.write_text("activated-on-source-pc", encoding="utf-8")
    fingerprint = license_dir / "fingerprint.txt"
    fingerprint.write_text("machine-fingerprint", encoding="utf-8")
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(license_dir))

    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    work = backup_format.new_work_dir()
    try:
        backup_format.open_backup_file(
            service.directory / info.filename, PASSWORD, work
        )
        with zipfile.ZipFile(work / "inner.zip") as archive:
            joined = "\n".join(archive.namelist())
            assert "fingerprint" not in joined
            assert "license" not in joined
            dump_text = archive.read("database.sql").decode("utf-8")
            assert "activated-on-source-pc" not in dump_text
            assert "machine-fingerprint" not in dump_text
    finally:
        shutil.rmtree(work, ignore_errors=True)

    # Simulate a DIFFERENT destination PC with a different license state.
    dest_license = tmp_path / "dest_license"
    dest_license.mkdir()
    dest_license_file = dest_license / "trial.state"
    dest_license_file.write_text("destination-trial", encoding="utf-8")
    monkeypatch.setattr(settings, "LICENSE_STATE_DIR", str(dest_license))
    result = service.restore_file(
        service.directory / info.filename, password=PASSWORD, confirm=True
    )
    assert result["restored"] is True
    # Destination license/trial files are untouched; source activation was
    # not copied to the destination.
    assert dest_license_file.read_text() == "destination-trial"
    assert (dest_license / "license.state").exists() is False
    assert license_file.read_text() == "activated-on-source-pc"


# -- maintenance gate ----------------------------------------------------


def test_maintenance_gate_blocks_new_requests_while_active(tmp_path):
    from app.business_backup.maintenance import GATE

    GATE.enter(wait_seconds=1.0)
    app.dependency_overrides.clear()
    client = TestClient(app)
    try:
        resp = client.get("/api/v1/business-backups")
        assert resp.status_code == 503
        assert resp.json()["error"]["code"] == "MAINTENANCE_MODE"
        health = client.get("/api/v1/health/live")
        assert health.status_code != 503
    finally:
        GATE.leave()


def test_new_routes_require_authentication():
    client = TestClient(app)
    assert client.get("/api/v1/business-backups").status_code == 401
    assert (
        client.post(
            "/api/v1/business-backups",
            json={"password": PASSWORD},
        ).status_code
        == 401
    )


def test_service_is_isolated_from_existing_backup_service():
    """The legacy /api/v1/backups surface still exists alongside."""
    from app.services.backup import BackupService
    from app.business_backup.service import BusinessBackupService

    assert BackupService is not BusinessBackupService
    assert hasattr(BackupService, "create")
    assert hasattr(BusinessBackupService, "create_backup")


# -- restore journal & crash recovery ------------------------------------

from app.business_backup import journal as journal_module  # noqa: E402
from app.business_backup.journal import (  # noqa: E402
    ASSETS_SWAP_STARTED,
    ASSETS_SWAPPED,
    COMPLETED,
    DESTINATION_RENAMED,
    NEW_DATABASE_ACTIVATED,
    PREFLIGHT_COMPLETED,
    ROLLBACK_REQUIRED,
    ROLLED_BACK,
    TEMPORARY_DATABASE_VERIFIED,
    RestoreJournal,
)

JOURNAL_TOKEN = "abcdef012345"


def _journal_start(
    service: BusinessBackupService,
    *,
    state: str,
    assets_had_previous: bool,
    previous_assets_name: str | None = None,
) -> RestoreJournal:
    journal = RestoreJournal(service.directory)
    assets_dir = service.assets_directory
    fields = {
        "state": state,
        "destination_db": "shop",
        "temp_db": f"kpos_restore_{JOURNAL_TOKEN}",
        "previous_db": f"kpos_prev_{JOURNAL_TOKEN}",
        "failed_db": f"kpos_failed_{JOURNAL_TOKEN}",
        "token": JOURNAL_TOKEN,
        "assets_dir": str(assets_dir.resolve()),
        "assets_had_previous": assets_had_previous,
        "previous_assets_dir": str(
            assets_dir.with_name(f"{assets_dir.name}.previous_{JOURNAL_TOKEN}").resolve()
        ),
        "staging_assets_dir": str(
            assets_dir.with_name(f"{assets_dir.name}.staging_{JOURNAL_TOKEN}").resolve()
        ),
        "previous_assets_directory": previous_assets_name,
    }
    journal.start(fields)
    return journal


def _restart_service(gateway, tmp_path):
    gate = MaintenanceGate()
    service = BusinessBackupService(
        gateway=gateway,
        backup_dir=tmp_path / "business_backups",
        assets_dir=tmp_path / "business_assets",
        gate=gate,
    )
    return service, gate


def test_successful_restore_records_completed_journal(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    info = service.create_backup(password=PASSWORD)
    result = service.restore_file(
        service.directory / info.filename, password=PASSWORD, confirm=True
    )
    assert result["restored"] is True
    record = service.restore_journal.load()
    assert record is not None
    assert record["state"] == COMPLETED
    assert record["previous_db"] == result["previous_database"]
    assert record["safety_backup_filename"] == result["safety_backup_filename"]
    assert record.get("recovery_started") is None
    # A second restore is allowed after a terminal journal state.
    info2 = service.create_backup(password=PASSWORD)
    assert info2.id > info.id


def test_recovery_before_switch_drops_temp_and_keeps_destination(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)
    gateway.dbs[f"kpos_restore_{JOURNAL_TOKEN}"] = {
        "revision": gateway.head,
        "tables": _empty_inventory(),
    }
    _journal_start(service, state=TEMPORARY_DATABASE_VERIFIED, assets_had_previous=False)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before
    assert f"kpos_restore_{JOURNAL_TOKEN}" not in gateway.dbs
    assert restarted.restore_journal.load()["state"] == ROLLED_BACK
    assert gate.blocked_reason is None
    # Idempotent: a second recovery call changes nothing.
    again = restarted.recover_pending_restore()
    assert again["status"] == "rolled_back"
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before


def test_recovery_at_destination_renamed_restores_original(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    original = gateway.dbs.pop("shop")
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = original
    gateway.dbs[f"kpos_restore_{JOURNAL_TOKEN}"] = {
        "revision": gateway.head,
        "tables": _empty_inventory(),
    }
    _journal_start(service, state=DESTINATION_RENAMED, assets_had_previous=True)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert "shop" in gateway.dbs
    assert f"kpos_prev_{JOURNAL_TOKEN}" not in gateway.dbs
    assert f"kpos_restore_{JOURNAL_TOKEN}" not in gateway.dbs
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 3
    assert gate.blocked_reason is None


def test_recovery_after_activation_rolls_back_database_and_assets(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    assets = service.assets_directory
    assets.mkdir(parents=True)
    (assets / "old.txt").write_text("old", encoding="utf-8")
    previous_assets = assets.with_name(f"{assets.name}.previous_{JOURNAL_TOKEN}")
    staging = assets.with_name(f"{assets.name}.staging_{JOURNAL_TOKEN}")
    # Crash after the new database became live and after old assets moved,
    # while the new asset staging was not yet switched in.
    os.replace(assets, previous_assets)
    staging.mkdir(parents=True)
    (staging / "new.txt").write_text("new", encoding="utf-8")
    old_db = gateway.dbs.pop("shop")
    new_db = {"revision": gateway.head, "tables": _empty_inventory()}
    new_db["tables"]["customers"] = {
        "rows": 1,
        "fingerprint": "new-fp",
        "data_included": True,
    }
    gateway.dbs["shop"] = new_db
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = old_db
    _journal_start(service, state=ASSETS_SWAP_STARTED, assets_had_previous=True)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 3
    assert f"kpos_prev_{JOURNAL_TOKEN}" not in gateway.dbs
    assert f"kpos_failed_{JOURNAL_TOKEN}" in gateway.dbs
    assert (assets / "old.txt").read_text() == "old"
    assert not (assets / "new.txt").exists()
    assert not previous_assets.exists()
    assert not staging.exists()
    assert gate.blocked_reason is None
    again = restarted.recover_pending_restore()
    assert again["status"] == "rolled_back"


def test_recovery_after_asset_swap_restores_original_assets(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    assets = service.assets_directory
    assets.mkdir(parents=True)
    (assets / "old.txt").write_text("old", encoding="utf-8")
    previous_assets = assets.with_name(f"{assets.name}.previous_{JOURNAL_TOKEN}")
    os.replace(assets, previous_assets)
    assets.mkdir(parents=True)
    (assets / "new.txt").write_text("new", encoding="utf-8")
    old_db = gateway.dbs.pop("shop")
    new_db = {"revision": gateway.head, "tables": _empty_inventory()}
    gateway.dbs["shop"] = new_db
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = old_db
    _journal_start(service, state=ASSETS_SWAPPED, assets_had_previous=True)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert (assets / "old.txt").read_text() == "old"
    assert not (assets / "new.txt").exists()
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 3
    assert gate.blocked_reason is None


def test_recovery_assets_no_previous_removes_new_assets(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    assets = service.assets_directory
    assets.mkdir(parents=True)
    (assets / "new.txt").write_text("new", encoding="utf-8")
    old_db = gateway.dbs.pop("shop")
    gateway.dbs["shop"] = {"revision": gateway.head, "tables": _empty_inventory()}
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = old_db
    _journal_start(service, state=ASSETS_SWAPPED, assets_had_previous=False)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "rolled_back"
    assert not assets.exists()
    assert gateway.dbs["shop"]["tables"]["customers"]["rows"] == 3
    assert gate.blocked_reason is None


def test_ambiguous_recovery_blocks_and_preserves_both_databases(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = {
        "revision": gateway.head,
        "tables": _empty_inventory(),
    }
    gateway.dbs[f"kpos_restore_{JOURNAL_TOKEN}"] = {
        "revision": gateway.head,
        "tables": _empty_inventory(),
    }
    _journal_start(
        service, state=NEW_DATABASE_ACTIVATED, assets_had_previous=False
    )
    before_names = set(gateway.dbs)
    before_shop = json.dumps(gateway.dbs["shop"], sort_keys=True)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "blocked"
    assert outcome["state"] == ROLLBACK_REQUIRED
    assert gate.blocked_reason
    assert "ambiguous" in (outcome["diagnostic"] or "").lower() or "unexpected" in (outcome["diagnostic"] or "").lower()
    # Both databases (and the temp one) are preserved untouched.
    assert set(gateway.dbs) == before_names
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before_shop
    assert restarted.restore_journal.load()["state"] == ROLLBACK_REQUIRED
    # Idempotent retry stays blocked and changes nothing.
    again = restarted.recover_pending_restore()
    assert again["status"] == "blocked"
    assert set(gateway.dbs) == before_names


def test_ambiguous_assets_recovery_blocks_preserving_database(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    assets = service.assets_directory
    assets.mkdir(parents=True)
    (assets / "new.txt").write_text("new", encoding="utf-8")
    # previous assets directory is missing although the journal claims one
    # existed -> ambiguous, nothing may be deleted or renamed.
    old_db = gateway.dbs.pop("shop")
    gateway.dbs["shop"] = {"revision": gateway.head, "tables": _empty_inventory()}
    gateway.dbs[f"kpos_prev_{JOURNAL_TOKEN}"] = old_db
    _journal_start(service, state=ASSETS_SWAPPED, assets_had_previous=True)
    before_names = set(gateway.dbs)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "blocked"
    assert gate.blocked_reason
    assert set(gateway.dbs) == before_names
    assert (assets / "new.txt").exists()


def test_corrupt_journal_blocks_safely(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    service.directory.mkdir(parents=True, exist_ok=True)
    (service.directory / journal_module.JOURNAL_FILENAME).write_text(
        "{not json", encoding="utf-8"
    )
    before = json.dumps(gateway.dbs["shop"], sort_keys=True)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "blocked"
    assert gate.blocked_reason
    assert json.dumps(gateway.dbs["shop"], sort_keys=True) == before


def test_journal_rejects_unsafe_database_names(tmp_path):
    gateway = FakeGateway()
    _seed_destination(gateway)
    (service, _gate), _events = _service(gateway, tmp_path)
    journal = _journal_start(
        service, state=TEMPORARY_DATABASE_VERIFIED, assets_had_previous=False
    )
    record = journal.load()
    record["temp_db"] = "postgres"
    journal._write(record)
    before = set(gateway.dbs)

    restarted, gate = _restart_service(gateway, tmp_path)
    outcome = restarted.recover_pending_restore()

    assert outcome["status"] == "blocked"
    assert set(gateway.dbs) == before
    assert gate.blocked_reason


def test_recovery_block_returns_503_with_diagnostic(tmp_path):
    from app.business_backup.maintenance import GATE

    GATE.block("restore state is ambiguous", state=ROLLBACK_REQUIRED)
    client = TestClient(app)
    try:
        resp = client.get("/api/v1/products")
        assert resp.status_code == 503
        error = resp.json()["error"]
        assert error["code"] == "RESTORE_RECOVERY_REQUIRED"
        assert error["details"]["state"] == ROLLBACK_REQUIRED
        assert "ambiguous" in error["details"]["diagnostic"]
        # Backup routes are also blocked while recovery is unresolved.
        blocked_backup = client.get("/api/v1/business-backups")
        assert blocked_backup.status_code == 503
        assert client.get("/api/v1/health/live").status_code == 200
    finally:
        GATE.clear_block()


def test_startup_blocks_when_recovery_journal_is_unreadable(tmp_path, monkeypatch):
    from app.business_backup.maintenance import GATE

    monkeypatch.setattr(settings, "DATA_DIR", str(tmp_path))
    journal_dir = tmp_path / "business_backups"
    journal_dir.mkdir(parents=True)
    (journal_dir / journal_module.JOURNAL_FILENAME).write_text(
        "not a journal", encoding="utf-8"
    )
    try:
        # The TestClient context starts the real lifespan (startup recovery).
        with TestClient(app) as client:
            assert GATE.blocked_reason is not None
            resp = client.get("/api/v1/products")
            assert resp.status_code == 503
            assert resp.json()["error"]["code"] == "RESTORE_RECOVERY_REQUIRED"
    finally:
        GATE.clear_block()


def test_restore_route_releases_request_session_before_restore():
    """The API's own auth session must not trip the active-transaction guard."""
    from app.api import dependencies as deps
    from app.api.v1 import business_backups as api_module
    from app.db.session import get_db

    class FakeSession:
        closed = False

        def close(self):
            self.closed = True

    class FakeUser:
        id = uuid.uuid4()

        def has_permission(self, _scope):
            return True

    class FakeService:
        def restore_file(self, path, *, password, confirm, actor_id):
            observed["session_closed"] = session.closed
            observed["actor_id"] = actor_id
            observed["confirm"] = confirm
            return {
                "restored": True,
                "backup_filename": "backup.kposbackup",
                "schema_revision": "f3c9a1d7e5b2",
                "migration_applied": False,
                "safety_backup_id": 7,
                "safety_backup_filename": "kpos_safety_x.kposbackup",
                "previous_database": f"kpos_prev_{JOURNAL_TOKEN}",
                "previous_assets_directory": None,
                "assets_restored": 1,
                "counts": {"products": 2},
                "verification": {"problems": 0},
            }

    session = FakeSession()
    observed: dict = {}
    app.dependency_overrides[deps.get_current_user] = lambda: FakeUser()
    app.dependency_overrides[get_db] = lambda: session
    app.dependency_overrides[api_module._service] = lambda: FakeService()
    try:
        client = TestClient(app)
        resp = client.post(
            "/api/v1/business-backups/restore",
            files={"file": ("backup.kposbackup", b"encrypted")},
            data={"password": PASSWORD, "confirm": "true"},
        )
        assert resp.status_code == 200, resp.text
        assert observed == {
            "session_closed": True,
            "actor_id": observed["actor_id"],
            "confirm": True,
        }
    finally:
        app.dependency_overrides.clear()
