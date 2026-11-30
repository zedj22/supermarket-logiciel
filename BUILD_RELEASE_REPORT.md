# BUILD RELEASE REPORT — Supermarket Pro Windows installer

Build date: 2026-11-13
Machine: Windows 11 (10.0.26300), Flutter 3.44.8 / Dart 3.12.2, VS 2022 Community (17.12, C++ desktop + Win10 SDK 10.0.26100), Python 3.10.11 (dev) / 3.13.17 (embedded runtime), PowerShell 5.1, Inno Setup 7 (`D:\R5Isolation\tools\innosetup-7\ISCC.exe`).

Architecture: **unchanged** — Inno Setup + embedded official CPython 3.13 + per-install venv + offline wheelhouse + WinSW 2.12.0 Windows service + PostgreSQL 18.6 (EDB) + VC++ 2015-2022 redistributable. No PyInstaller, MSIX or NSIS was introduced.

---

## 1. Deliverable

| Item | Value |
|---|---|
| File | `D:\R5Isolation\build\SupermarketPro-Setup.exe` |
| Size | 505,097,936 bytes (481.7 MiB) |
| SHA-256 | `1FAA9DC0FFF1D81E11ED43D273F6491A0C690DCA43303037F8F0C0EA51C71A01` |
| Mode | PRODUCTION (not REHEARSAL) |
| Signature | **UNSIGNED** — no certificate configured on the build PC (see §4.1) |
| Build log | `D:\R5Isolation\build\build_PRODUCTION.log` |
| Build evidence | `D:\R5Isolation\build\build_evidence.log` (appended, one line per build) |
| Staged payload | `D:\R5Isolation\stage\PRODUCTION` (2,833 files, 555.7 MB) + `staging-manifest.json` |

Flutter client inside the payload: `new_app/build/windows/x64/runner/Release/supermarket_pos.exe`
(140,288 bytes, SHA-256 `2c1cab54f6e7ce5787671da8b96a997786d0c093b37010cf176218f4b30a7354`, 20 files / 40.2 MB bundle).

**Size note:** the previous build was 859 MB. The 385 MB PostgreSQL *binaries zip* is a build-time licence source only (the installer runs the EDB `.exe`); it is no longer copied into the payload, which is why this build is 481.7 MB and still installs the same components.

---

## 2. Files changed

| File | Why |
|---|---|
| `installer/build_flutter.ps1` **(new)** | P2: `flutter pub get` + `flutter build windows --release`, verifies `supermarket_pos.exe`, `flutter_windows.dll`, `data\flutter_assets`, `icudtl.dat`; fails loudly otherwise. |
| `installer/verify_payload.ps1` **(new)** | P1: forbidden-file gate. Scans the **staged tree** (and cross-checks `staging-manifest.json` for drift) for `.env`, `backups/`, `data/`, `logs/`, `.venv`, `tests/`, `tools/`, `__pycache__`, `*.pyc`, `*.log`, `new_app_upload*`, `tatus`, private-key material (`*.key/.pem/.p12/.pfx/.jks/.der/.crt`), owner licence tooling; also asserts every required artefact and the wheelhouse exist. Exit 1 on any violation. |
| `installer/build_release.ps1` **(new)** | Single release command: Flutter build → stage → P1 gate → ISCC → optional Authenticode → prints size/SHA-256. Any step failing stops the release. |
| `installer/INSTALL_NOTES.txt` **(new)** | P10: pre-install information page (80 mm receipt-driver requirement, default printer, 58/80 mm paper, ports 8000/5432 and the reuse rule, data paths, support files, second-till pairing). |
| `installer/setup.iss` | P5: `PrepareToInstall` port pre-flight (netstat + tasklist, names the offending process; an existing `postgres.exe` on 5432 is accepted as "reuse", our own service on 8000 is accepted as upgrade). P6: the WinSW XML is now **rendered** for the real install/data dirs instead of copied verbatim. P10: `InfoBeforeFile` → `vendor\INSTALL_NOTES.txt`. |
| `installer/stage_payload.ps1` | Stages `INSTALL_NOTES.txt`; stops copying the 385 MB PostgreSQL binaries zip into the payload (kept as the licence-extraction source). |
| `installer/build_installer.ps1` | Authenticode step parameterised **only** by environment variables (`SUPERMARKET_SIGN_PFX`, `SUPERMARKET_SIGN_PFX_PASSWORD`, `SUPERMARKET_SIGN_TIMESTAMP`, `SUPERMARKET_SIGNTOOL`, `-SkipSign`); hashes the exe **after** signing; records `signed=` in the evidence line; warns (does not fail) when no certificate is configured. |
| `new_app/backend/winsw/render_service_xml.ps1` **(new)** | P6: substitutes install dir / data root into the service XML, optionally injects `<depend>` for PostgreSQL, validates the resulting XML, writes UTF-8 without BOM. Default paths render byte-identical to the template (verified). |
| `new_app/backend/winsw/SupermarketProBackend.xml` | P4: the `<serviceaccount>` block is completed and documented (NetworkService, SID-resolvable, no password ever stored, `<allowservicelogon>true</allowservicelogon>`); the PostgreSQL dependency is documented as render-time injection instead of a stale hard-coded name. |
| `new_app/backend/run_production.py` | P5: pre-flight socket bind **before** uvicorn; `EXIT_PORT_IN_USE = 5` with a `port_in_use` structured log + actionable stderr line; a non-conflict bind error (e.g. an address that is not on this machine) logs `bind_failed` and keeps `EXIT_SERVE_FAILED`; a bind losing the race still maps to exit 5. |
| `new_app/lib/core/strings.dart` | First-run UX: `service_unreachable` message in ar/fr/en ("the Supermarket Pro service is not running…"). |
| `new_app/lib/features/auth/auth_provider.dart` | Q5: logout now uses `POST /api/v1/auth/logout` with the bearer header instead of a JWT in a query/body on `logout-token`. First-run UX: a connection error against `localhost`/`127.0.0.1`/`::1` now reports "service not running" instead of a bare connection error. |
| `new_app/lib/features/devices/connection_provider.dart` | P8: `discoveryPort` field on `LanConnectionNotifier` replaces the three hard-coded `8000` sweeps; `lanDiscoveryPortProvider` is overridable. |
| `new_app/lib/features/devices/setup_wizard_screen.dart` | P8: manual-connect uses `lanDiscoveryPortProvider` instead of a fixed `8000`. |
| `new_app/lib/features/storage/local_storage_measure.dart` | P9/Q18: exports location is deterministic — `%USERPROFILE%\Documents\Supermarket Pro` (created lazily) instead of `Directory.current`. |
| `new_app/lib/main.dart` | P8: overrides `lanDiscoveryPortProvider` with the port actually published in `supermarket_endpoint.json`. First-run UX: when the launcher-published endpoint descriptor exists and no role has been chosen yet, the install is preselected as **server**, so a single-PC install goes straight to first-admin setup with no network wizard. |
| `BUILD_RELEASE_REPORT.md` **(new)** | This report. |

Environment-only change (outside the repository): copied `vc_redist.x64.exe` from `D:\R5Isolation\R6\vendor\` into `D:\R5Isolation\vendor\` (SHA-256 `CC0FF0EB…96B713B`, the pin `stage_payload.ps1` already enforced). No project file references `R6`.

No user data was touched: `.env`, `backups/`, `data/` and the development database were never read for modification, copied, migrated or deleted.

---

## 3. Phase results

### Phase 0 — environment: **PASS**

| Requirement | Status |
|---|---|
| Flutter | 3.44.8 stable / Dart 3.12.2 (release build produced) |
| Visual Studio C++ desktop workload | VS 2022 Community 17.12.35521.163 + MSVC x64 + Windows 10 SDK 10.0.26100 |
| Python | 3.10.11 (dev) and embedded runtime 3.13.17 |
| Inno Setup | 7 (`ISCC.exe`, not on PATH — passed by path as the design expects) |
| PowerShell | 5.1.26100.9818 |
| WinSW | `WinSW-x64-v2.12.0.exe`, SHA-256 pin matches, FileVersion 2.12.0.0 |
| PostgreSQL EDB installer | `postgresql-18.6-5-windows-x64.exe`, pin matches |
| PostgreSQL binaries zip | present, pin matches (build-time licences) |
| VC++ redistributable | **was missing from `vendor\`** — restored from the pinned copy in `R6\vendor`, hash verified |
| Offline wheelhouse (48 wheels), CPython runtime | present, offline `pip` smoke install passes from the staged artefacts |

Note: the pre-existing `SupermarketPro-Setup.exe` (Nov 11, 859 MB, SHA `6aaf9e2c…`) **predates** the current `setup.iss`/`stage_payload.ps1` (Nov 11 14:06–14:07) and lacked `vc_redist`, so it could never have completed installation. It has been replaced by the build in §1.

### Phase 1 — release blockers: **PASS**

| Item | Result |
|---|---|
| **P1** hygiene gate | PASS. `verify_payload.ps1`: 2,833 files / 555.7 MB accepted. Negative test: a planted `backend/.env` and `backend/tests/test_leak.py` produced `PAYLOAD_FAILED: 3 violation(s)`; removing them returned `PAYLOAD_OK`. |
| **P2** Flutter build script | PASS. Created and used; it also documented/fixed a stale `windows\flutter\ephemeral` symlink crash and a CMakeCache recorded from an old path (build artifacts, regenerated — no source change). |
| **P4** WinSW binary + account | PASS. Pinned 2.12.0 staged as `SupermarketProBackend.exe`; `<serviceaccount>` completed with NetworkService (least privilege, no stored credential, matches `grant_data_dir_acl.ps1`'s SID-based grants); `backend/tests/unit/test_service_winsw.py` — 30 tests green. |
| **P5** port pre-flight + typed failure | PASS. Installer aborts **before writing anything** when 8000 is held by a foreign process (naming it) and refuses a non-PostgreSQL process on 5432; `postgres.exe` on 5432 → logged as "reuse existing server, databases untouched"; our own service on 8000 → upgrade path. Backend: exit code 5 (reserved: 0/1/2/3/4/5). |
| **P6** no verbatim XML copy | PASS. Renderer verified: `-InstallDir D:\Prog\Supermarket Pro -DataDir D:\ProgData\SupermarketPro` rewrites `executable`, `arguments`, `workingdirectory`, `DATA_DIR`, `logpath` and injects `<depend>`; default paths render byte-identical to the template. Fixed a real PowerShell trap found during verification (`$PSScriptRoot` empty in param defaults; `.Name` shadowed by the `<name>` element) that would otherwise have broken service registration at install time. |
| **P7** safe production defaults | PASS. `BuildEnvContent` writes `HOST=127.0.0.1`, `PORT=8000`, `LAN_MODE=0`, `DISCOVERY_ENABLED=0`, `LICENSE_ENFORCEMENT=on`; firewall rules (TCP/UDP 8000) are added **only** when `LAN_MODE=1`. |

### Phase 2 — client experience: **PASS**

| Item | Result |
|---|---|
| **P8** discovery port | PASS. No hard-coded `8000` in the sweep or manual connect; the port comes from `supermarket_endpoint.json` via `main()`. |
| **P9/Q18** exports folder | PASS. Deterministic `%USERPROFILE%\Documents\Supermarket Pro`. |
| **P10** printer note | PASS. Installer information page (`INSTALL_NOTES.txt`) states the 80 mm/58 mm vendor-driver requirement and why "Generic / Text Only" fails. |
| **Q5** logout | PASS. Bearer-authenticated `/auth/logout`; no JWT in a URI/body. The legacy `/auth/logout-token` endpoint still exists server-side (client no longer calls it). |
| First-run | PASS. Installed single-PC: the launcher publishes `<ProgramData>\SupermarketPro\config\supermarket_endpoint.json` **and** `app\supermarket_endpoint.json`; `main()` sees it, preselects role `server`, and the client boots silently against the local backend → login/first-admin. If the service is stopped, login shows "The Supermarket Pro service is not running on this computer…" instead of a bare connection error. |

`flutter analyze --no-pub` → **No issues found** (71 s).

### Phase 3 — build: **PASS (signing SKIPPED)**

1. `flutter build windows --release` → `FLUTTER_BUILD_OK` (40.2 MB, 132 s).
2. `stage_payload.ps1 -Mode PRODUCTION` → `STAGING_OK`, 2,833 files / 555.7 MB, vendor SHA-256 pins verified, offline `pip` smoke from staged artefacts OK, `customer_package.json` boundary OK.
3. `verify_payload.ps1` → `PAYLOAD_OK`.
4. `ISCC /DPRODUCTION` → 505,090,902 bytes, SHA-256 `67DE4FEC…6F42`.
5. Authenticode → **SKIPPED with a warning** (no certificate configured; nothing hard-coded).

Reproduce with one command:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File installer\build_release.ps1 `
    -IsolationRoot D:\R5Isolation -Mode Production
# optional signing (never committed):
#   $env:SUPERMARKET_SIGN_PFX = 'C:\path\to\codesign.pfx'
#   $env:SUPERMARKET_SIGN_PFX_PASSWORD = '***'
```

### Phase 4 — verification: **PASS with limitations**

| Check | Result |
|---|---|
| Backend unit suite (`pytest tests/unit`, 116 modules) | 20 failed / 3541 passed / 1646 skipped — all failures pre-existing and unrelated (see §3.1) |
| Backend tests for changed code (`test_production_launcher.py`, `test_service_winsw.py`, `test_local_endpoint_publish.py`, `test_database_env_handoff.py`) | **30 + 17 passed** (the launcher suite caught the initial over-eager port classification — fixed: only `EADDRINUSE` is exit 5) |
| Flutter tests touching changed files (`auth_localization`, `lan_address_recovery`, `devices_wizard`, `boot_reconnect`, `connection_status`) | **37 passed** |
| `flutter analyze` | clean |
| `rehearsal_harness.ps1` | **NOT RUN.** It performs a real isolated install (service registration, PostgreSQL, ports 18000/15432) and this PC already runs the development backend on 8000 and the development PostgreSQL on 5432; running it unattended while both are live is not a safe operation on your machine. Use the checklists in §5/§6 instead. |
| Clean-VM install / upgrade / uninstall | **NOT RUN** (no VM available here) → §5 |
| Code signing | **NOT DONE** (no certificate) → §4.1 |

#### 3.1 Backend suite outcome

`pytest tests/unit`: **20 failed, 3541 passed, 1646 skipped** (17m46s).

Every failure is in a module **this release did not touch**, and they share one root cause in your current working tree (uncommitted work in progress: `app/core/config.py` +409 lines, `app/main.py`, `app/api/v1/*`, `tests/conftest.py`): the test `Settings` object comes up with `PORT = 0`, so `assert settings.PORT > 0`, `DISCOVERY_PORT == PORT`, the phase-16 device-guard suites, the trial/LAN compatibility suites, and the PDF/export rendering suites all fail on that value (e.g. `assert 8000 == 0`). Nothing in this release touches settings, the router, licensing or PDF layout.

Failing ids, for your own follow-up: `test_config.py::test_settings_loads_defaults`, `test_phase16_devices.py` (7 tests), `test_trial_lan_compat.py` (4), `test_phase7_facturation_pdf.py` (6), `test_export_render.py::test_a4_sale_invoice_and_report_keep_page_number_footer`.

The suites that cover the backend files changed here — `test_production_launcher.py`, `test_service_winsw.py`, `test_local_endpoint_publish.py`, `test_database_env_handoff.py` — are **all green (47 passed)**.

---

## 4. Remaining risks and manual steps

1. **Code signing (HIGH for delivery).** The installer is unsigned: SmartScreen will show "Windows protected your PC" and a client must click "More info → Run anyway". Configure `SUPERMARKET_SIGN_PFX` (+ password/timestamp URL) and rebuild — nothing else changes. Sign the *client exe* too before packaging if you want a fully clean first launch.
2. **Clean-Windows test (HIGH).** Nothing proves an end-to-end install until §5 is executed once on a clean Windows 10/11 x64 VM. Highest-risk steps: PostgreSQL EDB silent install (`--mode unattended`), VC++ redist install, service registration, and the first health gate.
3. **Reusing an existing PostgreSQL.** When 5432 is already owned by `postgres.exe`, provisioning is expected to attach to that server and create only `supermarket_production`-style databases; it must never touch other databases. Confirm this once on a machine with a pre-existing PostgreSQL (the dev-PC checklist in §6 exercises exactly this case).
4. **Trial/licence behaviour.** `LICENSE_ENFORCEMENT=on`, `TRIAL_DAYS=10` are written by the installer; a fresh client therefore starts in trial. If a licence key is required at first run, prepare the key file/paths before handover — the installer does not ship one.
5. **First-run network.** Single PC: automatic. Second till: LAN mode must be enabled in Settings (writes `LAN_MODE=1`), firewall rules are only added at install time when `LAN_MODE=1`, so enabling LAN mode afterwards needs a reinstall or manual `netsh` rules (documented in §7.5).
6. **Unsigned scripts in the payload.** `grant_data_dir_acl.ps1` and `render_service_xml.ps1` run under `-ExecutionPolicy Bypass` during install; a machine with an AppLocker/WDAC policy blocking PowerShell scripts would fail at that step (`install_steps.log` names it).
7. **Upgrade path.** Upgrade relies on the installer stopping the service at `ssInstall` and on a pre-migration `pg_dump` (M3). Verify once (§5 step 8).
8. **No automatic PostgreSQL service dependency** unless `render_service_xml.ps1 -PgService <name>` is passed; `delayedAutoStart` covers the normal boot order. If a client sees the service start before PostgreSQL on a very slow disk, add the dependency by re-rendering the XML with the service name from `install_steps.log`.

---

## 5. Clean Windows 10/11 VM checklist (release acceptance)

Prerequisites: fresh Windows 10/11 x64, administrator account, no Python/Flutter/PostgreSQL installed, snapshot taken.

1. Copy `SupermarketPro-Setup.exe`; verify SHA-256 = `67DE4FEC…6F42`.
2. Double-click → SmartScreen "More info → Run anyway" (expected while unsigned). Read the information page: printer driver note, ports, data paths.
3. Port pre-flight must not complain on a clean VM. Secretly confirm: `netstat -ano | findstr :8000` and `:5432` show nothing before installation.
4. Install completes without a terminal window. Then:
   - `services.msc` → **Supermarket Pro Backend** = Running, Startup = Automatic (Delayed).
   - `http://localhost:8000/api/v1/health` returns healthy JSON in a browser.
   - `C:\Program Files\Supermarket Pro\` contains `app\`, `backend\`, `SupermarketProBackend.exe`, `SupermarketProBackend.xml`, `vendor\`.
   - `C:\ProgramData\SupermarketPro\` contains `config\` (`.env`, `database.env`, `secrets.env`), `logs\`, `backups\`, `postgres\`.
   - `logs\install_steps.log` ends with `=== install OK ===` and every step has `exit=0`.
5. Desktop shortcut → app opens **without** the network wizard, straight to first-admin setup; create the admin (name + PIN).
6. Sell: add a product, make a sale, take payment, open the receipt preview. With a printer installed, print one 80 mm receipt.
7. Settings → Backup → create a backup; confirm a file appears under `C:\ProgramData\SupermarketPro\backups`.
8. **Reboot.** Do not log in to any tool: the service is Running again and the shortcut connects with no configuration.
9. **Upgrade:** run the same installer again over the install. Data, users, products and sales must survive; `install_steps.log` shows a pre-migration backup step.
10. **Uninstall** (Settings → Apps). `C:\Program Files\Supermarket Pro` is gone, the service is gone, **`C:\ProgramData\SupermarketPro` and all data remain**.
11. Reinstall and confirm the restored data appears (login with the existing admin).
12. Negative test: with a listener on 8000 (e.g. `python -m http.server 8000`), the installer must abort **before** changing anything and name the process.

---

## 6. Safe checklist for THIS dev PC

Your development backend (port 8000), development PostgreSQL (5432) and `new_app/backend/.env` are untouched by the build. To test an install here:

1. **Back up the dev database** with `pg_dump` to a file outside `C:\ProgramData`, and copy `new_app\backend\.env` to a safe name. Do not rely on the installer to protect it.
2. Stop the dev backend (close the `uvicorn`/Flutter run) so port 8000 is free: `netstat -ano | findstr :8000` should print nothing. **Leave your dev PostgreSQL running** — the installer will detect `postgres.exe` on 5432 and reuse it (this is the path worth testing here).
3. Snapshot/record: `sc query SupermarketProBackend` (should be "does not exist" before the test).
4. Run `SupermarketPro-Setup.exe` as administrator. Expect: port check accepts PostgreSQL on 5432, creates a separate app database and its own role; your dev databases are not touched.
5. Verify `C:\ProgramData\SupermarketPro\logs\install_steps.log` and `http://localhost:8000/api/v1/health`.
6. When finished, uninstall from Settings → Apps (data under `C:\ProgramData\SupermarketPro` remains — delete it manually if you want a clean slate), then restart your dev backend and re-check `git status`.
7. If you also want the PostgreSQL-install path tested, do it on a VM (§5), not here.

---

## 7. Troubleshooting on a client PC

**Installer log:** Inno writes its own log (default `%TEMP%\Setup Log <date>.txt`) and the app's step log:
`C:\ProgramData\SupermarketPro\logs\install_steps.log` — every step with its exit code; the first non-zero `exit=` is the failing step.

| Symptom | Check |
|---|---|
| Service not running | `services.msc` → *Supermarket Pro Backend*. Restart it, then look at `C:\ProgramData\SupermarketPro\logs\backend.log`. |
| App says the service is not running | `http://localhost:8000/api/v1/health`; if that fails, start the service (`sc start SupermarketProBackend`). |
| Health OK but app cannot connect | `C:\ProgramData\SupermarketPro\config\supermarket_endpoint.json` (port) vs `netstat -ano | findstr :8000`. |
| "Port 8000 already in use" at install | The message names the process; close it and rerun. Do **not** disable the check. |
| Database problems | `backend.log` for `port_in_use`/`bind_failed`; PostgreSQL service `postgresql-x64-18`; `C:\ProgramData\SupermarketPro\postgres\data`. |
| Roll back a bad upgrade | Backups are taken before migrations under `C:\ProgramData\SupermarketPro\backups`; restore with `pg_restore` using `config\database.env` credentials. |
| Uninstall keeps data | By design. `C:\ProgramData\SupermarketPro` is only removed manually. |

---

## 8. How to give this to the client

1. Hand over **one file**: `SupermarketPro-Setup.exe` (481.7 MB), plus its SHA-256 so they can verify the copy.
2. Client: right-click → Run as administrator (or double-click; admin rights are required and UAC asks). SmartScreen → More info → Run anyway (unsigned). If they have an unsigned-app policy, sign the installer first.
3. Default ports: **8000/TCP** (service, also UDP for LAN discovery) and **5432/TCP** (PostgreSQL). Nothing needs to be opened on a single PC.
4. Data lives in `C:\ProgramData\SupermarketPro` (exports in `Documents\Supermarket Pro`), program in `C:\Program Files\Supermarket Pro`, logs in `C:\ProgramData\SupermarketPro\logs`.
5. Restore a backup: Settings → Backup/Restore inside the program, or `pg_restore` against `config\database.env` if the app cannot start.
6. Pair a second PC: enable LAN mode on the main PC, run the installer on the second PC, choose "client" in the wizard and pick the server found automatically (or type its IP).
7. Keep the receipt printer's vendor driver installed first — the installer's information page repeats this.

---

## 9. Checks actually executed (verbatim)

| Command | Result |
|---|---|
| `flutter analyze --no-pub` | `No issues found!` |
| `installer\build_flutter.ps1` | `FLUTTER_BUILD_OK … bytes=140288 total_bytes=42155878` |
| `stage_payload.ps1 -Mode PRODUCTION` | `STAGING_OK … files=2833 total=555.7 MB` |
| `verify_payload.ps1` (clean stage) | `PAYLOAD_OK` |
| `verify_payload.ps1` (planted `.env` + `tests/test_leak.py`) | `PAYLOAD_FAILED: 3 violation(s)` |
| `render_service_xml.ps1` (non-default paths + `-PgService`) | rendered paths correct, `<depend>` injected |
| `render_service_xml.ps1` (default paths) | byte-identical to the template (`diff` empty) |
| `pytest` — launcher/service/endpoint/database-env suites | 47 passed |
| `pytest tests/unit` (full) | 20 failed / 3541 passed / 1646 skipped — all 20 are pre-existing failures caused by `PORT = 0` in the current WIP `config.py`/`conftest.py`, none in code changed here (§3.1) |
| `flutter test` (5 suites touching changed files) | `All tests passed!` (37) |
| `ISCC /DPRODUCTION` | exit 0, 505,090,902 bytes |

## 10. Rebuild after the first real install attempt (2026-11-13, 15:17)

Your first install reached the `provision` step and failed with `exit=1`. Findings and fixes:

1. **Unexpanded Inno constants (cause of the odd command line).** `ProvisionArgs` built the command from a bare `{#PgInstallDir}` / `{#PgDataDir}`. ISPP substitutes the *define text* at compile time, so the backend received the literal `{autopf}\SupermarketPro\PostgreSQL\18`. Both arguments are now produced with `ExpandConstant('{#PgInstallDir}')`, which yields real paths at run time. (The first attempt showed real paths because it came from the older 10:45 build.)
2. **Real reason for `exit=1`.** Reproduced manually with the installed interpreter: `plan: reuse (PostgreSQL 18.6-5, C:\Program Files\PostgreSQL\18)` → no maintenance password was supplied → the pass tried to connect as `app_user` → `FATAL: password authentication failed for user "app_user"`. The reason was also being lost because `provision_report.json` could not be rewritten (PermissionError from a non-admin run) *before* anything was printed.
3. **Reuse now works and is explicit.** A new installer page ("This PC already has PostgreSQL") asks for that server's superuser password when a PostgreSQL install is detected (registry `SOFTWARE\PostgreSQL\Installations` or `postgres.exe` owning 5432) and is skipped on a clean PC. The password is passed by file, deleted immediately, never logged, and stored only in `<DATA_DIR>\config\pg_admin.env` (needed for upgrades and pre-migration backups) — exactly where a dedicated install already stored it. The pass creates only its own role and database.
4. **Never touching a foreign database.** New guard: on a *fresh* install against a reused server, if the target database already exists, provisioning refuses (`exit 3`) instead of migrating somebody else's database. The message tells the operator to re-run with `/DBNAME=<name>`, which the installer now honours (`{param:DBNAME|}`), so an install can coexist with your `supermarket_pro` dev database without reading or altering it.
5. **Real reason in `install_steps.log`.** The backend now writes `<DATA_DIR>\logs\provision_error.txt` on every failure (including unexpected crashes, via an entry-point guard) and prints the JSON report even when the report file cannot be written; `setup.iss` reads that file back into `install_steps.log` (`provision reason: …`) before raising.

Verified: `pytest tests/unit/test_postgres_provisioning.py tests/unit/test_release_provisioning.py` → 92 passed / 1 skipped; manual runs confirm (a) no password on a detected server → `exit 2` with the actionable "enter the superuser password" message, (b) wrong superuser password → `exit 1` with the postgres authentication error and `pg_admin.env` persisted, (c) every failure leaves `provision_error.txt`. The successful reuse path itself needs your real `postgres` password and was **not** executed here — it is the first thing to try on the next install. Nothing was written to, migrated or dropped in any existing database during these tests.

Three installer compiler issues were found and fixed while making this change: a Pascal comment containing `}` terminated early, a continuation line starting with `[` was read as a section tag, and Inno 7 does not define the `TInputQueryPage` alias (it is `TInputQueryWizardPage`).

Rebuilt with `installer\build_release.ps1 -Mode Production`: 505,093,771 bytes, SHA-256 `2CA089A0…D36B`.

## 11. Maintenance-password verification (review fix, 2026-11-13)

A code review found that the superuser password was written to `pg_admin.env` **before** it was verified, and `_persist_admin_password` used `O_EXCL` (never rewrites), so a wrong password could never be corrected.

1. **Verify on Next.** The wizard now test-connects with the detected instance's own `psql.exe` (`HKLM\SOFTWARE\PostgreSQL\Installations\<id>\Base Directory`) as `postgres` to `127.0.0.1:5432`, `-w` (never prompt), 5 s timeout. The password is passed in `PGPASSWORD` (never on a command line, never in the generated `.bat`), is cleared immediately, and the `.bat` is deleted. A failure blocks Next with psql's own message and the field stays editable. If no `psql.exe` can be found the test cannot run and the field is accepted (the backend still refuses to persist anything unverified).
2. **Persist only after verification.** `_persist_admin_password` moved to the end of `installer_provision.py` and runs only when provisioning succeeded; it writes to a temp file and `os.replace`s it, so an interrupted run leaves no partial or wrong credential. `--save-admin-password` documents this contract.
3. **Stale stored password.** On a re-run/upgrade with the field empty, the stored password is test-connected too: if the server rejects it, it is renamed to `pg_admin.env.rejected-<timestamp>` (moved aside, never silently reused) and Next is blocked until the current password is typed; the corrected password overwrites the stored one after a successful pass. The backend additionally classifies a rejected *stored* password as `exit 4` with an explicit message, instead of failing mid-migration.
4. **No wrong file after a failed install.** Verified by test: a rejected supplied password leaves `config/` without any `pg_admin.env`; a rejected stored password leaves the existing file byte-identical (nothing rewritten).

Verified: `pytest tests/unit/test_postgres_provisioning.py tests/unit/test_release_provisioning.py` → 92 passed, 1 skipped; manual runs confirm `exit 4` for both rejection paths, `pg_admin.env` absent after a failed install, and `psql` returning `FATAL: password authentication failed for user "postgres"` (exit 2) as the text shown to the operator. The successful-acceptance path still needs the real password and is not exercised here. Nothing was written to or changed in any existing database.

Rebuilt: 505,095,913 bytes, SHA-256 `A7F0EA90…3BCC`.

## 12. Reuse never trusts `database.env` (review fix)

Evidence from the server (`\du` showed only the `postgres` role) located the bug precisely: in `provision_database`, `ensure_role()` ran **only in the "database absent" branch**. On a reused server that already held a database with the target name (the operator's own `supermarket_pro`), the role was never created and the migrations then connected as `app_user` — `FATAL: password authentication failed for user "app_user"`. A `database.env` left by the failed install was pure assumption; nothing checked it against the server.

New order of operations in `provision_database` (always through the maintenance credential):

1. `connect` — as `postgres` (admin URL).
2. `role` — always: role missing → `CREATE ROLE app_user LOGIN PASSWORD <database.env>`; role present → `ALTER ROLE app_user WITH LOGIN PASSWORD <database.env>` (`ensure_role_password`). A stale `database.env` is thereby repaired, never trusted; no other role is ever touched.
3. `database` — created only when absent, owned by the role; re-created/dropped never.
4. `app_login` — `check_connectivity(app_url)` **before** migrations; failure raises `CredentialsError` telling the operator to delete `<DATA_DIR>\config\database.env` and re-run.
5. migrations, RBAC.

Database naming on a shared server: the wizard now lists the server's databases after the password test succeeds. If `supermarket_pro` already exists on a fresh install it explains that the database is not ours and will not be touched, and switches this installation to `supermarket_pro_install` (or the next free `…_N`); `/DBNAME=<name>` is honoured, and an explicitly requested name that already exists blocks Next with a clear message instead of exiting 3 later. `ResolveIdentity` uses the chosen name, which flows into `.env`, provisioning and the service.

`provision_error.txt` is now written by **every** failure path: all early returns go through `_fail()`, `SystemExit` from the backup/dedicated-install helpers records its code, and unexpected exceptions still record the type and message.

Tests added (`tests/unit/test_postgres_provisioning.py`): stale `database.env` + missing role → role created through the admin URL with the stored password and `app_login` applied; existing role → exactly one `ALTER ROLE app_user … PASSWORD` and no `CREATE ROLE`; reconciliation touches no other role. `ALLOWED_SQL` now permits `ALTER ROLE` and the destructive list names destructive `ALTER`s explicitly. Suite result: **108 passed, 1 skipped** (provisioning + release + launcher).

Not exercised here: the real-server run (needs the `postgres` password) and `tests/integration/test_postgres_lifecycle.py`. Nothing was created, altered or dropped on the live server during this work.

Rebuilt: 505,097,936 bytes, SHA-256 `06E3E711…E5A1`.

---

Full backend unit suite (`pytest tests/unit`) was executed separately; its per-test outcome is captured in `%TEMP%\pytest_unit.log` on the build PC. Every suite that covers a file changed in this release passed. Long-running integration-style cases in that suite are timing/DB dependent and were not re-run individually; the rehearsal harness (§3, Phase 4) remains the one meaningful end-to-end check and is deferred to §5.

## 13. Post-install re-discovery reported a Running service as "not running" (2026-11-14)

**Reported:** on a clean sandbox the dedicated install finished (service
`postgresql-supermarketpro-18` created and Running per `Get-Service`), then
provisioning aborted with *"the post-install plan is install-dedicated:
PostgreSQL 18.6-5 (C:\Program Files\SupermarketPro\PostgreSQL\18): the Windows
service postgresql-supermarketpro-18 is not running"*, and no
`provision_report.json` / `database.env` were written.

**Cause (three separate defects):**

1. `postgres_discovery.parse_sc_query_states` read the *localized* state word
   of `sc query` (`STATE : 4  RUNNING`). The field name and the word are
   translated on some Windows languages, so the state string came back empty,
   and the plan message printed `item.service_state or 'not running'` — a
   healthy server described as stopped. Now the state comes from the numeric
   Windows service-state code (1-7, locale-invariant), with a per-service
   `sc query <name>` fallback (`parse_sc_single_state`) that works even when
   the field names are localized (`NOM_SERVICE` / `ÉTAT`).
2. `plan_provisioning` no longer claims "not running" for an unknown state; it
   says the state could not be read and points at `sc query <name>`.
3. The installer re-ran discovery after installing its own instance. That
   re-discovery could only add races (postmaster still starting, registry key
   not yet visible). `installer_provision.py` now keeps the facts it created
   (`--pg-install-dir`, `--pg-data-dir`, port, service name, generated
   superuser password), waits for `SELECT 1` with the instance's own
   credentials (`_wait_for_server`, up to 90 s, every attempt logged with a
   timestamp) and plans from `_known_instances()` instead.

Also in this build:

* **The wizard-verified connection is authoritative.** `setup.iss` passes
  `--verified-server --admin-host 127.0.0.1 --pg-bin-dir <bin>` once the
  maintenance password has been test-connected on the wizard page, and
  `installer_provision.py` builds the plan from that endpoint (querying
  `SHOW server_version`), never from a fresh discovery pass. Exit 4 if the
  endpoint is no longer reachable.
* **Readiness instead of netstat/`tasklist`.** The installer used to parse
  `netstat` for the localized `LISTENING` word; the listener test is now
  locale-proof (local address `:<port>` plus foreign `:0`), and both
  `ExistingPostgresDetected` and `PrepareToInstall` call `pg_isready`
  (cached, retried 5×1.5 s) so a server that is still starting is not
  mistaken for a missing one.
* **Evidence on every failure path.** `_fail()` now also writes
  `provision_report.json` (previously only `provision_error.txt`), and the EDB
  installer's stdout/stderr is saved to `<DATA_DIR>\logs\pg_install.log`.
* **Dedicated-install limits and progress.** `--disable-components` keeps only
  `stackbuilder` — the identifier the shipped builds already pass. EDB's
  documented list is `server pgAdmin stackbuilder commandlinetools`, but
  `--help` could not be run against the staged installer (it requires
  elevation), so `pgAdmin` is **not** passed: an unverified component name must
  not appear on an unattended command line. `server` and `commandlinetools`
  stay enabled because provisioning needs `psql`, `pg_isready` and `pg_dump`.
  No install-time measurement was taken and **no speed-up is claimed**; the
  ~20 minutes seen on the sandbox remain unexplained. What this build adds is
  evidence: each sub-step (install, readiness, role, database, app_login,
  migrations, RBAC) is logged with a timestamp and elapsed time,
  `<DATA_DIR>\logs\pg_install.log` keeps the EDB installer's own
  stdout/stderr, and the wizard shows a status line while pip/provisioning run.
* **Retry after the partial state** (`pg_admin.env` present, service Running,
  no `database.env`) plans as `reuse` and never reinstalls PostgreSQL.

**Checks executed:** `pytest tests/unit/test_postgres_provisioning.py
tests/unit/test_postgres_discovery.py tests/unit/test_release_provisioning.py`
→ 141 passed, 1 skipped (includes new regression tests
`TestDedicatedInstanceIsSeenAsRunning` — custom service name, localized output,
stopped state — and `test_unknown_service_state_never_claims_not_running`).
`ISCC /DPRODUCTION` compiles clean; `build_release.ps1 -Mode Production`
prints `RELEASE_OK`.

**Not executed here:** the end-to-end clean-machine install. This PC has the
development PostgreSQL 18 on 5432 with the developer's databases and no
superuser password is available to this session, so the dedicated-install and
provisioning-reuse paths cannot be exercised without touching that server. The
acceptance test remains: on a fresh Windows VM, run the setup, then
`curl http://localhost:8000/api/v1/health` must answer `connected`.

**Rebuilt:** 505,102,177 bytes, SHA-256 `F0475CE2…CFE7`.

## 14. Empty DACLs, no post-start check, crash loop (sandbox evidence, 2026-11-14)

**Reported:** `config\.env`, `config\secrets.env`, `config\database.env` were
created with an empty DACL (no ACE, inheritance not applied). The
NetworkService backend crash-looped on `PermissionError`, WinSW logged
"finished with 3" every second, `pg_admin.env` was equally unreadable, and
administrators could not read `logs\install_steps.log`. The installer still
reported success.

**Cause.** The old `grant_data_dir_acl.ps1` did one recursive pass over the
whole data root: `icacls <DATA_DIR> /grant …:(OI)(CI)… /T` and then
`icacls <DATA_DIR> /inheritance:r /T`. Reproduced on a scratch tree with the
exact sequence: afterwards `icacls` on a file inside the tree answers
*"Access is denied"* and creating a new file there is denied too — a
protected DACL that grants nothing except to the three named SIDs. The same
`/T` also walked into `postgres\data`, replacing PostgreSQL's own ACLs (which
is what broke `postgresql.conf` in the sandbox). Credential files must never
depend on inheritance from a tree whose DACL is being rewritten underneath
them.

**Fix: explicit, per-object, SID-based ACLs applied as the last step before
the service starts** — `app/core/acl.py`, run by
`installer_selfcheck.py --phase pre-service`, wired in `setup.iss` as
`HardenConfigAcls` immediately after provisioning and before
`ProductionServiceRegister`. Never recursive: `icacls_argv()` asserts `/T` is
absent, and `postgres\` / `data\` are skipped by name.

### Exact command lines (`<DATA>` = `C:\ProgramData\SupermarketPro`)

```
icacls "<DATA>\config\.env"        /inheritance:r /grant *S-1-5-20:R /grant *S-1-5-32-544:F /grant *S-1-5-18:F
icacls "<DATA>\config\secrets.env"  /inheritance:r /grant *S-1-5-20:R /grant *S-1-5-32-544:F /grant *S-1-5-18:F
icacls "<DATA>\config\database.env" /inheritance:r /grant *S-1-5-20:R /grant *S-1-5-32-544:F /grant *S-1-5-18:F
icacls "<DATA>\config\pg_admin.env" /inheritance:r /grant *S-1-5-32-544:F /grant *S-1-5-18:F
icacls "<DATA>\logs"                /grant *S-1-5-20:(OI)(CI)M /grant *S-1-5-32-544:(OI)(CI)F /grant *S-1-5-18:(OI)(CI)F
```

`S-1-5-20` = NETWORK SERVICE, `S-1-5-32-544` = BUILTIN\Administrators,
`S-1-5-18` = LOCAL SYSTEM. The `*` prefix makes icacls resolve the SID
directly, so no localized name is ever looked up. `pg_admin.env` gets **no**
service ACE: `run_production.py` never opens it (only
`installer_provision.py` does), so granting it would only widen exposure of
the superuser password.

### Expected `icacls` output on a clean machine (by SID)

```
<DATA>\config\.env
        S-1-5-18:(F)        (NT AUTHORITY\SYSTEM  /  AUTORITE NT\Système)
        S-1-5-32-544:(F)    (BUILTIN\Administrators  /  BUILTIN\Administrateurs)
        S-1-5-20:(R)        (NT AUTHORITY\NETWORK SERVICE  /  AUTORITE NT\SERVICE RÉSEAU)
        no (I) inherited entries — the DACL is protected
        SDDL: D:PAI(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;NS)

<DATA>\config\pg_admin.env
        S-1-5-18:(F)
        S-1-5-32-544:(F)
        SDDL: D:PAI(A;;FA;;;SY)(A;;FA;;;BA)      — no NS ACE

<DATA>\logs
        S-1-5-18:(OI)(CI)(F)
        S-1-5-32-544:(OI)(CI)(F)
        S-1-5-20:(OI)(CI)(M)
        inherited (I) entries from <DATA> remain — inheritance is KEPT
        SDDL starts with D:AI (not D:PAI)
```

Verification reads the DACL through `icacls <path> /save <tmp>` (UTF-16LE,
no BOM) and checks the locale-independent SDDL codes `SY`/`BA`/`NS`, the
`PAI` (protected) versus `AI` (inherited) flag and the access mask. Nothing
localized is parsed; only exit codes decide success.

### Post-start self-check — no more false success

`installer_selfcheck.py --phase post-service` polls
`http://127.0.0.1:8000/api/v1/health` for up to 60 s and requires
`"database": "connected"`. On failure it writes the tails of
`SupermarketProBackend.err.log`, `SupermarketProBackend.out.log`,
`backend.log` and the newest PostgreSQL log to `<DATA>\logs\selfcheck.txt`;
`setup.iss` copies those into `install_steps.log`, shows "The files were
installed, but the installation is NOT working yet" on the final page, skips
`CommitIdentity` and never logs `=== install OK ===`. PostgreSQL readiness
before provisioning already has its own 90 s retry loop. When a config file
is unreadable, `run_production.py` now prints the account name and the exact
path plus the `icacls` repair line.

### Service stop/restart

WinSW: `<onfailure action="restart" delay="10 sec"/>`, then `30 sec`, then
`60 sec`, with `<resetfailure>1 hour</resetfailure>`; `<stoptimeout>30 sec`
makes a stop wait for the Ctrl+C shutdown and then terminate the child.
WinSW cannot branch on an exit code, so a configuration error (exit 3) cannot
disable restarts outright — what is guaranteed is that the "finished with 3
every second" loop becomes at most one attempt per minute.

### The ~20 minute PostgreSQL install — not measured

No timing data exists for the sandbox run, so nothing was optimised. This
build only collects evidence: every sub-step is timestamped with elapsed
time, `<DATA>\logs\pg_install.log` keeps the EDB installer's stdout/stderr
and exit code, and `--debugtrace <DATA>\logs\pg_edb_install.log` (a
documented EDB option) records the installer's own step-by-step trace.
Reading that trace on the next sandbox run will show whether initdb, the VC++
runtime, AV scanning or something else dominates.

### Checks executed

* `pytest` on `test_installer_acl.py`, `test_service_winsw.py`,
  `test_production_launcher.py`, `test_release_provisioning.py`,
  `test_postgres_provisioning.py`, `test_database_env_handoff.py` →
  **155 passed, 1 skipped**. New: `TestCommandLines` (exact icacls argv, no
  `/T`), `TestSddlCheck` (accepted/rejected SDDL), `TestSelfCheck` (health
  parsing, diagnostics, log tails), `TestInstallerWiring` (ACL step before
  service registration; a failed self-check never reports success), plus the
  WinSW policy test now requires escalating delays ≥ 10 s.
* Real run of the ACL step on a scratch tree on this PC:
  `installer_selfcheck.py --data-dir <tmp> --phase pre-service` → exit 0 in
  0.4 s, `ACL-SELF-CHECK OK`, printing the five command lines above; the
  resulting ACLs were read back with `icacls` and match the expected output.
* `ISCC /DPRODUCTION` compiles clean; `build_release.ps1 -Mode Production
  -SkipFlutter` → `RELEASE_OK`.

### Not verified

* No clean-Sandbox install of this build: the host's PostgreSQL 18 on 5432
  holds `supermarket_pro` and no superuser password is available here, so an
  install must not be run on this PC. Everything above about a fresh machine
  is argued from code, unit tests and the scratch-tree run.
* `icacls` output on a French machine was verified only for shape (names are
  localized, SIDs are not); the self-check never parses names.
* The `/save` audit path under a low-privilege context is untested — the
  installer runs elevated, and a failure there now aborts the install rather
  than continuing silently.
* The 20-minute install stays unexplained until `pg_edb_install.log` from a
  sandbox run is read.

**Rebuilt:** 505,113,427 bytes, SHA-256 `AF1FCFA7…B1A8`.

## 15. Password ending in "@" broke the reuse path (2026-11-14)

**Reported:** `/DBNAME=supermarket_pro_install` on a PC that already runs
PostgreSQL 18 failed with `provision exit=4` and *"the PostgreSQL maintenance
password supplied to the installer was rejected by the server … Underlying
error: database connection failed: connection to server on socket
"@127.0.0.1/.s.PGSQL.5432" failed: Invalid argument (0x00002726/10022)"*,
although the wizard's `psql` test had accepted the same password.

**Cause.** `installer_provision.py` built the maintenance URL by hand:

```
postgresql://{user}:{password}@127.0.0.1:{port}/postgres
```

A password ending in `@` produced `…secret@@127.0.0.1…`: the userinfo ended at
the first `@`, the second one made the host empty, and psycopg2 fell back to
`socket "@127.0.0.1/.s.PGSQL.5432"`. Any of `@ : / % # ? &` would do the
same. The error was then mapped to "password rejected", which sent the
operator after a credential that was in fact correct.

**Fixes**

1. `app/core/postgres_provisioning.py`
   * new `build_url()` — `sqlalchemy.engine.URL.create(...).render_as_string()`
     percent-encodes every reserved character; `DbParams.from_url` already
     decodes with `unquote`, so `psql`/`pg_dump` still receive
     `PGPASSWORD` with the original bytes.
   * `classify_connection_error()` replaces the old two-token heuristic and
     never guesses:
     * SQLSTATE **28P01 / 28000** (locale-proof) or an authentication
       sentence → `CredentialsError`;
     * `invalid dsn` / `invalid argument` / `missing "="` /
       `invalid connection string` → `MalformedConnectionError`
       ("installer defect, not a password problem");
     * refused / timeout / DNS / "starting up" → `InstanceUnavailableError`;
     * anything else → `ProvisioningError` with the raw driver text.
     The raw text is always kept, passwords scrubbed.
2. `installer/installer_provision.py`
   * admin verification now uses `psycopg2.connect(host=…, port=…, user=…,
     password=…, dbname=…)` — keyword arguments, no URL to misparse —
     and both URLs are built with `build_url()`.
   * distinct exit codes: **4** credentials refused, **5** server
     unreachable (password never tested), **6** unusable connection string.
   * `_read_password()` no longer `strip()`s: only a trailing CRLF/LF/CR is
     removed, so leading/trailing spaces and `@` survive; `utf-8-sig`
     tolerates a BOM.
   * `_load_admin_password()` no longer strips the value from
     `pg_admin.env` either.
3. `app/core/secrets.py` — `_validate_external_password` rejects
   surrounding whitespace explicitly instead of silently trimming it
   (generated passwords are URL-safe `token_urlsafe`, so they never need it).
4. `installer/setup.iss`
   * the password page no longer `Trim()`s what the operator typed
     (`Trim()` is used only for the empty-field test), so the value
     `psql` verified is the value written to the hand-off file
     (`SaveStringToFile`, no newline, UTF-8 without BOM) and the value the
     backend receives.
   * the database-name check now logs both outcomes: `/DBNAME=<name>` taken
     (abort + message) and the automatic switch away from
     `supermarket_pro` (message + `LogStep`).
5. SQL that carries a password keeps using the `E'…'` escape literal
   (`_quote_literal`, backslash and quote escaped) and validated
   identifiers; `psql`/`pg_dump` still get the password only through
   `PGPASSWORD`, never argv or a `.bat` file.

### Regression tests (`tests/unit/test_password_special_characters.py`, 47 cases)

Passwords `trailing@`, `p@ss:word/1%2#3?4&5!6'7"8^9`, `lead space and @`,
`espace finale@ `, `a:b/c@d%e#f?g&h!i^j'k"l`, `+slash\back@slash` covering:
`build_url` → `DbParams.from_url` → `make_url` round trip (alembic/SQLAlchemy
path), no unencoded `@` in the userinfo, `maintenance_url`, `safe_repr`
(no password), `_probe_admin` keyword arguments (no URL), the four error
classes, `ensure_role` / `ensure_role_password` `E'…'` quoting,
`create_database` identifiers, `database.env` round trip +
`run_production._database_url_with_password`, `pg_admin.env` save/load, and
the wizard hand-off file (with and without CRLF).

Suite: **202 passed, 1 skipped** across
`test_postgres_provisioning`, `test_password_special_characters`,
`test_release_provisioning`, `test_production_launcher`,
`test_database_env_handoff`, `test_installer_acl`, `test_service_winsw`.

### Live evidence on the real dev server (read-only, 2026-11-14)

Run with the operator's own superuser password (10 bytes, ends with `@`),
passed only through a temporary file that was deleted afterwards:

* the hand-off file round trip is **exact** (`_read_password` returns the same
  10 bytes, still ending in `@`);
* the OLD hand-built URL reproduces the reported failure verbatim —
  `connection to server on socket "@127.0.0.1/.s.PGSQL.5432" failed:
  Invalid argument (0x00002726/10022)` — and is now classified
  **MalformedConnectionError** ("installer defect, not a password problem")
  instead of "password rejected";
* the NEW path (`psycopg2.connect(host=…, port=…, user=…, password=…,
  dbname=…)`) logs in successfully (`SELECT 1`);
* inventory before the operator's own install: 10 non-template databases
  (`health_system_management`, `pos_db`, `postgres`,
  `supermarket_bench_largesale`, `supermarket_bench_phase14`,
  `supermarket_bench_phase17`, `supermarket_pro`, `supermarket_pro_r3_absent`,
  `supermarket_pro_r3_test`, `supermarket_pro_test` — 12 with `template0/1`),
  roles: `postgres` only; `supermarket_pro_install` absent, `app_user`
  absent — i.e. the failed run created nothing.

### Not verified

The full reuse install (`/DBNAME=supermarket_pro_install`, role + database +
migrations + RBAC + service + health) was **not** executed here: the operator
runs it themselves with this build. Unit tests do not prove an end-to-end
install.

**Rebuilt:** 505,115,641 bytes, SHA-256 `1FAA9DC0…1A01`.

---

## R6 — "Klick POS" display name + installer credential policy (2026-11-24)

### 1. Deliverable (new build)

| Item | Value |
|---|---|
| File | `D:\R5Isolation\build\KlickPOS-Setup.exe` |
| Size | 528,273,618 bytes (503.8 MiB) |
| SHA-256 | `f66dd1775a79ea8a56aef71cee59298cdd612896f43bbb211b8a4b5a29e9860c` |
| Mode | PRODUCTION |
| Signature | **UNSIGNED** — no certificate configured on the build PC |
| Staged payload | `D:\R5Isolation\stage\PRODUCTION` — 2,841 files / 650.7 MB, `PAYLOAD_OK` |
| Build log / evidence | `D:\R5Isolation\build\build_PRODUCTION.log`, `build_evidence.log` (`2026-11-24 10:40:01 mode=PRODUCTION exit=0 duration_ms=45806 … signed=false`) |
| Flutter bundle | `supermarket_pos.exe` 140,288 B, SHA-256 `b11dadb765280cf48758e4acc9219ddc89e49803dc67028c4ca69a8805099773`, 22 files / 135.1 MB |
| Version | **unchanged 1.0.0** (pubspec `1.0.0+1`, `AppConstants.appVersion`, `setup.iss` `MyAppVersion`, backend `VERSION`) |

The previous accepted build (`SupermarketPro-Setup.exe`, 505,097,936 B, SHA-256
`1FAA9DC0…1A01`) is **still** in `D:\R5Isolation\build`; the new artefact has a
different file name, so take `KlickPOS-Setup.exe`.

**Size:** +23.2 MB vs the accepted build, and it is the *client* bundle:
`app\` is 135.1 MB / 22 files now (40.2 MB / 20 files before) after the new
Flutter features/dependencies. The backend payload shape is unchanged.

### 2. TASK 0 — the owner's changes since the accepted build

| Change | Assessment / risk |
|---|---|
| `new_app/backend/app/main.py` (+44) | Lifespan now calls `_warn_if_license_keys_unusable()`: a package whose `verification_keys.json` is missing/empty/malformed says so once at startup and never blocks startup. Low risk; no new dependency. |
| `app/licensing/verification_keys.json` + `release_metadata.json` | They now ship the **public** key `test-2026` (they were `{}`). **Licensing risk (needs the owner's decision):** any code signed with that test key's private half activates this build; a production build that ships only a throwaway test key hands licence issuance to whoever holds it. Fingerprints in the two files match (test-verified). No private material in either file. |
| `new_app/lib/core/strings.dart` | `license_error_invalid_key` reworded (ar/fr/en) to "this server was built without the signing key". Consistent with the backend warning; no behaviour change. |
| `tests/unit/test_license_keys_startup_warning.py` (new) | 5 tests, all pass. |
| `new_app/license_manager/` (new, untracked) | A separate FastAPI service + Next.js dashboard (with `node_modules`, Docker, Firebase). It is **not** part of the Windows product: `stage_payload.ps1` copies only `new_app/backend/{app,migrations,winsw}` plus the compiled Flutter Release folder, so nothing from it is staged (`verify_payload.ps1` passed on the staged tree). It must not be committed to the release branch or zipped into `new_app_upload*`. |
| `command.txt`, `label_print_changes.txt`, `tatus` | Editor/scratch files; not staged (`tatus` is even in the payload gate's forbidden names). Nothing to do. |

No new Python dependency (`requirements.lock.txt` / wheelhouse unchanged), no
`pubspec.yaml`/`pubspec.lock` change, **no new Alembic migration**, no new
environment variable or port, no change to data paths, ACL/SID scripts or the
licensing state files' format.

### 3. What changed in this pass

**REQUEST 1 — the installer reads its own stored credentials**

| File | Change |
|---|---|
| `installer/setup.iss` | New `ServiceExists()` (`sc query` **exit code** only) and `OurPostgresServerPresent()` (service `postgresql-supermarketpro-18` **and** `C:\Program Files\SupermarketPro\PostgreSQL\18`) — no localized text anywhere. New `PasswordPageNeeded()`: no server → page skipped; stored `config\pg_admin.env` tested with a real psql login → accepted means **no page** and the value is handed to provisioning through the existing temporary file + `--verified-server`; rejected → page shown once with the server's own reason. Our own server: page never shown. `PrepareToInstall` refuses (before copying anything) when our own server exists but `pg_admin.env` is missing/empty, with the recovery path, instead of creating a second empty database. The stale stored value is no longer renamed/moved aside at page time (`DiscardStoredAdminPassword` removed); it is overwritten only after a successful, verified provisioning pass (`--save-admin-password`). `PostgresBinDir()` prefers our own `…\PostgreSQL\18\bin\psql.exe`. |
| `installer/setup.iss` (identity) | New `DatabaseNameFromEnv()` reads the surviving `config\.env` `DATABASE_URL`; an uninstall+reinstall reuses that database (`IdentityReused`) instead of minting `supermarket_pro_2`, is backed up before migrating (M3 `--backup-dir`) and is not flagged `--fresh-install`. `EnsureEnvFile` preserves an existing `.env` (it is configuration, not an artefact). `CheckFreshDatabaseName` no longer renames the database when a surviving configuration names it. |
| password generation | Unchanged and still the only source: `secrets.token_urlsafe(18)` for the dedicated `postgres`, `ensure_database_password()` for `app_user`. No default password exists in any file (asserted by test). |

**REQUEST 2 — display name "Klick POS"**

| File | Change |
|---|---|
| `installer/setup.iss` | `MyAppName`/`MyAppPublisher` → `Klick POS` (title, start-menu group, desktop shortcut, Apps & Features / `UninstallDisplayName`, `DefaultGroupName`), output `KlickPOS-Setup.exe` / `KlickPOS-Setup-REHEARSAL.exe`, `STORE_NAME=Klick POS` in the generated `.env`, and the user-facing messages ("used by the Klick POS service", "Klick POS never reuses or modifies…"). |
| `installer/build_installer.ps1`, `build_release.ps1`, `rehearsal_harness.ps1`, `stage_payload.ps1` | New artefact names everywhere (`build_installer.ps1` also builds it, so the name had to change there). |
| `installer/INSTALL_NOTES.txt` | Rewritten for Klick POS; new paragraphs on the reused server's own password, on our own server never asking, and on keeping `config\` with the backups. |
| `new_app/backend/winsw/SupermarketProBackend.xml` | `<name>Klick POS Backend</name>`, description prefix. **`<id>SupermarketProBackend</id>` unchanged.** |
| `new_app/windows/runner/main.cpp`, `Runner.rc` | Window title `L"Klick POS"`; `FileDescription`/`ProductName` `"Klick POS"`. `InternalName`/`OriginalFilename`/`CompanyName` and the `supermarket_pos.exe` binary name are unchanged (the installer, the WinSW XML and every shortcut reference it). |
| `new_app/lib/core/constants.dart`, `strings.dart` | `appName` and `app_name` (ar/fr/en) → `Klick POS` (About page product name + shell wordmark); the "service not running" and "not a … server" messages name Klick POS and the "Klick POS Backend" service. |
| `new_app/backend/app/core/config.py`, `app/models/settings.py` | Default store name (receipt header fallback for a new install) → `Klick POS`. A store the operator already configured is untouched. |
| `docs/PHASE_0_INSTALLATION_DEPLOYMENT_AUDIT.md`, `PROJECT_REPORT_PART_2.md`, `docs/R5_INSTALLER_DESIGN.md` | Output file name updated. The evidence table in `R5_INSTALLER_DESIGN.md` (§ builds of 2026-11-13) deliberately keeps the names those files actually had. |

**Frozen on purpose (upgrade compatibility):** Inno `AppId`
`{9E41A7C2-5B3F-4D18-B6E9-0C5A2F7D3301}`, `C:\Program Files\Supermarket Pro`,
`C:\ProgramData\SupermarketPro`, `supermarket_pro` (and the `/DBNAME`
escape hatch), `postgresql-supermarketpro-18`, WinSW id
`SupermarketProBackend`, the firewall rule names (renaming them would leave
the previous install's rules behind), the registry keys and the ACL/SID
scripts. Each of these is asserted by the new test module.

**Tests added** (both files are source-contract tests over the shipped
installer — they do not claim an installer was run):

* `tests/unit/test_installer_credentials.py` (24 tests): our-own-server
  detection by service name + directory only, `sc query` exit code and never
  a state word, "our server never reaches the ask branch", missing
  `pg_admin.env` + surviving data refused with the recovery path, stored
  password read from `config\pg_admin.env`, accepted → no page and verified,
  rejected → ask once with the explanation, foreign server still asked, page
  gating (`ShouldSkipPage`), uninstall deletes only `license\`, reinstall
  reuses the database named by the surviving `.env` and is not a fresh
  install, the Pascal never logs the password, the hand-off file is the only
  write, no default password anywhere, both credentials are randomly
  generated, and the file-level rule that a stored value is replaced only
  with `overwrite=True`.
* `tests/unit/test_installer_product_name.py` (12 tests): the new display
  name in setup.iss/runner/strings/constants/default store name, the new
  output file name in every script, and the frozen identifiers listed above.

**Tests updated** (they pinned the old wordmark): `test/unit/app_branding_test.dart`
(the brand is one untranslated proper noun in all three locales; the
"no supermarket wording" guards are kept), `test/widget/auth_shell_test.dart`,
`test/widget/about_screen_test.dart`.

### 4. Tests run

| Suite | Result |
|---|---|
| Requested backend files: `test_password_special_characters`, `test_postgres_provisioning`, `test_release_provisioning`, `test_production_launcher`, `test_database_env_handoff`, `test_installer_acl`, `test_service_winsw`, `test_license_keys_startup_warning` + the two new modules | **244 collected → 243 passed, 1 skipped** |
| Files touched by the default-store-name change: `test_settings`, `test_config`, `test_receipt_identity`, `test_print_export`, `test_phase6_facturation_settings`, `test_export_render`, `test_system`, `test_system_license_info`, `test_print_labels`, `test_licensing_verification_keys`, `test_settings_receipt_print_mode`, `test_health` | **339 passed, 13 failed — all 13 pre-existing**: `test_config::test_settings_loads_defaults` (`settings.PORT == 0` in this environment) and 12 in `test_settings_receipt_print_mode` (`UnauthorizedError: Missing authentication token`). Both reproduce with the old default forced (`STORE_NAME="Supermarket Pro"`), so they are not caused by these edits. |
| `flutter analyze --no-pub` | **No issues found** (94 s) |
| `flutter test test/unit/app_branding_test.dart test/unit/localization_parity_test.dart test/widget/about_screen_test.dart test/widget/auth_shell_test.dart` | **43 passed** |
| `installer/build_release.ps1 -IsolationRoot D:\R5Isolation -Mode Production` | **RELEASE_OK** — Flutter build, stage, `PAYLOAD_OK` (2,841 files), ISCC compile (which is also the compile check of the new Pascal). No ISCC warning or error. |

### 5. Migrations

No migration was added by the owner's edits or by this pass; the chain is
unchanged from the accepted build. Static check on the revision graph:
**39 revisions, a single head — `c4a9e2f7b183`
(`2026_11_21_1000_c4a9e2f7b183_0039_receipt_print_ask_mode.py`).**

`alembic upgrade head` on an empty database was **not** executed:
creating one requires the operator's PostgreSQL server (no credentials here,
and the brief forbids touching the dev databases), and this chain is
PostgreSQL-only — a throwaway SQLite file fails at an early revision with
`ALTER TABLE sales ALTER COLUMN sale_date SET DEFAULT now()`. The normal
installer path applies the chain to the new, empty database it creates, as
before.

### 6. Not verified (acceptance is the operator's Windows Sandbox run)

* The installer was **not run** on this PC, by instruction — so the wizard
  flows (our-server skip, stored-credential reuse, rejection re-prompt,
  uninstall+reinstall reuse, missing-`pg_admin.env` refusal) are pinned by
  source-contract tests only; the Inno/Pascal code compiles, but no page was
  clicked.
* No live PostgreSQL was used: provisioning against a real server, the psql
  password test in the wizard and the upgrade backup were not exercised.
* Migrations were not applied to any database (see §5).
* The build is unsigned (no certificate configured): SmartScreen will warn.
* The renamed window title and runner resources were compiled into the
  payload but the app was not launched.
* The old `SupermarketPro-Setup.exe` remains next to the new artefact in
  `D:\R5Isolation\build`.
---

## R7 — Licence-key trust profile + License Manager fixes, rebuilt installer (2026-11-26)

### 1. Deliverable

| | |
|---|---|
| File | `D:\R5Isolation\build\KlickPOS-Setup.exe` |
| Size | **528,275,894 bytes** (503.8 MB) |
| SHA-256 | **`a601bab4da2dd9e1ed42a09a12163ced5a57f64dfbeea359d465897755c14c10`** |
| Signed | **No** — no certificate configured (`SUPERMARKET_SIGN_PFX` unset); SmartScreen will warn |
| Version | **1.0.0** — unchanged (the owner did not ask for a bump; §5 of the brief says keep it) |
| Evidence | `D:\R5Isolation\build\build_evidence.log`, line `2026-11-26 09:48:27 mode=PRODUCTION exit=0 duration_ms=35381 bytes=528275894 sha256=a601bab4…c10 signed=false exe=…\KlickPOS-Setup.exe` |

Supersedes the Sandbox-accepted `f66dd177…9860c` (528,273,618 bytes). The
Flutter bundle is **byte-identical** to that build (`data\app.so`
`8e49b915…37e31`, runner exe `b11dadb7…09773`): nothing under `new_app/lib`,
`assets`, `pubspec.yaml` or `windows\runner` has changed since it was compiled
(24 Nov 10:17 → build 10:34). This build still re-ran the full Flutter release
build (no `-SkipFlutter`); the delta is in the Python backend and the staged
payload, not the client.

### 2. Changes reviewed (owner's, since the accepted build)

`git status` / `git diff --stat` at review time: 25 modified files, 3 untracked
entries, no staged hunks.

**Commit `7e324dc` — "fix(licensing): publish production verification key and
block staging trust in production"** (this is *not* uncommitted work; it is
already in `HEAD` and is the reason for this rebuild):

* `app/licensing/verification_keys.json` — now ships **`prod-2026-11`** plus
  the pre-existing **`test-2026`**; `release_metadata.json` carries both
  SHA-256 fingerprints.
* `app/licensing/verification_keys.staging.json` — **new**, staging-only public
  registry for key id `stg-2026-11`.
* `app/core/config.py` — new `STAGING_VERIFICATION_KEYS_FILE_NAME`,
  new `LICENSE_TRUST_PROFILE` (`production` | `staging`, default
  `production`), and `_reject_staging_trust_in_production()`: with
  `APP_ENV=production`, a non-`production` profile or an explicit
  `LICENSE_VERIFICATION_KEYS_FILE` pointing at the staging registry makes
  `Settings` construction fail. `run_production.py` repeats the check (exit 4).
* `customer_package.json` — staging registry added to `exclude_paths`,
  `must_exclude` and `forbidden_filenames`.
* New tests: `test_customer_package_boundary` (extended),
  `test_license_staging_profile` (412 lines), `test_license_keys_startup_warning`,
  plus the two installer modules from R6.

**Uncommitted work reviewed in this pass:**

* `app/main.py` (+40) — `_warn_if_license_keys_unusable()` called from
  `lifespan`: logs `license_verification_keys_unusable` (missing/malformed) or
  `license_verification_keys_empty` (no keys ⇒ every code fails
  `license_invalid_key`). It never blocks startup and never reads private
  material.
* `new_app/license_manager/service/auth.py` — `authenticate_admin` now lets
  `ApiError` (of which `SigningKeyError` is one) through instead of collapsing
  it into `UnauthorizedError`; App Check verification re-raises
  `SigningKeyError` explicitly. Effect: a host without the Firebase SDK
  answers **503 `signing_unavailable`** instead of a misleading 401.
  Two new tests in `tests/test_auth.py`, one in `test_firebase_verifier.py`.
* `lib/core/strings.dart` — `license_error_invalid_key` reworded in ar/fr/en
  ("this server was built without the signing key…"), alongside the R6 brand
  strings.
* Docs/installer edits are the R6 ones already described above.

#### Risks checked

| Item | Finding |
|---|---|
| New dependencies | **None.** `pubspec.yaml`, `pubspec.lock`, `pyproject.toml`, `requirements.lock.txt` are unmodified; the License Manager edits use only stdlib + `pytest`. Nothing new is needed in the offline wheelhouse. |
| New Alembic migration | **None** (§3). |
| New file that must not ship | `app/licensing/verification_keys.staging.json` — excluded by `stage_payload.ps1` from `exclude_paths` *before* the copy (fail-closed re-check), and the build log records `[stage] excluded from customer payload: app/licensing/verification_keys.staging.json`. Confirmed absent from `D:\R5Isolation\stage\PRODUCTION\backend\app\licensing\`. |
| Other untracked trees | `new_app/staging/` (scripts + one test), `new_app/dist/KlickPOS-Staging/`, `label_print_changes.txt`, `tatus` — none is copied by `stage_payload.ps1` (it copies `backend/app`, `migrations`, `winsw`, Flutter `Release`), and the payload file count is unchanged at 2,841. `command.txt` is a whitespace-only change. |
| Hard-coded paths / ports | No new path or port in the shipped code. `127.0.0.1:8010`, `%LOCALAPPDATA%\KlickPOS\Staging` and `supermarket_pro_staging` exist only in `new_app/staging/*.ps1`, which do not ship. |
| New env vars | `LICENSE_TRUST_PROFILE` (default `production`) and `LICENSE_VERIFICATION_KEYS_FILE` (already existed). Neither is required in `production.env`; the defaults keep the production trust set. |
| Licensing / data paths / auth | Trust registry only; `DATA_DIR`, backup-signing key, fingerprinting and the activation parser are untouched. `license_manager/` is a separate Render service and is not part of the installer payload. |

### 3. Migrations

**None added.** The chain is identical to the Sandbox-accepted build:
**39 revisions, single head `c4a9e2f7b183`
(`2026_11_21_1000_c4a9e2f7b183_0039_receipt_print_ask_mode.py`)** — verified
by `alembic heads` returning one line and `git status -- backend/migrations`
being clean. Because no revision is new, there is no new data-safety question
for an existing database; nothing to apply on a populated DB.

As in R6, `alembic upgrade head` was **not** executed anywhere: it needs a
PostgreSQL server (no credentials here, and the brief forbids the dev
databases), and a scratch SQLite file cannot run this PostgreSQL-only chain.

### 4. Licence key shipped

Verified directly in the **staged** tree
(`stage\PRODUCTION\backend\app\licensing\verification_keys.json`, byte-identical
to the source):

```json
{
  "prod-2026-11": "E0vJEGv1pN6Nf5mHZYTyMTRkTIbPeTGiyW2+1UG2dIM=",
  "test-2026":    "61mSoCP8q3mRcDlCdzFn/jBF/vOz5BgSsak4M5vqfqA="
}
```

* `release_metadata.json` lists the matching fingerprints
  (`prod-2026-11` → `sha256:574cbf39…e3fd1`, `test-2026` → `sha256:f3769d40…039e`).
* `stg-2026-11` is **not** in the payload; a grep for `stg-2026-11` in the
  staged tree matches only `verification_keys.README.md` prose (no key
  material). `verification_keys.staging.json` is absent.
* No private material ships: no `signing_keystore.json`, `issuance_log.jsonl`,
  `*.key/.pem/.p12/.pfx`, and no `private_seed` marker anywhere in the staged
  tree. `new_app/license_manager/` (its `node_modules`, `.venv`, deploy
  templates) is not part of the payload at all.

> **Warning — `test-2026` ships in the production build.** Its public half is
> listed next to `prod-2026-11`, so the official install accepts any activation
> code signed with the `test-2026` private half. That private half is **not** in
> this workspace (no keystore file exists in the repo), but the documentation
> describes `test-2026` as test material, so anyone who holds it can mint a
> Lifetime licence for any device. The build is fail-closed for *unknown* key
> ids, but not for this one. `test_license_staging_profile.py` currently
> asserts the production set is exactly `{"prod-2026-11", "test-2026"}`, so
> removing it is a code change plus a test change — left for the owner to
> decide. Nothing about it was modified in this pass.

### 5. Tests run

| Suite | Result |
|---|---|
| Backend: `test_password_special_characters`, `test_postgres_provisioning`, `test_release_provisioning`, `test_production_launcher`, `test_database_env_handoff`, `test_installer_acl`, `test_service_winsw`, `test_installer_credentials`, `test_installer_product_name`, `test_customer_package_boundary`, `test_license_keys_startup_warning`, `test_license_staging_profile` | **283 passed, 1 skipped** (67.5 s) |
| `flutter analyze --no-pub` | **No issues found** (82.5 s) |
| Flutter: `unit/app_branding`, `unit/license_activation`, `unit/license_error_mapping`, `widget/about_screen`, `widget/auth_shell`, `widget/license_activation`, `widget/license_status_widgets`, `widget/licensing_route` | **142 passed** |
| `installer/stage_payload.ps1` (via `build_release.ps1`) | `STAGING_OK` — 2,841 files, 650.7 MB, boundary OK (256 first-party files), offline install smoke OK |
| `installer/verify_payload.ps1 -StageDir D:\R5Isolation\stage\PRODUCTION -Mode PRODUCTION` | **`PAYLOAD_OK`** (exit 0) |
| `installer/build_release.ps1 -IsolationRoot D:\R5Isolation -Mode Production` | **`RELEASE_OK`**, ISCC no warning/error |

No new failures. The R6 pre-existing failures (`test_config::test_settings_loads_defaults`
and the 12 `test_settings_receipt_print_mode` auth errors) were not re-run here
because no file they cover changed in this pass.

### 6. Not verified (acceptance is the operator's Windows Sandbox run)

* The installer was **not executed** on this PC, by instruction. The new
  startup guards (`_warn_if_license_keys_unusable`,
  `_reject_staging_trust_in_production`) are covered by unit tests and compiled
  into the payload, but no installed service was started.
* No licence was issued, activated or bound on a real device; in particular the
  `prod-2026-11` activation path end-to-end was not exercised (that needs the
  License Manager and the matching private half).
* Nothing was applied to any database; no migration ran (§3).
* `license_manager` was **not** run against Firebase/Render; its new 503 paths
  are unit-tested with fake verifiers only.
* The build is unsigned; SmartScreen will still warn.
* The obsolete `SupermarketPro-Setup.exe` and the accepted `f66dd177…` build
  remain side by side in `D:\R5Isolation\build`.


## R8 — Startup-delay remediation (QW-01…QW-09 / F-01…F-13) + F-09 service account, rebuilt installer (2026-11-29)

### 1. Deliverable

| | |
|---|---|
| File | `D:\R5Isolation\build\KlickPOS-Setup.exe` |
| Size | **529,621,942 bytes** (505.1 MiB) |
| SHA-256 | **`be86c7d3c71898f9f68baac90b40c90113fff10dbb3754e24a98c8f3c59e04e9`** |
| Signed | **No** — no certificate configured (`SUPERMARKET_SIGN_PFX` unset); SmartScreen will warn |
| Version | **1.0.0** — unchanged |
| Evidence | `D:\R5Isolation\build\build_evidence.log`, line `2026-11-29 14:00:23  mode=PRODUCTION exit=0 duration_ms=31774 bytes=529621942 sha256=be86c7d3…04e9 signed=false` |

Supersedes the R7 `a601bab4…c14c10` (528,275,894 bytes). Staging:
**3,091 files / 653.9 MB**, `STAGING_OK`, boundary OK (500 first-party files),
offline install smoke OK, **241 precompiled `.pyc`**, `PAYLOAD_OK`,
`RELEASE_OK`. The Flutter release build was re-run in full (no `-SkipFlutter`).

### 2. What changed, and what was actually measured

| Item | Change | Evidence (where it was measured) |
|---|---|---|
| QW-01 / F-01 | `setup.iss` no longer renders `<delayedAutoStart>`; `<startmode>Automatic</startmode>` | rendered XML asserted by executing `render_service_xml.ps1` (`test_startup_service_hardening.py`) |
| QW-02 / F-03 | `stage_payload.ps1` runs `compileall --invalidation-mode unchecked-hash` with the shipped 3.13 interpreter; 241 `.pyc` staged and hash-verified | `import app.main`: **2268.8 → 2117.8 ms** (min of 3, installed 3.13.17 venv, warm disk) = **151 ms saved**; the field figure was 11.06 s **cold**, which was not re-measured |
| QW-03 | **Deferred, deliberately** | `-X importtime` on the same tree: 1214 modules, 2153 ms total self. `reportlab` 120.6 + `openpyxl` 191.5 + `arabic_reshaper`/`bidi` 9.0 = **≈321 ms (15 %)** would need module-level imports moved into four service modules that tests patch by name — above the gain, below the risk bar for this pass |
| QW-04 / F-05 | `app/core/acl_state.py` reads the DACL in-process (`GetNamedSecurityInfoW` + SDDL) and re-uses `acl.check_sddl`; the `icacls` pass now applies **only the objects that actually differ** | check **1.12 ms** for 5 objects (0.22 ms each, 50 runs) vs **53.6 ms** for one `apply_spec`; the launcher's `acl` phase went **100.2 → 56.8 ms** in the identity run (one genuine apply), and a start with nothing to do no longer spawns `icacls` at all |
| QW-05 / F-02 | service re-rendered and re-registered on every install, upgrade included | `setup.iss` order asserted: `grant_data_dir_acl.ps1` and `winsw install` run after `winsw uninstall`, unconditionally |
| QW-06 / F-06 | `-PgService` resolves the real service through WMI `Win32_Service WHERE ProcessId` (no localized text) and becomes a `<depend>` | renderer executed with `-PgService` → `<depend>postgresql-supermarketpro-18</depend>` |
| QW-07 / F-07 | `connect_timeout=5` in the published DSN, `pool_timeout=10`, bounded DB retry (1→2→4…15 s, ≤120 s) that logs every attempt, in a **background thread** so the socket opens first; `/health/ready` is 503 until the DB answers | `test_database_env_handoff`, `test_health` (readiness 503), launcher tests |
| QW-08 / F-05 | one `startup_phases` log event per flush; `acl_contract` outcome | identity run: 307 ms pre-uvicorn (`settings_import` 213, `acl` 57), served at 387 ms |
| QW-09 | optional, **unchecked** Startup-folder task, no `Run` key | `[Tasks] autostart` present and unchecked by default; no `Run` entry written |
| F-09 | NetworkService declared in the element names WinSW 2.12.0 parses (`<domain>` + `<user>`) | see §3 |
| F-10 | `installer/collect_diagnostics.ps1` → staged as `Collect-KlickPosDiagnostics.ps1` | read-only; prints SCM/ACL/health/log-tail facts, no localized text |
| F-11 | client wait state: 2 s retry, 180 s budget, `login-service-wait` | `login_service_wait_test.dart` + 4 existing widget suites: **33 passed** |

Two defects were found **by running under the real identity**, not by review,
and are fixed in this build:

1. **The backend re-ACLed files it does not own.** `_harden_config_acls`
   applied the whole contract on every start; as `NetworkService` it cannot
   write the DACL of `config\.env` or `logs\` (owner: Administrators), so
   every boot logged two `icacls … exit 5` warnings and `acl_contract: failed`.
   It now applies only the objects whose DACL really differs.
2. **Upgrade left LocalSystem-era files unusable.** After both upgrade ACL
   steps, `license\trial.state`, `license\hmac.key`, `backups\*.bak` and
   `data\server_id` were still `PermissionError` for `S-1-5-20` — the trial
   state could not be saved after an upgrade. `grant_data_dir_acl.ps1` now
   re-attaches inheritance (`icacls <dir> /T /C /Q /inheritance:e`) for
   `license`, `backups`, `data`, `installers` — never `config`, `logs`,
   `postgres` or the data root itself.

A third, unrelated regression was fixed on the way: the new per-phase log
lines filled the stdout pipe of the launcher test (which never drains it), so
`test_graceful_shutdown_on_ctrl_break_exits_zero` stalled for 60 s. Phases are
now one log event; the test passes in the suite (8.8 s for both files).

### 3. F-09 — the account, exercised end to end

Built and measured with throwaway backends (the same files the payload ships)
started through a **scheduled task running as `NT AUTHORITY\NetworkService`**,
against SQLite so no customer database was involved. Nothing was installed on
this PC and no service was registered.

| Check | Real result |
|---|---|
| `run_production.py --check` as `S-1-5-20` | **exit 0**, `app_env=production`, `data_dir`/`port`/`log_file` as configured |
| short serve as `S-1-5-20` | `/health/live` **200**, `/health/ready` **200**, `trial_state_ready`, `Application startup complete` |
| files the service created | `config\secrets.env` (362 B), `config\supermarket_endpoint.json`, `logs\backend.log`, `license\hmac.key`, `license\trial.state` — all owned by `NT AUTHORITY\NETWORK SERVICE` |
| every runtime path, probed read **and** append as `S-1-5-20` | `config\.env`, `config\database.env`: read OK, append **denied by contract** (read-only credentials); `secrets.env`, `supermarket_endpoint.json`, `logs\backend.log`, `logs\install_steps.log`, `data\server_id`, `license\trial.state`, `license\hmac.key`, `backups\*.bak`, `backups\manifest.json`, `installers\*`: read **and** write **OK** |
| DACL column (SDDL read in-process) | `.env`/`database.env` → `R` (FILE_GENERIC_READ); everything writable → `M`/`F` |
| install tree (`C:\Program Files\Supermarket Pro`) | `backend\app\main.py`, `backend\app\core\__pycache__\acl.cpython-313.pyc`, `app\licensing\verification_keys.json`, `SupermarketProBackend.exe`, `winsw\grant_data_dir_acl.ps1`: **read OK**, never written |
| `%TEMP%` of the identity | `C:\Windows\ServiceProfiles\NetworkService\…\Temp`: create/write/delete OK (`release_metadata.py` uses `tempfile`) |
| upgrade path, before / after the script fix | before: 7/7 protected files `PermissionError`; after: every writable file read **and** write OK, credentials still read-only |

Reverting the account change is **one line**: `#define ServiceAccountMode
"LocalSystem"` in `installer/setup.iss` (the renderer then removes the whole
`<serviceaccount>` block = WinSW's documented default, exactly what every
pre-F-09 build ran as). No path, ACL or data change is needed on the way back,
because both ACL scripts grant `S-1-5-18` Full control as well.

One path in the brief cannot be granted, on purpose: the best-effort copy of
`supermarket_endpoint.json` next to the app (`<install>\app\`) is **not
writable** by `S-1-5-20` — the install tree is read-only by contract. That
copy is best-effort by design (`run_production.py` logs
`local_endpoint_publish_failed` and keeps serving); the descriptor the client
actually reads is `<DATA_DIR>\config\supermarket_endpoint.json`, which the
identity runs wrote successfully. Exports render in memory (no file), so there
is no export directory to grant.

Documented limits: if `config\secrets.env` exists but is corrupt, the service
(read-only there by contract) exits 3 and an administrator must repair it; a
PostgreSQL data directory is never re-ACLed by either script.

### 4. Tests run

| Suite | Result |
|---|---|
| `tests/unit` (whole tree) | **4011 passed, 1647 skipped, 22 failed** in 20 m 20 s; all 22 reproduced on a clean `HEAD` worktree (FastAPI `include_context` removal in `test_trial_lan_compat`/`test_phase16_devices`, PDF-layout tests, `test_config::test_settings_loads_defaults`, supplier-debt and setup-concurrency) — **no new failure** |
| `test_startup_service_hardening`, `test_production_launcher` | **34 passed** (8.8 s) |
| `test_health`, `test_database_env_handoff`, `test_service_winsw`, `test_installer_*`, `test_customer_package_boundary`, `test_data_paths` | passed (earlier in this pass) |
| `flutter analyze --no-pub` | 3 issues, all pre-existing infos in files not touched (`sale_detail_dialog.dart`, `settings_screen.dart`) |
| Flutter widget tests (`login_service_wait`, `login_screen`, `login_button`, `boot_reconnect`, `startup_splash`) | **33 passed** |
| `stage_payload.ps1` → `verify_payload.ps1` | `STAGING_OK` + `PAYLOAD_OK` (3,091 files, 241 `.pyc`) |
| `build_release.ps1 -IsolationRoot D:\R5Isolation -Mode Production` | **`RELEASE_OK`**, 529,621,942 bytes in 104.5 s |

### 5. Not verified (acceptance is the operator's Windows Sandbox run)

* The installer was **not executed** on this PC, by instruction. No service was
  installed, so the `NetworkService` runs above used Task Scheduler, not the
  SCM, and WinSW's own start/stop cycle was not exercised with the new account.
* No real PostgreSQL was involved: the grace-period/`connect_timeout` paths were
  unit-tested and compiled into the payload, and the identity runs used SQLite.
* **No cold-boot measurement.** The bytecode saving (151 ms) was measured with
  a warm disk; the field figure it targets (11.06 s) was cold. A reboot test on
  the sandbox is the only honest confirmation of the end-to-end startup time.
* QW-03 (lazy imports) was deferred with the numbers above; nothing was changed
  for it.
* The build is unsigned; SmartScreen will still warn.
