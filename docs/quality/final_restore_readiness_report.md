# Final Production Restore Readiness & Acceptance Report

Date: 2026-12-29
Repository: `D:\prjts\supermarket_logiciel 2`
HEAD (unchanged): `3faeb2dbcaedb447e2f9803aa3bef1485eab1c99` (`feat: add application-wide form validation feedback`)
Nothing was committed or pushed.

---

## 1. Files created / modified / deleted in this work

### Created (this phase)
* `new_app/backend/app/business_backup/helper_config.py` — strict config loaders, key loading, narrow pipe SDDL builder.
* `new_app/backend/app/business_backup/helper_winapi.py` — ctypes-only Windows named-pipe, process-SID/image and ACL helpers.
* `new_app/backend/app/business_backup/helper_server.py` — fixed-protocol helper handler + Windows named-pipe listener + audit log.
* `new_app/backend/app/business_backup/helper_client.py` — authenticated, timeout-bounded client with server-identity verification.
* `new_app/backend/app/business_backup/helper_provision.py` — installer provisioning of helper role, protected configs and service.
* `new_app/backend/winsw/KlickPOSRestoreHelper.xml` — helper WinSW service template (LocalService account).
* `new_app/backend/winsw/render_helper_service_xml.ps1` — path/account/PostgreSQL-dependency renderer with XML validation.
* `new_app/backend/tests/unit/test_restore_helper.py` — 15 helper security/protocol/service tests.
* `new_app/backend/tests/integration/test_restore_helper_pg.py` — 5 real-pipe + real-PostgreSQL helper tests.
* `docs/quality/final_restore_readiness_report.md` — this report.

### Modified (this phase; additive only)
* `new_app/backend/app/business_backup/helper_protocol.py` — added four fixed namespace-scoped rename actions, token-action validation, client error codes.
* `new_app/backend/app/business_backup/service.py` — helper selection in preflight (fail closed), helper create + fixed switch renames, recovery renames through helper.
* `new_app/backend/app/core/config.py` — `RESTORE_HELPER_ENABLED`, `RESTORE_HELPER_CLIENT_CONFIG`.
* `installer/setup.iss` — best-effort helper install/repair/upgrade after provisioning; best-effort helper service removal on uninstall.
* `new_app/lib/features/business_backup/business_backup_provider.dart` — stable backend error codes mapped to localized strings.
* `new_app/lib/features/licensing/license_providers.dart` — authoritative license snapshot trial block synced into the shell state.
* `new_app/lib/core/strings.dart` — new `business_backup_helper_unavailable` string in ar/fr/en.
* `new_app/test/unit/localization_parity_test.dart` — key count 2055 → 2056.
* `new_app/test/widget/business_backup_screen_test.dart` — expect localized error strings + new Arabic wrong-password test.
* `docs/quality/backup_restore_architecture_audit.md` — helper section updated to implemented architecture.
* `docs/quality/backup_restore_user_guide.md` — helper/permissions section updated.

### Pre-existing changes preserved (not reverted, not committed)
The uncommitted 1.0.6/backup-subsystem changes and unrelated untracked files (`label_print_changes.txt`, `tatus`, docs, etc.) from the earlier implementation remain intact. No file was deleted; no `git add`, `reset`, `clean`, commit or push was used.

---

## 2. Git status and HEAD

```
HEAD 3faeb2dbcaedb447e2f9803aa3bef1485eab1c99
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
?? docs/quality/*  (including this report and the two earlier docs)
?? label_print_changes.txt   (pre-existing, untouched)
?? new_app/backend/app/api/v1/business_backups.py
?? new_app/backend/app/business_backup/   (including helper_*.py)
?? new_app/backend/app/schemas/business_backup.py
?? new_app/backend/tests/integration/_restore_crash_worker.py
?? new_app/backend/tests/integration/test_business_backup_pg.py
?? new_app/backend/tests/integration/test_restore_helper_pg.py
?? new_app/backend/tests/unit/test_business_backup.py
?? new_app/backend/tests/unit/test_business_backup_license.py
?? new_app/backend/tests/unit/test_restore_helper.py
?? new_app/backend/winsw/KlickPOSRestoreHelper.xml
?? new_app/backend/winsw/render_helper_service_xml.ps1
?? new_app/lib/features/business_backup/
?? new_app/test/unit/business_backup_models_test.dart
?? new_app/test/widget/business_backup_screen_test.dart
?? tatus   (pre-existing, untouched)
```

---

## 3. Helper security architecture

* **Transport:** local Windows named pipe only (`PIPE_REJECT_REMOTE_CLIENTS`, no TCP listener). Pipe DACL is `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x12019b;;;<backend SID>)` — SYSTEM, Administrators and only the exact backend service SID; no Everyone/Authenticated Users/Users.
* **Caller verification:** the server resolves the client process token SID and exact executable image path; both must match the protected server configuration before any message is read. Denials are audited and the connection is closed without a response.
* **Fixed protocol (versioned, HMAC-SHA256):** `ping`, `create_restore_database{token}`, and four fixed switch renames (`rename_live_to_previous`, `activate_restored`, `rename_live_to_failed`, `rollback_previous`). Every name is derived only from `^[0-9a-f]{12}$` + helper-configured destination database. No SQL text, arbitrary database name, path, executable or command is accepted. Unknown fields, wrong version, stale timestamp (>90 s), replayed request id/nonce and bad MAC are refused. Messages are capped at 16 KiB; per-request and client timeouts apply.
* **Database privilege:** helper role `kpos_restore_helper` is `LOGIN CREATEDB NOSUPERUSER NOCREATEROLE` only, member of the application role so it can create `kpos_restore_<12hex>` owned by that role. `app_user` does not receive `CREATEDB`. PostgreSQL requires `CREATEDB` to rename a database, so the four fixed namespace renames are the only additional operations; the helper never connects to a business database or reads business rows.
* **Configuration/credential protection:** `restore_helper_server.json` (helper DB credential, expected client SID/exe, destination DB) is ACL-protected for helper account + SYSTEM + Administrators only; the shared HMAC key and secret-free client config are readable by the backend service and helper only; the audit directory is helper-writable only. Files use `/inheritance:r` by SID. Secrets never appear in API responses, errors, logs or audit entries.
* **Fail closed:** enabled-but-misconfigured, missing pipe, wrong server image, bad response MAC, timeout or helper error stops restore with `RESTORE_HELPER_UNAVAILABLE` (before any change at preflight; after only a safety backup if creation fails post-preflight). Helper failure never blocks application startup or POS.

## 4. Windows service and installer integration

* **Service:** `KlickPOSRestoreHelper` (WinSW v2 XML, `LocalService` account, Automatic start, 30 s/60 s bounded restart, logs under `helper_logs`, optional PostgreSQL `<depend>` rendered from the resolved server service). Rendered and validated by `render_helper_service_xml.ps1` (tested: rc=0, paths/account/dependency rendered, XML valid).
* **Installer (`setup.iss` PRODUCTION):** after database provisioning and backend service registration, `InstallRestoreHelper` runs `python -m app.business_backup.helper_provision --action configure` which idempotently creates/repairs the helper role and protected configs, preserves existing helper key/password/service settings on upgrade/repair, copies the WinSW wrapper to `KlickPOSRestoreHelper.exe`, renders the XML, stops/uninstalls/re-registers/starts the helper service. Failure is logged and ignored (POS still installs/starts). Uninstall stops and removes only the helper service and its wrapper/XML; data root, config, role and audit files are preserved. Existing install paths, user data, PostgreSQL config and `app_user` are unchanged.
* **Not executed on Production:** no installer was built or run against Production; no Production service, role, credential, database or file was changed.

## 5. Real Windows service restart-test evidence

**NOT DONE as an actual Windows service restart on this machine.** The test account is not elevated (`net session` fails), no WinSW binary is present in the repo, and the only existing service is the Production `SupermarketProBackend` (must not be touched). Therefore:

* Restore crash recovery was verified with **subprocess fault injection** (`_restore_crash_worker.py`), killing a real restore process with `os._exit(42)` at 14 transitions and running the real `recover_pending_restore_on_startup()` against real scratch PostgreSQL and asset directories (existing integration test, passed).
* Helper switch/recovery renames were verified with real scratch PostgreSQL + real named pipe (normal restore and rollback), plus a unit test proving recovery routes renames through the helper when `CREATEDB` is absent.
* A real Windows service install/restart on an isolated elevated installation remains an open validation step (see limitations).

## 6. Cross-PC restore test evidence (real scratch PostgreSQL)

Existing integration suite (`test_business_backup_pg.py`, 5 tests) + new helper suite (`test_restore_helper_pg.py`, 5 tests), all passed on isolated scratch databases/roles and removed their scratch objects:

* Backup created from an independent source service/database and restored into a separate destination service/database/license directory; all business table counts/fingerprints/foreign keys/sequences verified; `auth_sessions`/`devices` empty; safety backup created and previewable; previous database and previous assets preserved; destination license files unchanged and source activation not copied.
* New: **real named pipe + real PostgreSQL restore with an application role that has no `CREATEDB`** — helper role is the only `CREATEDB` role; restore succeeds, final database owner is the application role, temp database gone, previous database preserved, audit log contains no secrets. Wrong expected server executable fails closed; helper stopped causes `RESTORE_HELPER_UNAVAILABLE` with destination unchanged.
* Invalid token/arbitrary names refused; bad MAC, stale timestamp, replay and malformed fields refused; database errors mapped to fixed codes without leaking details.
* Pipe ACL: a pipe configured for a different SID (LocalService) refused this process's connection (OS ACL or exact-SID check), with denied audit entry.
* Interrupted/hanging helper request times out safely (`HELPER_TIMEOUT`/`HELPER_UNAVAILABLE`).
* Provisioning: helper role is `CREATEDB` without superuser/createrole, member of the app role, app role stays without `CREATEDB`; config files written with protected ACLs (no Everyone/Users, backend cannot read server config), key/password preserved on re-run.
* License independence still covered by the 7 unit tests (active trial, expired trial with/without combined enforcement, missing activation, valid destination activation, allowlist exactness).

Scenarios not newly re-run end-to-end at UI level: older-schema migration restore (unit-tested with fakes; no older backup file), corrupted archive/unsupported schema (existing integration/unit tests passed), failed post-switch verification (existing unit/integration passed), interrupted restore (existing 14-point subprocess crash test passed, ~87 s).

## 7. Database ownership and permissions evidence

* Integration test `test_restore_preserves_database_ownership_and_permissions`: database/schema/table/sequence owners and explicit CONNECT/USAGE/SELECT grants preserved; reader denied on `sales`; app role can still connect and query (passed).
* Helper integration test: destination database owner remains the app role after restore through the helper; app role had `role_can_create_database() == False`. `app_user` was not granted `CREATEDB`.

## 8. Localization and UI QA

* Wrong-password and other stable business-backup error codes now map to localized strings (`business_backup_invalid_file`, `business_backup_incompatible_schema`, `business_backup_helper_unavailable`) instead of raw English backend text. New widget test confirms the Arabic screen shows the Arabic wrong-password text and not the English message; English/French tests updated to localized strings.
* Trial banner/gate now follow the authoritative `/license/status` snapshot trial block whenever a snapshot is fetched or applied (startup and activation), removing stale trial text after license-status changes.
* `flutter analyze` on the touched Flutter areas: **No issues found**.
* Focused Flutter suites (`business_backup_models_test`, `business_backup_screen_test`, `licensing_route_test`, `localization_parity_test`): **39 passed**. Visual RTL/LTR screenshot QA was not repeated in a running release app; only widget-level ar/fr/en rendering tests were run.

## 9. Full regression test results

### Backend (complete suite, `python -m pytest -q --no-header`)

`4935 passed, 1818 skipped, 10 failed, 13 errors in 2313.69 s (38:33)` (exit 1). None of the failures/errors are in backup/restore/helper code:

* `tests/unit/test_phase16_devices.py::test_discovery_is_off_by_default` — pre-existing baseline failure (`DISCOVERY_PORT 8000 != PORT 53109` from local `.env`).
* `tests/unit/test_phase16_devices.py` (5 more) and `tests/unit/test_trial_lan_compat.py` (4) — test harness calls `TestClient(..., client=(host, port))`, which the installed Starlette/httpx version rejects (`unexpected keyword argument 'client'`). Environment/dependency incompatibility unrelated to this work.
* `tests/integration/test_upgrade_0045_purchase_returns.py` (13 setup errors) — module fixture cannot reach PostgreSQL at its default `localhost:5432` in this shell (`PG_AVAILABLE` false / `server closed the connection`); environment issue, not a test assertion.

Targeted backup/restore suite: `tests/unit/test_business_backup.py`, `test_business_backup_license.py`, `test_restore_helper.py`, `tests/integration/test_business_backup_pg.py`, `test_restore_helper_pg.py` → **72 passed in 193.33 s** (0 failed).

### Flutter (complete suite, `flutter test --concurrency=2`)

`3817 passed, 2 skipped, 1 failed in 13:19` (exit 1). The only failure is the pre-existing baseline `test/unit/receipts_providers_test.dart: receipts controller valid custom range change resets pagination after page 2` (date/clock-dependent test, re-verified independently).

During the first full Flutter run a test in `license_activation_test.dart` failed because the trial-state sync overwrote an explicitly expired license with a mocked active trial snapshot; the sync was tightened so an expired trial is never resurrected by a non-lifetime snapshot, and the focused suite (50 passed) re-passed. That first run also hit a host out-of-memory error in one unrelated test suite while the backend suite ran in parallel; the clean `--concurrency=2` rerun completed with only the baseline failure.

## 10. Remaining limitations and risks

1. The helper was not installed or exercised through the real Inno Setup installer or a real Windows service on this machine (non-elevated, no WinSW binary); installer XML rendering and provisioning/config generation were tested separately. A controlled elevated isolated install + service restart test is still required before Production enablement.
2. PostgreSQL membership: the helper role must be a member of the application role to create a database owned by it. Its credential is protected from the backend account, but a leaked helper credential could `SET ROLE app_user`. The helper service code itself never reads or modifies business data.
3. Production enablement still requires an explicit decision/step: run the updated installer as administrator and set `RESTORE_HELPER_ENABLED=1` in the backend configuration. Until then online UI restore on Production still returns `RESTORE_PRIVILEGE_REQUIRED` (the offline admin CLI remains available). This report does not claim Production is already switched over.
4. Real Windows service restart recovery and on-disk pipe DACL verification by a second Windows identity were not run; protocol enforcement, SDDL unit checks and SID-mismatch connection refusal were verified.
5. Older-schema live migration restore and visual screenshot QA of the app were not run (covered by unit tests/fakes and widget tests respectively).

## 11. Production safety confirmation

No Production database, PostgreSQL role, credential, Windows service, installed file or Production configuration was modified. No Production installer was built or run. No `CREATEDB` grant was added to `app_user`. All testing used isolated scratch databases/roles created and dropped by tests, synthetic data, temporary asset/license directories and local named pipes. No commit or push was made; all pre-existing user changes and untracked files were preserved.

## 12. Final full-suite numbers

* Backend full suite: `4935 passed, 1818 skipped, 10 failed, 13 errors in 2313.69 s (38:33)` — details in section 9. The 10 failures and 13 errors are pre-existing harness/environment issues outside backup/restore.
* Backend backup/restore/helper targeted suite: `72 passed in 193.33 s`.
* Flutter full suite: `3817 passed, 2 skipped, 1 failed in 13:19` — only the pre-existing `receipts_providers_test.dart` baseline date/pagination failure. (First parallel run hit a host OOM while the backend suite was also running; the one licensing-related failure it exposed was fixed and re-verified.)
* Flutter focused suites: 50 passed (license activation, licensing route, backup screen, localization parity) plus 39 passed for the earlier focused set.
* Flutter analyzer on touched files: no issues.
* Known baseline failures re-verified independently: backend `test_discovery_is_off_by_default` still fails (`DISCOVERY_PORT 8000 != 53109`); Flutter `receipts_providers_test.dart: valid custom range change resets pagination after page 2` still fails.
