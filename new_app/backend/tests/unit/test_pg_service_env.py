"""PG_SERVICE_NAME patch of config\\.env: one line, no collateral damage.

The installer records the exact name of the PostgreSQL service it owns in
``<DATA_DIR>\\config\\.env`` so the backend watchdog knows which service it
may start.  The contract under test:

* a correct value is not written at all (the file keeps its bytes AND its
  timestamp — an upgrade of a working install changes nothing);
* when a change is needed, exactly that one line changes: every other
  setting, comment, the encoding (UTF-8 without/with BOM) and the line
  endings stay byte-for-byte identical;
* a commented-out key is never matched, a missing key is appended with the
  file's own line ending, and a missing file is never created here.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[4]
SELFCHECK_PATH = PROJECT_ROOT / "installer" / "installer_selfcheck.py"


def _load_selfcheck():
    spec = importlib.util.spec_from_file_location(
        "installer_selfcheck_pg_service_env", SELFCHECK_PATH
    )
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


sc = _load_selfcheck()
KEY = "PG_SERVICE_NAME"
VALUE = "postgresql-supermarketpro-18"

BASE_LF = (
    b"APP_ENV=production\n"
    b"DATABASE_URL=postgresql://app_user@127.0.0.1:5432/supermarket_pro\n"
    b"LICENSE_ENFORCEMENT=on\n"
    b"LAN_MODE=0\n"
)


# ── ensure_env_setting: the pure byte-level patch ─────────────────────────


def test_correct_value_is_left_untouched():
    raw = BASE_LF + b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n"
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "unchanged"
    assert new is raw  # the caller must not write


def test_missing_key_is_appended_with_lf_when_the_file_uses_lf():
    new, status = sc.ensure_env_setting(BASE_LF, KEY, VALUE)
    assert status == "appended"
    assert new == BASE_LF + b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n"


def test_missing_key_is_appended_with_crlf_when_the_file_uses_crlf():
    raw = BASE_LF.replace(b"\n", b"\r\n")
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "appended"
    assert new == raw + b"PG_SERVICE_NAME=" + VALUE.encode() + b"\r\n"


def test_missing_key_after_a_last_line_without_newline_stays_separate():
    raw = b"APP_ENV=production\nLAN_MODE=0"
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "appended"
    assert new == raw + b"\nPG_SERVICE_NAME=" + VALUE.encode() + b"\n"
    assert b"LAN_MODE=0PG_SERVICE_NAME" not in new


def test_empty_value_is_filled_and_every_other_byte_is_kept():
    raw = (
        b"APP_ENV=production\r\n"
        b"# keep this comment\r\n"
        b"PG_SERVICE_NAME=\r\n"
        b"PG_PORT=5432\r\n"
    )
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "updated"
    assert new == (
        b"APP_ENV=production\r\n"
        b"# keep this comment\r\n"
        b"PG_SERVICE_NAME=" + VALUE.encode() + b"\r\n"
        b"PG_PORT=5432\r\n"
    )
    assert new.count(b"\r\n") == raw.count(b"\r\n")
    assert new.replace(VALUE.encode(), b"") == raw


def test_utf8_bom_and_non_ascii_comments_survive():
    raw = b"\xef\xbb\xbf" + (
        "# Кафе Ключ\r\nDATABASE_URL=postgresql://app_user@x/db\r\n"
        "PG_SERVICE_NAME=\r\n"
    ).encode("utf-8")
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "updated"
    assert new.startswith(b"\xef\xbb\xbf# \xd0\x9a\xd0\xb0\xd1\x84\xd0\xb5")
    assert b"\r\n" in new and b"\n" not in new.replace(b"\r\n", b"")
    assert b"# \xd0\x9a\xd0\xb0\xd1\x84\xd0\xb5 \xd0\x9a\xd0\xbb\xd1\x8e\xd1\x87" in new


def test_a_commented_key_is_never_matched():
    raw = b"# PG_SERVICE_NAME=somebody-else\nAPP_ENV=production\n"
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "appended"
    assert b"# PG_SERVICE_NAME=somebody-else\n" in new
    assert new.endswith(b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n")


def test_duplicate_active_lines_are_all_set():
    raw = (
        b"PG_SERVICE_NAME=\n"
        b"APP_ENV=production\n"
        b"PG_SERVICE_NAME=old-name\n"
    )
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "updated"
    assert new == (
        b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n"
        b"APP_ENV=production\n"
        b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n"
    )
    assert b"old-name" not in new


def test_prefix_of_another_key_is_not_matched():
    raw = b"PG_SERVICE_NAME_OLD=x\nAPP_ENV=production\n"
    new, status = sc.ensure_env_setting(raw, KEY, VALUE)
    assert status == "appended"
    assert b"PG_SERVICE_NAME_OLD=x\n" in new


# ── run_pg_service_env: the file-level behaviour ──────────────────────────


def _write_env(tmp_path: Path, data: bytes) -> Path:
    config = tmp_path / "config"
    config.mkdir()
    path = config / ".env"
    path.write_bytes(data)
    return path


def test_run_does_not_write_when_the_value_is_already_correct(tmp_path):
    raw = BASE_LF + b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n"
    path = _write_env(tmp_path, raw)
    before = path.stat().st_mtime_ns
    assert sc.run_pg_service_env(tmp_path, VALUE) == 0
    assert path.read_bytes() == raw
    assert path.stat().st_mtime_ns == before


def test_run_does_not_touch_unrelated_settings(tmp_path):
    raw = BASE_LF + b"PG_SERVICE_NAME=\nSERVER_ID=shop-7\n"
    path = _write_env(tmp_path, raw)
    assert sc.run_pg_service_env(tmp_path, VALUE) == 0
    after = path.read_bytes()
    assert b"PG_SERVICE_NAME=" + VALUE.encode() + b"\n" in after
    for line in (b"APP_ENV=production", b"LICENSE_ENFORCEMENT=on",
                 b"LAN_MODE=0", b"SERVER_ID=shop-7"):
        assert line in after
    assert after.replace(VALUE.encode(), b"") == raw


def test_run_creates_no_file_and_no_temp_file_when_env_is_missing(tmp_path):
    (tmp_path / "config").mkdir()
    assert sc.run_pg_service_env(tmp_path, VALUE) == 0
    assert list((tmp_path / "config").iterdir()) == []


def test_run_returns_usage_error_without_a_service_name(tmp_path):
    _write_env(tmp_path, BASE_LF)
    assert sc.run_pg_service_env(tmp_path, "") == 2


def test_run_leaves_no_temp_file_behind(tmp_path):
    path = _write_env(tmp_path, BASE_LF)
    assert sc.run_pg_service_env(tmp_path, VALUE) == 0
    assert [p.name for p in path.parent.iterdir()] == [".env"]
