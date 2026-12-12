"""Recovery ACE: idempotent add, selective removal, ownership guard.

Security contract under test:

* the ONLY entry KlickPOS ever writes is ``(A;;LCRP;;;S-1-5-20)``
  (SERVICE_START + SERVICE_QUERY_STATUS for the backend service account);
* adding it twice (upgrade / reinstall) never duplicates it, and never adds a
  second ACE for the same SID;
* uninstall removes exactly that entry and nothing else — no "restore the
  saved SDDL" behaviour that could wipe later administrator changes;
* a service whose ``sc qc`` data directory is not this product's own
  PostgreSQL is never modified at all (decision D2).
"""
from __future__ import annotations

import importlib.util
from pathlib import Path

BACKEND_ROOT = Path(__file__).resolve().parents[2]
PROJECT_ROOT = Path(__file__).resolve().parents[4]
SETUP_ISS = PROJECT_ROOT / "installer" / "setup.iss"
SELFCHECK_PATH = PROJECT_ROOT / "installer" / "installer_selfcheck.py"

OWNED_DATA_DIR = r"C:\ProgramData\SupermarketPro\postgres\data"
FOREIGN_DATA_DIR = r"C:\Program Files\PostgreSQL\18\data"
SERVICE = "postgresql-supermarketpro-18"

BASE_SDDL = (
    "D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)"
    "(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)"
    "(A;;CCLCSWLOCRRC;;;IU)"
    "S:(AU;FA;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;WD)"
)


def _load_selfcheck():
    spec = importlib.util.spec_from_file_location(
        "installer_selfcheck_recovery", SELFCHECK_PATH
    )
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


sc = _load_selfcheck()
ACE = sc.RECOVERY_ACE


class FakeScm:
    """Minimal ``sc.exe`` stand-in with a mutable service DACL."""

    def __init__(self, sddl: str = BASE_SDDL, data_dir: str = OWNED_DATA_DIR, exists: bool = True):
        self.sddl = sddl
        self.data_dir = data_dir
        self.exists = exists
        self.sdset_calls: list[str] = []

    def __call__(self, argv: list[str]) -> tuple[int, str]:
        command = argv[1].lower()
        if command == "qc":
            if not self.exists:
                return 1060, "The specified service does not exist"
            return 0, (
                f"SERVICE_NAME: {SERVICE}\n"
                "        TYPE               : 10  WIN32_OWN_PROCESS\n"
                '        BINARY_PATH_NAME   : "C:\\PostgreSQL\\bin\\pg_ctl.exe" '
                f'runservice -N "{SERVICE}" -D "{self.data_dir}" -w\n'
                "        START_TYPE         : 2   AUTO_START\n"
            )
        if command == "sdshow":
            return 0, self.sddl + "\n"
        if command == "sdset":
            self.sdset_calls.append(argv[3])
            self.sddl = argv[3]
            return 0, "SUCCESS"
        return 1, f"unexpected command {argv}"


# ── Pure SDDL operations ────────────────────────────────────────────────


def test_add_is_idempotent_and_preserves_everything_else():
    once, changed, note = sc.ensure_recovery_ace(BASE_SDDL)
    assert changed and note == "added"
    assert once.count(ACE) == 1
    assert once.startswith("D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)")
    assert once.endswith("S:(AU;FA;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;WD)")

    twice, changed_again, note_again = sc.ensure_recovery_ace(once)
    assert changed_again is False
    assert note_again == "present"
    assert twice == once


def test_no_second_ace_is_added_for_an_existing_sid_grant():
    existing = "D:(A;;RP;;;S-1-5-20)"
    result, changed, note = sc.ensure_recovery_ace(existing)
    assert changed is False
    assert note == "sid_present_other_rights"
    assert result == existing


def test_removal_strips_only_the_exact_ace():
    with_ace, _, _ = sc.ensure_recovery_ace(BASE_SDDL)
    stripped, changed, note = sc.strip_recovery_ace(with_ace)
    assert changed and note == "removed"
    assert ACE not in stripped
    assert stripped == BASE_SDDL


def test_removal_keeps_a_different_grant_for_the_same_account():
    sddl = "D:(A;;RP;;;S-1-5-20)(A;;CCLCSWRPWPDTLOCRRC;;;SY)"
    with_ace, _, _ = sc.ensure_recovery_ace(sddl)
    stripped, _, _ = sc.strip_recovery_ace(with_ace)
    assert "(A;;RP;;;S-1-5-20)" in stripped, "an unrelated grant must survive"
    assert ACE not in stripped


def test_removal_is_a_no_op_when_the_ace_is_absent():
    result, changed, note = sc.strip_recovery_ace(BASE_SDDL)
    assert changed is False and note == "absent"
    assert result == BASE_SDDL


# ── End-to-end (fake SCM) ───────────────────────────────────────────────


def test_grant_on_the_owned_service_verifies_and_preserves_entries():
    scm = FakeScm()
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 0
    assert len(scm.sdset_calls) == 1
    assert scm.sddl.count(ACE) == 1
    # Unrelated entries are all still there.
    for entry in (
        "(A;;CCLCSWRPWPDTLOCRRC;;;SY)",
        "(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)",
        "(A;;CCLCSWLOCRRC;;;IU)",
    ):
        assert entry in scm.sddl


def test_upgrade_and_reinstall_never_write_a_second_ace():
    scm = FakeScm()
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 0
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 0
    assert len(scm.sdset_calls) == 1, "second run must not call sc sdset"
    assert scm.sddl.count(ACE) == 1


def test_shared_or_external_postgres_is_never_modified():
    # The installer asks to grant on a service whose data directory is a
    # shared/external PostgreSQL: the ownership proof must refuse.
    scm = FakeScm(data_dir=FOREIGN_DATA_DIR)
    rc = sc.run_recovery_acl("postgresql-x64-18", OWNED_DATA_DIR, runner=scm)
    assert rc == 3
    assert scm.sdset_calls == []
    assert scm.sddl == BASE_SDDL


def test_missing_service_is_refused_without_touching_anything():
    scm = FakeScm(exists=False)
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 3
    assert scm.sdset_calls == []


def test_uninstall_removes_only_the_product_ace():
    scm = FakeScm()
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 0
    assert ACE in scm.sddl
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, remove=True, runner=scm) == 0
    assert ACE not in scm.sddl
    assert scm.sddl == BASE_SDDL
    # Idempotent: a second uninstall pass changes nothing.
    calls = len(scm.sdset_calls)
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, remove=True, runner=scm) == 0
    assert len(scm.sdset_calls) == calls


def test_uninstall_preserves_an_administrator_added_entry():
    scm = FakeScm()
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, runner=scm) == 0
    # An administrator grants something after installation.
    scm.sddl = scm.sddl.replace(
        "S:", "(A;;LCRP;;;S-1-5-32-544)S:", 1
    )
    assert sc.run_recovery_acl(SERVICE, OWNED_DATA_DIR, remove=True, runner=scm) == 0
    assert "(A;;LCRP;;;S-1-5-32-544)" in scm.sddl
    assert ACE not in scm.sddl


def test_owned_service_on_the_wrong_port_is_never_modified(tmp_path):
    (tmp_path / "postgresql.conf").write_text("port = 5433\n", encoding="utf-8")
    scm = FakeScm(data_dir=str(tmp_path))
    rc = sc.run_recovery_acl(SERVICE, str(tmp_path), pg_port=5432, runner=scm)
    assert rc == 3, "an instance on another port is not this installation"
    assert scm.sdset_calls == []
    assert scm.sddl == BASE_SDDL


def test_owned_service_on_the_configured_port_is_granted(tmp_path):
    (tmp_path / "postgresql.conf").write_text(
        "# our instance\nport = 5432\n", encoding="utf-8"
    )
    scm = FakeScm(data_dir=str(tmp_path))
    assert sc.run_recovery_acl(SERVICE, str(tmp_path), pg_port=5432, runner=scm) == 0
    assert ACE in scm.sddl


def test_unreadable_conf_falls_back_to_the_other_proofs(tmp_path):
    """No postgresql.conf: data dir + service name still decide."""
    scm = FakeScm(data_dir=str(tmp_path))
    assert sc.run_recovery_acl(SERVICE, str(tmp_path), pg_port=5432, runner=scm) == 0
    assert ACE in scm.sddl


# ── Installer wiring (static contract) ──────────────────────────────────


def test_setup_writes_the_exact_owned_service_name():
    source = SETUP_ISS.read_text(encoding="utf-8", errors="replace")
    assert "procedure EnsurePgServiceName(const VenvPy, BackendDir: string);" in source
    assert "if not OurPostgresServerPresent then begin" in source
    # The byte-level patch lives in installer_selfcheck.py; the whole-file
    # rewrite that used to normalise the encoding and line endings of the
    # operator's .env must not come back.
    assert "--phase pg-service-env" in source
    assert '--service "{#PgServiceName}"' in source
    assert "EnsurePgServiceName(VenvPy, BackendDir);" in source
    assert "SaveStringsToFile(EnvFile" not in source


def test_setup_runs_the_acl_only_for_the_owned_server():
    source = SETUP_ISS.read_text(encoding="utf-8", errors="replace")
    start = source.index("procedure RunPgRecoveryAcl")
    body = source[start : start + 1200]
    assert "if not OurPostgresServerPresent then begin" in body
    assert "--phase recovery-acl" in body
    assert "--service \"{#PgServiceName}\"" in body
    assert "--pg-port" in body, "the port is part of the ownership proof"


def test_uninstall_removes_the_ace_and_does_not_restore_a_saved_sddl():
    source = SETUP_ISS.read_text(encoding="utf-8", errors="replace")
    assert "--phase recovery-acl --remove" in source
    assert "pg_service_sddl.txt" not in source, (
        "uninstall must remove only the KlickPOS ACE, never restore a whole "
        "saved security descriptor"
    )
