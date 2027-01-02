# KlickPOS Backup & Restore — Deployment Rehearsal and Independent Acceptance Report

Date: 2026-12-29
Repository: `D:\prjts\supermarket_logiciel 2`
HEAD (unchanged): `3faeb2dbcaedb447e2f9803aa3bef1485eab1c99`

**Acceptance status: NOT Production-ready.** The helper security model, real named-pipe and PostgreSQL tests, cross-installation restore tests, and full Flutter suite pass. However, real Windows service installation, installer upgrade/repair/uninstall, real Windows service restart recovery, and real two-PC UI restore could not be executed on this non-elevated machine without Inno Setup or WinSW. Those items remain open and must not be assumed.

---

## 1. Git status and HEAD

```
HEAD 3faeb2dbcaedb447e2f9803aa3bef1485eab1c99
Staged changes: none
```

Unstaged modified files (pre-existing work, not created by this verification):
```
 M installer/setup.iss
 M new_app/backend/app/api/v1/router.py
 M new_app/backend/app/core/config.py
 M new_app/backend/app/core/constants.py
 M new_app/backend/app/licensing/guard.py
 M new_app/backend/app/main.py
 M new_app/backend/pyproject.toml
 M new_app/lib/core/constants.dart
 M new_app/lib/core/strings.dart
 M new_app/lib/features/licensing/license_providers.dart
 M new_app/lib/features/licensing/licensing_screen.dart
 M new_app/lib/features/settings/settings_screen.dart
 M new_app/lib/router/app_router.dart
 M new_app/pubspec.yaml
 M new_app/test/helpers/settings_fake_adapter.dart
 M new_app/test/unit/localization_parity_test.dart
 M new_app/test/widget/licensing_route_test.dart
 M new_app/windows/runner/Runner.rc
```
Untracked files: `docs/quality/*` (three earlier docs plus this report), `label_print_changes.txt`, `tatus`, and the backup subsystem files under `new_app/backend/app/business_backup/`, `new_app/backend/app/api/v1/business_backups.py`, `new_app/backend/app/schemas/business_backup.py`, the business-backup/restore-helper tests, `new_app/backend/winsw/KlickPOSRestoreHelper.xml`, `render_helper_service_xml.ps1`, `new_app/lib/features/business_backup/`, and the Flutter backup tests.

No commit, push, stage, reset, clean, or destructive command was used. An isolated read-only baseline worktree was created at `/tmp/kpos_baseline` (detached at HEAD) only to reproduce test failures, then removed.

## 2. Files created / modified / deleted

* Created this verification report only: `docs/quality/final_deployment_rehearsal_report.md`.
* No source, test, installer, or configuration file was modified in this verification phase.
* No file was deleted from the project. Temporary verification files and the baseline worktree were outside the project and removed.

## 3. Independent security audit of the actual implementation

Files inspected: `helper_config.py`, `helper_winapi.py`, `helper_server.py`, `helper_client.py`, `helper_provision.py`, `helper_protocol.py`, `service.py`, `gateway.py`, `maintenance.py`, `journal.py`, `installer/setup.iss`, `winsw/KlickPOSRestoreHelper.xml`, `winsw/render_helper_service_xml.ps1`.

| Check | Finding |
|---|---|
| Named pipe ACL | `helper_config.pipe_sddl` returns `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x12019b;;;<backend SID>)`, rejects Everyone/Authenticated Users/Builtin Users SIDs, and `create_pipe_instance` passes it to `CreateNamedPipeW` with `PIPE_REJECT_REMOTE_CLIENTS`. Only first instance uses `FILE_FLAG_FIRST_PIPE_INSTANCE`. |
| Exact backend SID | Server reads the client PID with `GetNamedPipeClientProcessId`, gets its token SID with `OpenProcessToken`/`TokenUser`, and requires `sid == config.client_sid`; also requires normalized full image path == configured `client_exe`. Failure is audited as `denied` and the handle is closed without reading a message. |
| Caller executable/process | Both server and client verify the peer image (`_verify_caller`; client checks `GetNamedPipeServerProcessId` + `QueryFullProcessImageNameW` against configured `server_exe`). |
| HMAC and secret protection | Request/response signed with HMAC-SHA256 over canonical JSON, `hmac.compare_digest`; key is 64-hex per-install file. Server config, which contains helper DB credentials, is ACL-protected for helper account + SYSTEM + Administrators only; the backend has no read grant. Client config is secret-free. Errors return fixed codes and empty messages; no database error text is returned. |
| Timestamp/replay | Request timestamp must be within 90 s; authenticated `(request_id, nonce)` is recorded in `ReplayGuard` for 180 s and duplicates return `REPLAY`. |
| Strict message/token validation | Messages capped at 16 KiB; allowed fields are exact; `id`/`nonce` must be 32 lowercase hex; `version` must equal 1; `token` must match `^[0-9a-f]{12}$`. Unknown actions and extra fields are refused. |
| Fixed database operations | In `helper_server.handle_payload`, `create_restore_database` calls `default_create_database` with `f"kpos_restore_{token}"` and the configured owner role. The four rename actions call `_rename_names(action, token, destination)` which derives only `destination`, `kpos_prev_<token>`, `kpos_restore_<token>`, `kpos_failed_<token>`. `default_create_database` executes `CREATE DATABASE <Identifier> OWNER <Identifier>`; `default_rename_database` executes `ALTER DATABASE <Identifier> RENAME TO <Identifier>`. Both use `psycopg2.sql.Identifier`; no caller string reaches SQL text. There is no DROP, SELECT, or arbitrary connection action in the helper protocol. |
| Database ownership/ACL | Helper creates the temp DB owned by the configured owner role (verified with app role lacking `CREATEDB`). Restore service captures destination ownership/ACLs, re-applies them to the restored DB via `gateway.apply_ownership`, then verifies owner CONNECT/USAGE/SELECT. |
| Arbitrary names/SQL | Client sends only action + validated token; server re-derives all names. Attempts with extra fields, bad token, unknown action, wrong key, stale timestamp, or replayed request are refused. Helper DB role has only LOGIN+CREATEDB (no superuser/createrole) and is a member of the owner role. |
| Timeout/disconnect | Client thread bounded by config timeout; receive is deadline-bounded; client returns `HELPER_TIMEOUT` or `HELPER_UNAVAILABLE`; server receive timeout per request; `flush_pipe` before disconnect; failed pipes close cleanly. |
| Audit log | JSON-lines fields: time, request id, action, token, outcome, error code, caller pid/sid/exe. Secret-like keys (`password`, `secret`, `credential`, `mac`, `key`) are filtered. Test `test_audit_log_is_structured_and_contains_no_secrets` checks no secret material. |
| POS independence | Backend only loads/uses helper inside backup/restore paths when enabled; startup does not require helper. Installer helper step is best-effort and logs failures while POS install/start continues. |

### Helper privilege finding (must be understood before Production enablement)

The helper PostgreSQL role is `LOGIN CREATEDB NOSUPERUSER NOCREATEROLE` and member of `app_user`. This is required so the helper can create a database owned by `app_user` and rename that database. The fixed protocol cannot create, rename, or drop arbitrary databases. However, the helper's PostgreSQL credential itself, if stolen, could `SET ROLE app_user` because of membership, and as `CREATEDB` could create databases; it cannot be superuser or create roles. The credential exists only in the ACL-protected server config and is never returned by the helper protocol or API. This residual risk is unchanged from the documented design and cannot be removed without redesigning the role model.

## 4. Helper privilege and protocol evidence

* `tests/unit/test_restore_helper.py` (15 passed) covers token/field validation, response authentication, replay, create namespace restriction, unauthenticated refusal, error mapping/no secret leak, audit redaction, narrow SDDL, config validation, fail-closed client, service helper path, helper-unavailable safety, helper create failure, and recovery rename routing.
* `tests/integration/test_restore_helper_pg.py` (5 passed): real Windows named pipe + real scratch PostgreSQL:
  * restore with app role lacking `CREATEDB` succeeds through helper; ownership stays with app role; temp DB removed; previous DB preserved; provider/app role cannot be changed; wrong server executable identity fails closed; stopped helper causes `RESTORE_HELPER_UNAVAILABLE` with destination unchanged;
  * unlisted SID (LocalService) cannot use the pipe;
  * interrupted request times out safely;
  * provisioning writes protected config files with no Everyone/Users access, backend SID absent from server config, key/password preserved on repeat configure;
  * role provisioning is least-privilege and idempotent.
* `app_user` was not granted `CREATEDB` by any test or code path.

## 5. Real Windows service installation and restart evidence

**Not verified.** This session is not elevated (`net session` exit 2), Inno Setup (`ISCC.exe`) is not installed, and no WinSW executable is present in the repository. Installing a test Windows service on the live Production machine was not attempted because it could interfere with the running Production `SupermarketProBackend` service and requires administrator rights.

Available evidence instead:
* `render_helper_service_xml.ps1` executed successfully against an isolated path and validated the rendered XML (service id, `NT AUTHORITY\LocalService`, executable, `<depend>` PostgreSQL line).
* Service registration code, WinSW template (Automatic start, bounded 30 s/60 s restart, log rotation under `helper_logs`), and installer best-effort hook were inspected.
* `SupermarketProBackend` remains Running and untouched; `KlickPOSRestoreHelper` does not exist (`sc query` error 1060).

## 6. Installer upgrade, repair, and uninstall evidence

**Not executed as an installer.** `installer/setup.iss` was inspected:
* `InstallRestoreHelper` runs after `ProductionServiceRegister` in PRODUCTION, passes data/install dirs and wrapper/XML script, logs failure without failing install or POS startup.
* `helper_provision.configure` is idempotent: preserves existing helper password and key, preserves/re-applies ACLs, reconfigures role flags without changing `app_user`, re-renders service XML, stops/unregisters/registers/starts helper.
* Uninstall removes only helper service/wrapper/XML (helper logs/config/role and data root preserved), then backend service; license state behavior is existing code.

What was tested without elevation: `helper_provision.configure` against isolated config/data dirs and scratch PostgreSQL (protected ACLs, secret-free client config, key/password preservation on second run); XML renderer; `install_service`/`uninstall_service` code paths not executed because no WinSW binary and not elevated.

## 7. Cross-PC UI restore evidence

**Not verified on two real PCs or through a running Flutter UI.** Elevated service installation and a second Windows machine/installation were not available.

Evidence from real PostgreSQL/asset integration tests (`test_business_backup_pg.py`, 5 passed; `test_restore_helper_pg.py`, 5 passed):
* independent source and destination databases/service paths, encrypted backup creation, inspect/preview, restore into a separate destination, table row counts/fingerprints/foreign keys/sequences/assets verified, safety backup and previous database/assets preserved, destination license state untouched, source license/activation not copied;
* restored database ownership and permissions preserved; app role still connects;
* real helper pipe restore with app role lacking `CREATEDB` passed;
* invalid/corrupt archive and unsupported schema are covered by existing integration/unit tests; failed post-switch verification and helper unavailability covered by unit/integration tests.

UI behavior is covered by widget tests, not visual QA on a running release UI.

## 8. Crash recovery evidence

**Actual Windows service restart recovery was not tested.** Crash recovery proof remains subprocess fault injection: `_restore_crash_worker.py` kills a real restore process at 14 transitions against real scratch PostgreSQL and asset directories, then `recover_pending_restore_on_startup()` is called on restart; test `test_crash_at_every_restore_transition_recovers_on_restart` passed. A helper-path recovery rename route is unit-tested; no real service kill/restart at each phase was possible.

## 9. Complete backend failure investigation

Full backend run (`python -m pytest -q --no-header`): **4935 passed, 1818 skipped, 10 failed, 13 errors in 38:33**.

| Failure/error | Exception | Cause | Baseline evidence |
|---|---|---|---|
| `tests/unit/test_phase16_devices.py::test_discovery_is_off_by_default` | `AssertionError: assert 8000 == 53109` (`DISCOVERY_PORT` vs `PORT`) | Local `.env` configuration/port mismatch; unrelated to backup | Reproduced on clean HEAD worktree `/tmp/kpos_baseline`: fails identically |
| 5 more `test_phase16_devices.py` tests (`test_loopback_local_pos_is_allowed_without_device_headers`, `test_remote_lan_client_without_device_headers_is_401`, `test_remote_lan_client_with_unpaired_device_is_403`, `test_loopback_still_cannot_skip_jwt`, `test_lan_mode_off_is_unchanged_for_loopback_and_remote_peers`) | `TypeError: TestClient.__init__() got an unexpected keyword argument 'client'` | Installed Starlette 0.38.6 / httpx 0.27.2 does not accept the test harness `client=(host, port)` argument; dependency/test-harness incompatibility, unrelated to backup | Reproduced on clean HEAD worktree: fails identically |
| 4 `tests/unit/test_trial_lan_compat.py` tests (`test_license_guard_is_the_last_router_dependency`, `test_active_trial_leaves_the_server_pos_working_over_loopback`, `test_expired_trial_blocks_the_server_pos_over_loopback`, `test_device_errors_are_never_masked_by_licensing`) | Same `TestClient.__init__() ... 'client'` TypeError | Same dependency/harness incompatibility | Reproduced on clean HEAD worktree (one sampled fails identically) |
| 13 errors in `tests/integration/test_upgrade_0045_purchase_returns.py` (setup fixture) | `psycopg2.OperationalError: connection to server at "localhost" (::1), port 5432 failed: server closed the connection unexpectedly` | Fixture connects to local PostgreSQL only if reachable; during the full run the server connection dropped at setup (same test rerun independently safely skips 13 tests because the isolation guard requires `SUPERMARKET_PG_ISOLATED_DATA_DIR`, which is not set). No backup code runs and no assertion failed. Environment/DB availability, not implementation. | Isolated rerun: `13 skipped` (guard intact); no scratch database created |

None of these 10 failures or 13 errors touch backup/restore/helper code. No test or assertion was weakened.

Targeted backup/restore suites all passed: 72 passed (business backup unit + license unit + helper unit + helper PG + backup PG), 193 s.

## 10. Full backend and Flutter regression results

* Backend full suite: `4935 passed, 1818 skipped, 10 failed, 13 errors in 2313.69 s` — classification above; all failures/errors pre-existing or environment-only.
* Backend targeted backup/restore/helper: `72 passed in 193.33 s`.
* Flutter full suite (`flutter test --concurrency=2`): `3817 passed, 2 skipped, 1 failed in 13:19` — only the pre-existing `test/unit/receipts_providers_test.dart: receipts controller valid custom range change resets pagination after page 2` fails; re-verified independently.
* Flutter focused suites after the licensing sync fix: 50 passed (license activation, licensing route, backup screen, localization parity); earlier focused set 39 passed.
* `flutter analyze` on touched Dart files: **No issues found**.
* No changes were made after these runs, so these results apply to the current working tree.

## 11. Localization and UI regression evidence

Widget tests cover ar/fr/en backup screens, Arabic wrong-password message (now Arabic, not English), corruption/error messages, restore preview/confirmation/success/failure, helper-unavailable error, expired-trial backup access, admin/cashier authorization, and licensing banner states. No live UI visual or interactive RTL/French QA was performed. Normal POS routes and business tests remain covered by the full Flutter suite with only the pre-existing failure.

## 12. Remaining limitations and Production safety confirmation

Open items that block the acceptance rule:
1. No real Windows service installation, installer run, upgrade, repair, uninstall, or reinstallation was performed.
2. No real Windows service restart crash recovery at each restore phase was performed.
3. No real two-PC administrator UI restore was confirmed end to end; evidence is service/API-level with real PostgreSQL and widget tests.
4. Helper role membership in `app_user` remains a documented privileged-credential residual risk.
5. Production enablement requires an elevated administrator to run the updated installer and set `RESTORE_HELPER_ENABLED=1`; until then online UI restore on Production returns `RESTORE_PRIVILEGE_REQUIRED`.

**Production confirmation:** No Production database, PostgreSQL role, credential, Windows service, installed file, or configuration was modified. No installer was built or installed. `app_user` did not receive `CREATEDB`. The Production `SupermarketProBackend` service remained Running and was not touched. No commit or push was made; all pre-existing modifications and untracked files were preserved.
