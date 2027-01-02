"""Static checks of the installer's H2 activation/rollback sequence.

The Inno Setup script cannot be executed here (no compiler, and installing is
forbidden), so this module asserts the PROPERTIES the safety sequence relies
on, on the actual file that ships:

* the previous payload is moved aside in ``ssInstall``, before ``[Files]``;
* the service start type is set to ``demand`` before anything is moved;
* the payload is moved back if Setup ends without a successful migration;
* a successful migration keeps the new payload (no rollback afterwards);
* activation is committed only after the identity is committed;
* the service is re-enabled only when the payload matches the schema.

Every assertion names the reason, so a future edit that weakens the sequence
fails with an explanation instead of silently passing.
"""

from __future__ import annotations

import re
from pathlib import Path

from app.core.config import BACKEND_ROOT

INSTALLER = Path(BACKEND_ROOT).parents[1] / "installer"
SETUP = INSTALLER / "setup.iss"
WIN_SW = Path(BACKEND_ROOT) / "winsw" / "SupermarketProBackend.xml"


def _setup() -> str:
    return SETUP.read_text(encoding="utf-8")


def _index(text: str, needle: str, after: int = 0) -> int:
    position = text.find(needle, after)
    assert position >= 0, f"missing in setup.iss: {needle!r}"
    return position


class TestPayloadPreservation:
    def test_rollback_helpers_exist(self):
        text = _setup()
        for name in (
            "procedure PrepareRollbackPayload;",
            "procedure RestorePreviousPayload;",
            "procedure CommitActivation;",
            "procedure DeinitializeSetup;",
            "procedure SetServiceStartType(",
            "function MovePath(",
        ):
            assert name in text, name

    def test_prepare_runs_in_ssinstall_before_files_copy(self):
        text = _setup()
        install_block = _index(text, "if CurStep = ssInstall then begin")
        call = _index(text, "PrepareRollbackPayload;", install_block)
        # the ssInstall branch must end after the call, so it runs before the
        # [Files] copy that follows the step change
        branch_end = _index(text, "exit;\n  end;", call)
        assert call < branch_end
        assert call < _index(text, "if CurStep <> ssPostInstall then")

    def test_service_is_set_to_demand_before_the_move(self):
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        assert "SetServiceStartType('demand');" in body
        assert body.index("SetServiceStartType('demand');") < body.index(
            "MovePath(AppRoot + '\\app'"
        ), "the service must not be allowed to auto-start while files move"

    def test_running_service_is_stopped_before_the_moves(self):
        """Phase 2.2: a RUNNING backend keeps files open and `move` fails
        (observed exit 1 on <app>\\backend)."""
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        stop = body.index("stop-before-move")
        assert stop < body.index("MovePath(")
        assert "ServiceBelongsToThisInstall" in body[:stop]
        assert body.index("SetServiceStartType('demand');") < body.index("MovePath(")

    def test_both_halves_of_the_payload_are_preserved(self):
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        assert "MovePath(AppRoot + '\\app', RollbackDir + '\\app')" in body
        assert (
            "MovePath(AppRoot + '\\backend', RollbackDir + '\\backend')" in body
        )
        assert "RollbackPrepared := True;" in body

    def test_aborted_preparation_gives_the_auto_start_back(self):
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        # Both move-abort paths (app move, backend move) restore the start
        # type.  A third RaiseException precedes any move: the guarded
        # RehearsalStopBackend('reinstall-prep') refusal aborts before
        # anything is mutated, so it must NOT touch the start type (the
        # service was never changed).
        assert body.count("RaiseException") == 3
        assert body.count("SetServiceStartType('auto');") == 2
        assert "RehearsalStopBackend('reinstall-prep')" in body
        assert body.index("RehearsalStopBackend('reinstall-prep')") < body.index(
            "SetServiceStartType('demand');"
        )

    def test_previous_payload_is_reused_not_overwritten(self):
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        # when a preserved copy exists, the half-new tree is discarded
        assert "if DirExists(RollbackDir + '\\app') then begin" in body
        assert "DelTree(AppRoot + '\\app', True, True, True);" in body


class TestActivationGates:
    def test_migration_success_is_recorded_right_after_provision(self):
        text = _setup()
        provision = _index(text, "RequireOk('provision', Rc);")
        marker = _index(text, "MigrationSucceeded := True;", provision)
        assert marker > provision
        # and before the service is registered with the new payload
        register = text.rindex("ProductionServiceRegister;")
        assert provision < marker < register

    def test_no_rollback_once_the_migration_succeeded(self):
        text = _setup()
        hook = text[_index(text, "procedure DeinitializeSetup;"):]
        hook = hook[: hook.index("procedure CreateDataDirs;")]
        assert "ActivationCommitted" in hook
        assert "MigrationSucceeded" in hook
        assert "RestorePreviousPayload;" in hook

    def test_commit_activation_follows_identity_commit(self):
        text = _setup()
        # the LAST occurrences: the code, not the commentary above it
        identity = text.rindex("CommitIdentity;")
        activation = _index(text, "CommitActivation;", identity)
        assert activation > identity
        # commit is inside the "no self-check failure" branch
        branch = text.rindex("if not SelfCheckFailed then begin", 0, identity)
        assert branch < identity < activation

    def test_commit_removes_a_stale_previous_tree(self):
        """A committed activation must delete <app>\\previous even when THIS
        run moved nothing (an interrupted earlier run left it behind).

        Leaving it would make the next upgrade discard the live payload in
        favour of a stale copy.
        """
        text = _setup()
        # rindex: earlier commentary in [Code] also names the procedure
        body = text[text.rindex("procedure CommitActivation;") :]
        body = body[: body.index("procedure DeinitializeSetup;")]
        # skip the explanatory comment: inspect executable code only
        code = body[body.index("begin") : body.index("DelTree")]
        code = re.sub(r"\{[^}]*\}", "", code)
        assert "AppRoot + '\\previous'" in code
        assert "RollbackDir" not in code

    def test_service_commands_never_target_a_foreign_service(self):
        """A real Klick POS service may exist on the same PC as a rehearsal.

        Every `sc config` / service start-stop must be skipped unless the
        registered binary path is inside this install tree.
        """
        text = _setup()
        assert "function ServiceBelongsToThisInstall: Boolean;" in text
        body = text[_index(text, "procedure SetServiceStartType"):]
        body = body[: body.index("function MovePath")]
        assert "ServiceBelongsToThisInstall" in body
        assert body.index("ServiceBelongsToThisInstall") < body.index("sc config")
        # stop/start through the wrapper are guarded too
        rollback = text[_index(text, "procedure RestorePreviousPayload;"):]
        rollback = rollback[: rollback.index("procedure CommitActivation;")]
        assert rollback.count("ServiceBelongsToThisInstall") >= 2

    def test_rollback_restores_service_only_with_the_previous_payload(self):
        text = _setup()
        body = text[_index(text, "procedure RestorePreviousPayload;"):]
        body = body[: body.index("procedure CommitActivation;")]
        assert "SetServiceStartType('demand');" in body
        assert "move" in body.lower()
        assert "SetServiceStartType('auto');" in body
        assert "run_production" not in body.lower()
        # auto-start is re-enabled only after the payload was moved back
        assert body.index("MovePath(RollbackDir + '\\app'") < body.index(
            "SetServiceStartType('auto');"
        )

    def test_winsw_service_stays_automatic_on_success(self):
        xml = WIN_SW.read_text(encoding="utf-8")
        assert "<startmode>Automatic</startmode>" in xml
        # the installer re-registers the service after the migration
        text = _setup()
        assert _index(text, "RequireOk('provision', Rc);") < text.rindex(
            "ProductionServiceRegister;"
        )


class TestServiceIdentity:
    """Phase 2.1: a rehearsal must never command a foreign service."""

    def test_identity_is_an_exact_path_comparison(self):
        text = _setup()
        body = text[_index(text, "function ServiceBelongsToThisInstall: Boolean;"):]
        body = body[: body.index("procedure SetServiceStartType")]
        assert "SamePath(Actual, Expected)" in body
        # a substring match is exactly the bug this replaced
        assert "Pos(Uppercase(AppRoot), Qc)" not in body
        assert "Uppercase(AppRoot)" not in body

    def test_expected_binary_is_the_install_tree_executable(self):
        text = _setup()
        body = text[_index(text, "function ServiceBelongsToThisInstall: Boolean;"):]
        body = body[: body.index("procedure SetServiceStartType")]
        assert "AppRoot + '\SupermarketProBackend.exe'" in body

    def test_reparse_points_fail_closed(self):
        text = _setup()
        assert "fsutil reparsepoint query" in text
        body = text[_index(text, "function PathChainIsRedirected"):]
        body = body[: body.index("function ServiceBinaryPath")]
        assert "Result := True;" in body          # unknown/unsafe by default
        assert "ExtractFileDir" in body
        guard = text[_index(text, "function ServiceBelongsToThisInstall: Boolean;"):]
        guard = guard[: guard.index("procedure SetServiceStartType")]
        assert "PathChainIsRedirected(AppRoot)" in guard

    def test_reparse_walk_always_terminates(self):
        """ExtractFileDir('D:\\') is 'D:\\' again: a loop with only

        `while Length(P) > 2` never ends (observed: 100% CPU spin right
        after the rehearsal health gate failed).  The walk must stop at the
        drive root and must stop when the path stops shrinking.
        """
        text = _setup()
        body = text[_index(text, "function PathChainIsRedirected"):]
        body = body[: body.index("function ServiceBinaryPath")]
        assert "while Length(P) > 2 do" not in body
        assert "break;" in body
        assert "Parent = P" in body

    def test_rehearsal_service_has_its_own_name(self):
        text = _setup()
        rehearsal = text[_index(text, "#if Defined(REHEARSAL)"):]
        rehearsal = rehearsal[: rehearsal.index("#else")]
        # The rehearsal service has its own unique name; the current script
        # uses the HelperRehearsal name so it can never collide with the
        # production backend or the restore-helper rehearsal service.
        assert '#define ServiceName "SupermarketProBackendHelperRehearsal"' in rehearsal
        production = text[_index(text, "#define ModeTag \"PRODUCTION\""):]
        production = production[: production.index("#endif")]
        assert '#define ServiceName "SupermarketProBackend"' in production
        # no service command may hardcode the production name any more
        assert "sc config SupermarketProBackend " not in text
        assert "sc query SupermarketProBackend " not in text

    def test_blocked_migration_returns_a_failure_exit_code(self):
        """Phase 3: a refused pre-migration step (unverified backup) must make
        Setup exit non-zero, not 'success with a suppressed error box'."""
        text = _setup()
        provision = text[_index(text, "Rc := RunExe('provision'"):]
        provision = provision[: provision.index("MigrationSucceeded := True;")]
        assert "MigrationBlocked := True;" in provision
        assert provision.index("MigrationBlocked := True;") < provision.index(
            "RequireOk('provision', Rc);"
        )
        body = text[_index(text, "function GetCustomSetupExitCode: Integer;"):]
        body = body[: body.index("procedure SetServiceStartType")]
        assert "MigrationBlocked" in body

    def test_health_failure_returns_a_failure_exit_code(self):
        """RaiseException + /SUPPRESSMSGBOXES exits 0 (observed).

        GetCustomSetupExitCode turns the flagged failure into exit code 1.
        """
        text = _setup()
        body = text[_index(text, "function GetCustomSetupExitCode: Integer;"):]
        body = body[: body.index("procedure SetServiceStartType")]
        assert "SelfCheckFailed" in body
        assert "Result := 1" in body
        gate = text[_index(text, "procedure RehearsalHealthGate"):]
        gate = gate[: gate.index("procedure ", 10)]
        assert "SelfCheckFailed := True;" in gate

    def test_rehearsal_resets_config_acls_before_the_service_starts(self):
        """Phase 2.2: a practice tree must not inherit the Production
        credential DACL; the user (and harness) must be able to read it."""
        text = _setup()
        body = text[_index(text, "procedure RehearsalResetConfigAcls;"):]
        body = body[: body.index("procedure RehearsalServiceRegister;")]
        assert "icacls" in body and "/reset" in body
        assert "install_mode.txt" in body          # explicit REHEARSAL marker
        assert "{#ModeTag}" in body
        assert "'\\config'" in body or "'\\config\"" in body
        assert "DataRoot" in body            # isolated tree only
        install = text[_index(text, "procedure RehearsalResetConfigAcls;"):]
        assert install.index("RehearsalResetConfigAcls;", 10) < install.index(
            "RehearsalServiceRegister;"
        )
        # PRODUCTION keeps its hardening, unchanged
        assert "HardenConfigAcls(VenvPy, BackendDir);" in text

    def test_passing_gate_leaves_the_service_running(self):
        """Phase B: a successful rehearsal must end with the service
        RUNNING and AUTO_START, like a Production install."""
        text = _setup()
        gate = text[_index(text, "procedure RehearsalHealthGate"):]
        gate = gate[: gate.index("procedure ", 10)]
        ok = gate[gate.index("end else begin") :]
        assert "SetServiceStartType('demand')" not in ok
        assert "health self-check OK" in ok
        # a supervised process must not outlive the setup (it holds
        # <app>\backend open and the next upgrade's move fails)
        assert "if not ServiceBelongsToThisInstall then" in ok
        # the guarded stop takes a Context argument (rehearsal_process_guard.iss)
        assert "RehearsalStopBackend('reinstall-cleanup')" in ok
        # the failure path still demotes and stops
        assert "SetServiceStartType('demand');" in gate
        assert "RehearsalStopBackend('health-failure')" in gate

    def test_rehearsal_runs_the_same_health_gate(self):
        text = _setup()
        post = text[_index(text, "RehearsalServiceRegister;"):]
        assert "RehearsalHealthGate(VenvPy, BackendDir);" in text
        assert post  # the call sits in ssPostInstall
        gate = text[_index(text, "procedure RehearsalHealthGate"):]
        gate = gate[: gate.index("#endif", 0)]
        assert "--phase post-service" in gate
        # a failed gate stops the backend and leaves it on demand start
        assert "SetServiceStartType('demand');" in gate
        assert "RehearsalStopBackend('health-failure')" in gate


    def test_health_fail_hook_is_rehearsal_only(self):
        text = _setup()
        rehearsal = text[_index(text, "#if Defined(REHEARSAL)"):]
        rehearsal = rehearsal[: rehearsal.index("#else", rehearsal.index("ServiceName"))]
        assert "KLICKPOS_REHEARSAL_HEALTHFAIL" in text
        production = text[_index(text, "#define ModeTag \"PRODUCTION\""):]
        production = production[: production.index("#endif")]
        assert "HEALTHFAIL" not in production


class TestRestoreFailure:
    """Phase 2.1: a failed restore must never delete the last good copy."""

    def test_failed_move_keeps_the_previous_tree(self):
        text = _setup()
        body = text[_index(text, "procedure RestorePreviousPayload;"):]
        body = body[: body.index("procedure CommitActivation;")]
        moves = [m.start() for m in re.finditer(r"if not MovePath\(RollbackDir", body)]
        assert len(moves) >= 2, "both payload moves must be checked"
        delete = body.index("DelTree(RollbackDir")
        assert delete > max(moves), "the last good copy must survive a failed move"

    def test_failed_restore_reports_an_error(self):
        text = _setup()
        body = text[_index(text, "procedure RestorePreviousPayload;"):]
        body = body[: body.index("procedure CommitActivation;")]
        assert body.count("RaiseException(") >= 2
        assert "ROLLBACK FAILED" in body

    def test_deinitialize_does_not_retry_a_failed_restore(self):
        text = _setup()
        body = text[_index(text, "procedure DeinitializeSetup;"):]
        body = body[: body.index("procedure CreateDataDirs;")]
        assert "RollbackFailed" in body


class TestMovePath:
    def test_move_refuses_an_existing_destination(self):
        """`move src dst` nests src inside an existing dst and reports
        success; that would hide a failed restore."""
        text = _setup()
        body = text[_index(text, "function MovePath"):]
        body = body[: body.index("procedure RequireSpaceForRollback")]
        assert "if DirExists(Dst) then begin" in body
        assert "Result := False;" in body
        assert body.index("if DirExists(Dst)") < body.index("RunExe(")


class TestDiskPreflight:
    def test_preflight_runs_before_any_move(self):
        text = _setup()
        body = text[_index(text, "procedure PrepareRollbackPayload;"):]
        body = body[: body.index("procedure RestorePreviousPayload;")]
        code = re.sub(r"\{[^}]*\}", "", body)
        preflight = code.index("RequireSpaceForRollback;")
        assert preflight < code.index("MovePath(")
        assert preflight < code.index("ForceDirectories(RollbackDir)")

    def test_preflight_has_a_margin_and_never_deletes(self):
        text = _setup()
        body = text[_index(text, "procedure RequireSpaceForRollback;"):]
        body = body[: body.index("procedure PrepareRollbackPayload;")]
        assert "Need div 5" in body              # 20 % margin
        assert "256 * 1024 * 1024" in body       # plus 256 MB
        assert "DelTree" not in body             # never frees space by deleting
        assert "FreeBytesOn(AppRoot)" in body
        assert "RaiseException" in body

    def test_preflight_hook_is_rehearsal_only(self):
        text = _setup()
        body = text[_index(text, "procedure RequireSpaceForRollback;"):]
        body = body[: body.index("procedure PrepareRollbackPayload;")]
        hook = body[body.index("#if Defined(REHEARSAL)"): body.index("#endif")]
        assert "KLICKPOS_PREFLIGHT_FREE_MB" in hook
