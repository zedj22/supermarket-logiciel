# STARTUP_DELAY_REPORT — post-reboot "connection error" window

**Audit mode:** read-only. No project file, service, database, `.env`, backup or installer artefact
was modified. The only file created is this report.
**Evidence base:** this machine, boot of **2026-11-28**, production logs under
`C:\ProgramData\SupermarketPro\logs\`, Windows Event Log, `sc`/CIM service queries, and the
repository source. Read-only probes (`python -X importtime`, throwaway import env) were run under
`%TEMP%\opencode\`.

**Convention:** **[F]** = verified fact with an artefact to point at. **[H]** = hypothesis consistent
with the facts but not proven here. Every number below is either read from an artefact or labelled
*expected*.

---

## 1. Executive summary

The observed window (boot → first successful client request) is **5 m 25 s** and decomposes into five
segments, all measured:

| Segment | Duration | Share | Cause |
|---|---:|---:|---|
| Boot → service start | **3 m 57 s** | 74 % | Windows **delayed auto-start** (by design) |
| WinSW → `production_start` | **12.97 s** | 4 % | Python launcher + secrets/ACL/logging/endpoint prep |
| `production_start` → "Started server process" | **11.06 s** | 3 % | `import app.main` (no bytecode on disk) |
| Lifespan (`Started server process` → socket bound) | **0.11 s** | 0 % | not a problem |
| Socket bound → first successful client request | **62.77 s** | 20 % | client had already failed its one-shot calls; **no automatic retry** |

Conclusions:

1. **[F]** The 4-minute portion is Windows delayed auto-start, not a failure: no Service Control
   Manager error event exists for the service in the boot window, and PostgreSQL was already up
   3 m 35 s before the backend bound its socket. The PG/backend race did **not** occur here.
2. **[F]** The server side spends **24.1 s** between process start and the listening socket
   (interpreter + import graph + pre-uvicorn preparation). Lifespan itself is negligible (0.11 s).
3. **[F]** The client makes its three boot-time calls **once** (`license/status`, `auth/setup/check`,
   `auth/login-users`). If they fail, the login screen shows an error with a manual **Retry** button
   and nothing retries by itself. This is exactly the state an operator sees as "connection error",
   and it lasts until a human acts — here, 62.8 s after the socket was already open.
4. **[F]** Nothing starts the desktop client at logon (no Startup entry, no Run key, no scheduled
   task, no `{autostartup}` in the installer), so launch order versus the backend is entirely manual.
5. Ranked remediation: client auto-retry (removes the whole error window), earlier service start
   (up to ~4 min), ship Python bytecode / slim the import graph (seconds), add the PostgreSQL
   dependency and a DB `connect_timeout` (latent failure modes).

---

## 2. Timeline (2026-11-28, this machine)

| # | Time | Event | Duration from previous | Evidence |
|---|---|---|---:|---|
| 1 | 09:03:39.780 | OS kernel start (`LastBootUpTime` 09:03:39) | — | System log id **12** (Kernel-General); `Win32_OperatingSystem.LastBootUpTime` |
| 2 | 09:03:51.097 | Event log service started; "system uptime is 11 seconds" | 11.3 s | System id **6005**, **6013** |
| 3 | 09:03:55 → 09:04:01 | PostgreSQL 18 starts → *"Serveur lancé et acceptant les connexions"* | 6 s | Application log provider `PostgreSQL`; `C:\Program Files\PostgreSQL\18\data\postmaster.pid` LastWriteTime **09:04:01** |
| 4 | 09:06:03 | First evidence of an interactive session (Brave starts) | 2 m 2 s | Application log provider `brave` |
| 5 | 09:07:10 | WinSW wrapper process `SupermarketProBackend.exe` created | 1 m 7 s | `Win32_Process.CreationDate` |
| 6 | 09:07:36.739 | WinSW "Starting WinSW in service mode" | **26.7 s** (see F-11) | `SupermarketProBackend.wrapper.log:352` |
| 7 | 09:07:37.523 / 09:07:37.785 | `python.exe` launched / "Started process 9824" | 0.78 s | `wrapper.log:353-354`; Application log id 0 at 09:07:37 |
| 8 | 09:07:38 | venv launcher spawns the real interpreter (child PID 3268) | ≈0.2 s | `Win32_Process` (parent 9824); reproduced by probe (F-12) |
| 9 | 09:07:50.756 | `production_start` — pre-uvicorn phase finished | **12.97 s** | `backend.log` |
| 10 | 09:08:01.812 | uvicorn `Started server process [3268]` (after `import app.main`) | **11.06 s** | `backend.log` |
| 11 | 09:08:01.911 | `trial_state_ready` (lifespan) | 0.10 s | `backend.log` |
| 12 | 09:08:01.918 | `Uvicorn running on http://127.0.0.1:8000` → **socket bound** | **0.11 s** | `backend.log` |
| 13 | 09:08:00 / 09:08:04-06 | Security Center service started; Defender status reported ON | (overlap) | Application log provider `SecurityCenter` |
| 14 | **09:09:04.689** | **First successful client request:** `GET /api/v1/auth/login-users` 200, **603.3 ms** | **62.77 s** | `backend.log` |
| 15 | 09:09:14.362 | `GET /api/v1/health` 200, 2.7 ms | 9.7 s | `backend.log` |
| 16 | 09:09:47.240 | `POST /api/v1/auth/login` 200 (credentials typed), then `dashboard` 439.92 ms | 42.6 s | `backend.log` |

**Total 09:03:39 → 09:09:04 = 5 m 25 s.**

Notable absences in `backend.log` for this boot **[F]**: there is **no** `GET /api/v1/license/status`
and **no** `GET /api/v1/auth/setup/check` anywhere before the `login-users` line. Both are issued
unconditionally at client start (§5). A request that reaches the application is always logged
(successes and 4xx/5xx alike, e.g. the 409 of 2026-11-14 11:00:19). Therefore those two calls must
have been attempted **before 09:08:01.918**, i.e. while nothing was listening, and failed at the
connection layer.

### Segment notes

* **Boot → service start (237 s).** `sc qc SupermarketProBackend` reports
  `START_TYPE : 2 AUTO_START (DELAYED)`; the template sets `<delayedAutoStart>true</delayedAutoStart>`
  (`new_app/backend/winsw/SupermarketProBackend.xml:48-49`). Windows starts delayed-automatic
  services only after the rest of the automatic services have started, plus a fixed delay.
  No `7000`/`7023`/`7031`/`7036` Service Control Manager event for this service exists between
  09:03 and 09:15 → **one single successful start, no restart loop** **[F]**.
* **WinSW → `production_start` (12.97 s).** Everything before uvicorn: environment/secrets,
  `Settings` import, `acl.harden_data_dir` (`run_production.py:570` → `acl.py:315-347`),
  `setup_logging` (`run_production.py:572`), `_publish_local_endpoint` (`run_production.py:577`,
  one more `icacls` with `timeout=15` at `run_production.py:347-351`), `production_start` log
  (`run_production.py:585-597`), port probe (`run_production.py:602`).
* **`production_start` → `Started server process` (11.06 s).** `uvicorn.run` (`run_production.py:647`)
  loads the config, which imports `app.main`; uvicorn logs "Started server process" **only after**
  that import (`uvicorn/server.py:92-103`). So this 11.06 s is the production cold import.
* **Lifespan (0.11 s).** `app/main.py:110-148`: `setup_logging`, `ensure_data_dirs`,
  `legacy_data_locations`, `start_trial`, two license warnings, `start_discovery` (off by default).
  No database access → lifespan cannot be slowed by PostgreSQL.
* **Socket bound → first success (62.77 s).** No request is logged in this interval. The first one
  is the login screen's user-list call, i.e. the button the operator presses (§5).

---

## 3. Findings

Severity = impact on the reported symptom. Type = nature of the defect.

| ID | Sev | Type | Finding | Evidence (file:line / artefact) | Cost | Fix |
|---|---|---|---|---|---:|---|
| **F-01** | High | Design | Backend service is **delayed auto-start**; it therefore cannot be reachable for the first ~4 minutes of a boot. | `winsw/SupermarketProBackend.xml:48-49`; `sc qc` → `START_TYPE 2 AUTO_START (DELAYED)`; boot 09:03:39 → service 09:07:36 | **237 s measured** | Start as plain *Automatic* (backend needs no DB before first request), or accept the delay and make the client wait (QW-01/QW-08). Gain of the earlier start is *expected*, not measured. |
| **F-02** | High | Code | **No automatic retry anywhere before login.** `login-users` is fetched once in `initState`; on failure the screen shows `network_error_retry` + a Retry button. `auth/setup/check` and `license/status` are also one-shot. The code itself documents that the backend may come up after the app booted — and that Retry is "the only reconnect affordance it can reach". | `login_screen.dart:41-45`, `:46-68`, `:76-96` (comment at `:82-85`), `:98-101`, `:247-248`; `auth_provider.dart:63`, `:90-109`; `main.dart:108`. Grep finds no `Timer`/`Future.delayed` in `login_screen.dart`. | **Unbounded** — 62.77 s observed here | Background retry with backoff while the error is shown (poll `/health`, or re-issue `login-users`); auto-recover without operator action. |
| **F-03** | High | Packaging | **No first-party bytecode ever exists.** The service runs with `PYTHONDONTWRITEBYTECODE=1` and the payload is staged with `robocopy /XD '__pycache__' /XF '*.pyc' '*.pyo'`, so every start recompiles 198 files / 52 480 lines / 2.27 MB. | `SupermarketProBackend.xml:43`; `installer/stage_payload.ps1:104`; staged tree `D:\R5Isolation\stage\PRODUCTION\backend\app\__pycache__` = absent (29 `__pycache__` dirs in the stage are all under `backend\python`) | import `app.main`: **3.9–4.0 s** without pyc vs **2.3–2.4 s** with pyc (dev venv, 3 runs each); full compile+write 12.6 s; field import window **11.06 s** | Ship `.pyc` (or drop the env var and let the service write bytecode — requires a writable `__pycache__` under Program Files). *Measured in dev, expected in production.* |
| **F-04** | Medium | Code | **Heavy import-time graph.** Routers pull `app/services/print.py` → reportlab + `price_labels` + `arabic_reshaper`/`bidi`, and `api/v1/exports.py` → openpyxl; `CryptContext` (passlib/argon2) and jose are constructed at import. | `app/api/v1/print.py:34`; `app/services/print.py` (module level); `app/printing/render.py:107,176`, `price_labels.py:661`; `app/api/v1/exports.py:24`; `app/core/security.py:22-23,40-48` | `-X importtime`: **1 218 modules, Σ self ≈ 1 864 ms**; top self: `fastapi.openapi.models` 87 ms, `openpyxl.packaging.manifest` 75 ms, `app.api.v1.hardware` 59 ms, `app.schemas.common` 45 ms, `app.api.v1.products` 41 ms, `reportlab.platypus.paragraph` 25 ms | Lazy-import print/export/licensing stacks behind function calls. Only ~200 ms of the 1.86 s is attributable to those named modules — total gain *unmeasured*. |
| **F-05** | Medium | Code | **12.97 s of pre-uvicorn work** in the service process before uvicorn is even invoked: secrets, `Settings`, ACL hardening, structlog setup, endpoint publish, port probe — all uninstrumented, so no internal breakdown exists. | `run_production.py:570`, `:572`, `:577`, `:585`, `:602`, `:647` | **12.97 s measured**; of which `icacls` ≈ 13 spawns × 9–16 ms ≈ **0.2 s** (4 credential/admin files + `logs` dir + 7 log files + endpoint grant; `acl.py:146-158`, `:219-227`, `:315-347`) | Add per-phase timing logs around `run_production.py:428-647` (needs a code change) to split interpreter vs imports vs I/O; defer endpoint publish/ACL verify after bind if safe. |
| **F-06** | Medium | Config (latent) | **No PostgreSQL dependency is actually installed**, although the service template claims the installer injects one. `ProductionServiceRegister` calls `render_service_xml.ps1` with only `-OutFile/-InstallDir/-DataDir`. Consequence: backend and PG start independently; DB-backed endpoints (`/health`, `setup/check`, `login-users`) can block. | `installer/setup.iss:513-517` (no `-PgService`) vs claim in `SupermarketProBackend.xml:96-104`; `sc qc` → `DEPENDENCIES:` empty | **0 s today** — PG was ready at 09:04:01, 3 m 35 s before the socket | Pass the provisioned service name as `-PgService` (as `BUILD_RELEASE_REPORT.md:151` already describes). *Expected* benefit: removes a failure mode, not a measured delay. |
| **F-07** | Medium | Config (latent) | **DB connections have no timeout.** `pool_pre_ping=True` but no `connect_timeout`/`timeout` in the DSN; the auth endpoints are sync `def` (threadpool) so a stalled connect occupies a worker and the client waits up to its own 30 s. | `app/db/engine.py:51-61`, `:71-81`; `app/api/v1/auth.py:83`, `:91`; `app/api/v1/health.py:48-56`; DSN written at `installer/setup.iss:348` | unbounded (client side capped at 30 s by `constants.dart:13`) | Add `connect_timeout=5` (and a pool timeout) to the published `DATABASE_URL`. *Expected.* |
| **F-08** | Medium | Design | **The desktop client is never started automatically.** The installer creates only Desktop and Start-menu shortcuts; there is no `{autostartup}`, no `[Registry]` Run entry. Verified on this machine: both Startup folders empty, `HKCU`/`HKLM\...\Run` contain no POS entry, no matching scheduled task. | `installer/setup.iss:93-95` (only `[Icons]`), no `[Registry]` section; machine inspection 2026-11-28 | contributes to F-02 (launch order is human-controlled) | Ship a logon shortcut (or a scheduled task at logon) **and** a wait-for-backend state (QW-01/QW-08). *Expected.* |
| **F-09** | Low | Consistency | The service template asks for `NT AUTHORITY\NetworkService`, but the registered service runs as **LocalSystem**. Not a delay cause; it makes the `NetworkService` ACL contract (`grant_data_dir_acl.ps1`, `acl.py`) partly moot. | `SupermarketProBackend.xml:91-94` vs `sc qc` / `Win32_Service.StartName` = `LocalSystem` | 0 | Reconcile template, WinSW version and `grant_data_dir_acl.ps1`; verify with `sc qc` after re-registration. Cause of the mismatch *not* established. |
| **F-10** | Low | Environment | This host is a cold-boot worst case: **SysMain (Prefetch) Disabled**, **Defender real-time protection ON** (exclusions not readable without elevation), **Fast Startup enabled**, and heavy co-tenants starting in the same window (MariaDB 12.3 with a 1970 MB buffer pool, PostgreSQL 18, Docker, Brave, Seagull services). | `Get-Service SysMain` = Stopped/Disabled; `Get-MpComputerStatus` RealTimeProtection=True; `HiberbootEnabled=1`, `powercfg /a` lists Fast Startup; Application log 09:03:55–09:06:34 | plausibly inflates F-03/F-04/F-05 (**[H]**) | Measure before acting: repeat the import probe on an idle machine and compare; consider a Defender exclusion for `C:\Program Files\Supermarket Pro\backend` (*expected*). |
| **F-11** | Low | Unexplained | The WinSW wrapper process was created at **09:07:10** but its first log line is **09:07:36.739** — 26.7 s inside SCM/WinSW before anything is logged. | `Win32_Process.CreationDate` vs `wrapper.log:352` | 26.7 s (inside F-01's 237 s) | Capture with `Get-WinEvent` id **7036** (service state) and WinSW `DEBUG` logging; see §6. |
| **F-12** | Info | Observed | `.venv\Scripts\python.exe` (CPython 3.13.17 venv) **spawns a child interpreter** immediately; the child is the process that actually runs `run_production.py` (PID 9824 → 3268). Reproduced by probe. | `Win32_Process` parent/child; probe 2026-11-28 10:09 | ≈0.2 s | none needed; explains the PID change between `wrapper.log` and `backend.log`. |
| **F-13** | Info | Consistency | The pre-login splash is **bounded** by code: `AuthStatus.checking` (at most one 30 s HTTP call) **or** the 1600 ms brand sequence. A literal five-minute splash is therefore impossible; the five minutes must be the login screen's error state (§5). | `app_router.dart:104-106`; `splash_screen.dart:28` (`kSplashSequenceDuration` = 1600 ms); `constants.dart:13` (`apiTimeout` = 30 s) | — | — |

---

## 4. Quick wins

| ID | Action | Expected gain | Measured or expected? | Anchoring evidence |
|---|---|---|---|---|
| **QW-01** | **Client: retry automatically** while the login screen shows a connection error (re-issue `login-users` with backoff, or poll `/health` until 200, then refresh). | Removes the entire human-wait segment: **62.77 s observed here, unbounded in general** | *Expected* (needs a code change; no measurement possible read-only) | `login_screen.dart:41-45`, `:76-96`, `:247-248`; `auth_provider.dart:90-109` |
| **QW-02** | **Ship first-party `__pycache__`** (or drop `PYTHONDONTWRITEBYTECODE`) | `import app.main` **3.9–4.0 s → 2.3–2.4 s** (≈1.5–1.7 s) | **Measured** in dev venv (Python 3.10.11); production 3.13.17 figure *expected* | probe runs; `stage_payload.ps1:104`; `SupermarketProBackend.xml:43` |
| **QW-03** | **Lazy-import** the print/export stacks (reportlab, openpyxl, arabic_reshaper) so they load on first use | ~200 ms of the 1.86 s Σ-self is directly attributable to the named third-party/app modules; total gain *unmeasured* | **Partially measured** (`-X importtime`) | `app/api/v1/print.py:34`, `app/api/v1/exports.py:24`, `app/core/security.py:40-48` |
| **QW-04** | **ACL: verify before apply** (skip `icacls` when the SDDL already matches) | ≈13 spawns × 9–16 ms ≈ **0.2 s** | **Measured** (warm); cold-boot cost *expected* to be higher | `acl.py:146-158`, `:208-232`, `:315-347`; `run_production.py:347-351` |
| **QW-05** | **Start the service as plain Automatic** (or earlier trigger) instead of delayed | up to **237 s → ≈20–60 s** (PG was ready 22 s after boot) | *Expected* — the actual non-delayed start time was not measured | `SupermarketProBackend.xml:48-49`; `postmaster.pid` 09:04:01 |
| **QW-06** | **Pass `-PgService`** so `<depend>` is rendered | removes the PG/backend ordering hazard | *Expected* (latent; 0 s today) | `setup.iss:513-517`; `SupermarketProBackend.xml:96-104` |
| **QW-07** | **Add `connect_timeout`** to the published `DATABASE_URL` | bounds DB waits to seconds instead of indefinitely | *Expected* | `setup.iss:348`; `engine.py:51-61` |
| **QW-08** | **Client autostart at logon + wait-for-backend state** (splash that waits for `/health` instead of failing into the login error) | makes ordering deterministic; complements QW-01 | *Expected* | `setup.iss:93-95`; empty Startup folders/Run keys (verified) |
| **QW-09** | **Defender exclusion** for `C:\Program Files\Supermarket Pro\backend` | reduces cold import/scanning cost | *Expected* (exclusions require elevation to read; no scan telemetry) | F-10; `Get-MpComputerStatus` |

---

## 5. Client behaviour while the backend is not ready

Boot path, with the exact gates:

1. **Launch** — `main.dart:35-70`: `SharedPreferences` → `initialBaseUrl()` → `ApiClient` → providers →
   `runApp`. Base URL resolution (`device_identity.dart:238-244`): remembered paired URL first,
   else the launcher-published endpoint (`supermarket_endpoint.json` next to the exe, then
   `<ProgramData>\SupermarketPro\config\`), else `http://localhost:8000`
   (`constants.dart:19`). Timeouts: `connectTimeout`/`receiveTimeout` = **30 s** (`constants.dart:13`,
   `api_client.dart:194-195`).
2. **Bootstrap** — `lanConnectionProvider.bootstrap()` returns immediately for a single-PC/server
   install (a server does not pair with itself). A paired client instead probes with 750 ms × 3 and
   a UDP sweep (`constants.dart:22-23`).
3. **Auth init (one shot)** — `auth_provider.dart:63 → 90-109`: `clearAll()` then a single
   `GET /api/v1/auth/setup/check`. Failure ⇒ `AuthStatus.unauthenticated` (`:99-102`). **No retry.**
4. **License snapshot (one shot)** — `main.dart:108` reads `licenseIngestorProvider`
   (`GET /api/v1/license/status`). A null snapshot simply leaves the licensing park inactive
   (`app_router.dart:133-145`), so it never blocks login.
5. **Router gates** — `app_router.dart:104-118`:
   * while `AuthStatus.checking` **or** the splash gate is closed ⇒ everything resolves to `/splash`;
     the gate closes after `kSplashSequenceDuration = 1600 ms` (`splash_screen.dart:28`).
     Worst case ≈ 30 s (timeout) + 1.6 s; a refused loopback connection fails in milliseconds, so in
     practice ≈ **1.6–2 s**.
   * `networkConfiguredProvider` false ⇒ forced `/setup-network` (`:113-118`,
     `device_identity.dart:132-147`). On this machine `main.dart:57-59` auto-sets server mode from the
     published endpoint, so this gate does not fire.
   * expired trial **with** a snapshot ⇒ `/licensing` (`:133-145`); without a snapshot (backend down)
     it does not fire.
6. **Login screen (the dead end)** — `login_screen.dart:41-45` → `_loadUsers()` once →
   `GET /api/v1/auth/login-users`. On failure `_usersError = network_error_retry`
   ("Erreur réseau, veuillez réessayer") and the Retry button appears (`:98-101`, `:240-249`).
   **There is no timer and no automatic re-poll** (grep over `login_screen.dart` finds none).
   Retry (`:76-96`) re-acquires the server, re-resolves the endpoint for unpaired installs — the
   comment at `:82-85` states the exact scenario we are auditing: *"the backend may have been
   started after this app booted, in which case the boot-time base URL still points at a dead
   address"* — then re-issues the request.
7. **Heartbeat/backoff exists only post-login** — `heartbeatInterval` 10 s, threshold 2, backoff cap
   30 s (`constants.dart:24-26`) live in the authenticated shell (`connection_provider.dart`),
   together with `ReconnectDialog`. None of it runs on the pre-login screens.

**Reading of the field symptom.** The backend was open for business at **09:08:01.918**, yet no
request arrived for another 62.77 s, and the two boot-time one-shots never appear in the log at all
(§2). Combined with the code above this yields:

* **[F]** The client had already run and failed its boot-time calls before the socket was bound, so it
  was sitting on `/login` in the `network_error_retry` state well before 09:08:01.
* **[F]** The first successful request at 09:09:04.689 was `login-users` (603.3 ms — the first DB
  connection of the process), i.e. the Retry action; the operator then typed credentials at 09:09:47.
* **[H]** The reported "≈5 minutes of connection error" is this **unbounded login-screen error state**
  (from client launch until the operator pressed Retry / relaunched), not a five-minute splash —
  a five-minute splash contradicts `app_router.dart:104-106` + `splash_screen.dart:28` (F-13).
* **[H]** A secondary mechanism the Retry path explicitly handles is a stale boot-time base URL
  (`login_screen.dart:82-90`): the endpoint file was rewritten at 09:07:50, after the client booted.
  Whether that mattered here depends on whether the URL actually changed — not verifiable without
  client-side logs (§7).

First-call costs once the backend was up **[F]**: `login-users` 603.3 ms, `health` 2.7 ms,
`dashboard` 439.92 ms, `products` 48.3 ms (compare 2026-11-14: `license/status` 888 ms,
`products` 1485 ms). The ~0.5 s first-call cost is the lazy SQLAlchemy engine creating and
connecting (`engine.py:71-81`) plus a cold query plan — consistent with the "first screens are slow"
observation, and unrelated to the five-minute window.

---

## 6. Measurement plan (read-only; numeric codes, no writes)

Run in an elevated shell where noted. Nothing here modifies the project, the database or a service.

**A. Timeline reconstruction after any future boot**

1. Boot instant: `Get-CimInstance Win32_OperatingSystem | % LastBootUpTime`
   (equivalent event ids: **12** Kernel-General, **6005** EventLog start, **6013** uptime seconds).
2. Service start/failure: `Get-WinEvent -FilterHashtable @{LogName='System'; Id=7000,7009,7023,7031,7034,7036,7040,7045} -StartTime …`
   — **7000** = start failed, **7036** = state change, **7045** = new service installed.
   Exit codes for `sc`: **0** = exists, **1060** = no such service (locale-proof, as used at
   `setup.iss:545-554`).
3. Service configuration: `sc qc SupermarketProBackend` (look for `START_TYPE`, `DEPENDENCIES`,
   `SERVICE_START_NAME`) and `sc queryex SupermarketProBackend` (PID, exit code **1060** if absent).
4. PostgreSQL start instant: LastWriteTime of `postmaster.pid` in the data directory shown by
   `sc qc postgresql-x64-18` (`-D` argument).
5. Backend phases: tail `C:\ProgramData\SupermarketPro\logs\SupermarketProBackend.wrapper.log`
   (WinSW: process creation, `Started process <pid>`), `…out.log`/`…err.log`, and
   `backend.log` (`production_start`, `Started server process`, `Uvicorn running on`,
   `request_completed` with `duration_ms`).
6. Client start instant (needs elevation + SysMain): `Get-ChildItem C:\Windows\Prefetch -Filter *SUPERMARKET*`
   (LastWriteTime ≈ last run); fallback `Get-WinEvent -LogName Security -Id 4624` (logon type 2/10)
   to bracket the session; `Amcache.hve` as last resort.
7. When the port opens: `Get-NetTCPConnection -LocalPort 8000 -State Listen | % OwningProcess`
   polled once per second during a boot (read-only), or compare with `backend.log` step 5.
8. Boot performance (elevation required): `Get-WinEvent -LogName 'Microsoft-Windows-Diagnostics-Performance/Operational' -Id 100,101,102,103`
   — **100** = boot performance, **101/102/103** = slow service start / shutdown / session.
   Without elevation this log returns *unauthorized* (confirmed during this audit).

**B. Startup-cost attribution (repeatable, still read-only)**

9. Import cost in the **production** venv (this is the number the report could not produce):
   `& "C:\Program Files\Supermarket Pro\backend\.venv\Scripts\python.exe" -X importtime -c "import app.main"`
   with `DATA_DIR` pointed at a throwaway directory, `PYTHONDONTWRITEBYTECODE=1` to mirror the
   service; repeat with bytecode enabled by removing the variable. Do **not** run it against the
   real `DATA_DIR` if it would create files there.
10. Cold vs warm: repeat step 9 immediately after boot and again 10 minutes later; the delta isolates
    Defender/disk effects (F-10).
11. ACL cost: time `icacls "<DATA_DIR>\logs"` and each config file (measured here at 9–16 ms warm).
12. Non-delayed-start experiment (*expected* gain for QW-05): on a test machine only, set the start
    type to Automatic without delay (`sc config … start= auto`), reboot, and re-run steps 1–5. This is
    the only way to replace the *expected* figure with a measured one.

**C. Client-side (requires a code change — out of scope for this read-only audit)**

13. Add a single structured log line for: process start, `initialBaseUrl()` result, each of the three
    boot-time calls (attempt, error class, elapsed), and each Retry. Without it, client launch time
    and the exact screen shown during the window remain unmeasurable (§7).
14. Alternatively capture with a local proxy/`netsh trace` session on port 8000 to timestamp refused
    vs accepted connections from the client PID.

---

## 7. What could not be verified

1. **The client's actual launch time and the exact screen shown for those minutes.** The app writes
   no log file (no file-logger in `new_app/lib`), it was not running when inspected, Prefetch is
   disabled (SysMain Stopped), and the Security log returned no 4624 events for the window. The
   reading in §5 is an inference from the *absence* of two log lines plus the code, not a client-side
   observation.
2. **Whether the boot-time base URL had actually changed** (stale-endpoint mechanism vs plain
   connection-refused). Requires client logs or a packet capture.
3. **Production import cost.** All import measurements were made in the development venv
   (Python **3.10.11**, extra dev dependencies such as pytest/mypy/pymupdf). Production is
   **3.13.17** with the locked wheelhouse; only the *field* window of 11.06 s reflects it. The
   per-module split for production is therefore **not measured** (step 9 above would produce it).
4. **The internal split of the 12.97 s pre-uvicorn phase.** There are no phase timestamps inside
   `run_production.py`; only the endpoint (`production_start`) is logged.
5. **The 26.7 s between wrapper process creation (09:07:10) and WinSW's first log line
   (09:07:36.739)** (F-11). No artefact explains it; CPU/disk contention during boot is a
   hypothesis.
6. **Defender's contribution.** Real-time protection is on, but exclusions require elevation to read
   and no scan telemetry was collected; F-10's link to F-03/F-04/F-05 is a hypothesis only.
7. **Whether a non-delayed service start would really start ~4 minutes earlier** (QW-05) — needs the
   controlled experiment in step 12.
8. **Whether PostgreSQL ever starts *after* the backend on another machine** (the F-06 hazard was
   latent here: PG ready at 09:04:01).
9. **Why the registered service runs as LocalSystem despite the template's NetworkService**
   (F-09); the cause was not traced through the WinSW version in use.
10. **Boot-performance diagnostics** (`Diagnostics-Performance/Operational`) and Defender exclusions —
    both returned *access denied* without elevation.
11. **Anything requiring the database**: no query was executed against PostgreSQL during this audit,
    so server-side timings beyond the HTTP layer (connection establishment, query plans) are unknown.
