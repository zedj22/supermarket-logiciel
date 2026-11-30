# WinSW service integration — Supermarket Pro backend (R2)

**Status: prepared, NOT installed.** R2 ships the configuration and the
least-privilege ACL script only. Registering the service is an installer
phase action (or a deliberate operator action); nothing in this
repository runs `winsw install`, `sc create` or `grant_data_dir_acl.ps1`
automatically.

| File | Purpose |
|---|---|
| `SupermarketProBackend.xml` | WinSW v2/v3 service definition (absolute paths, automatic start, restart policy, graceful stop, stdout/stderr redirection, service account) |
| `grant_data_dir_acl.ps1` | One-shot least-privilege ACLs: Modify on the ProgramData data root only, read+execute on the install tree |
| `README.md` | This runbook |

---

## 1. What the service runs

```
C:\Program Files\Supermarket Pro\backend\
    .venv\Scripts\python.exe      <- <executable> (replace with the frozen
                                      runtime when packaging lands)
    run_production.py             <- production launcher (R2)
    app\...                       read-only code

C:\ProgramData\SupermarketPro\    <- DATA_DIR (all writes)
    config\.env                   installer-generated settings
    config\secrets.env            per-install APP/JWT secrets (R2)
    logs\backend.log              structured application log (R2, rotating)
    logs\SupermarketProBackend.*  WinSW stdout/stderr capture (rolling)
    license\ data\ backups\       as defined by docs/R1_DATA_PATHS.md
```

`run_production.py`:

* requires `DATA_DIR` (set below) and the production `.env`;
* `chdir`s to the backend root, forces `APP_ENV=production`;
* provisions/loads `config\secrets.env` **before** settings are built;
* serves `app.main:app` with `reload=False`, `workers=1`, host/port from
  the configured `.env`;
* exits `0` on a clean stop, non-zero on failure (WinSW restart policy
  only fires for non-zero exits).

Development is unaffected: keep using
`python -m uvicorn app.main:app --reload` from `new_app\backend`.

## 2. Prerequisites

1. Backend installed under `C:\Program Files\Supermarket Pro\backend`
   (paths in the XML are absolute and must match).
2. `C:\ProgramData\SupermarketPro\config\.env` present, with a valid
   `DATABASE_URL`. Secrets are generated on first start into
   `config\secrets.env` — no manual step.
3. WinSW v2 or v3 (`winsw.exe` / `WinSW.exe`), downloaded from
   <https://github.com/winsw/winsw/releases> — **not** bundled in R2.

## 3. Register the service (operator / installer action)

```powershell
# 1) Least-privilege ACLs — once, before first start.
powershell -ExecutionPolicy Bypass -File .\grant_data_dir_acl.ps1

# 2) Rename the wrapper so it matches the <id> in the XML.
Copy-Item .\winsw-x64.exe .\SupermarketProBackend.exe

# 3) Register (does NOT start the service).
.\SupermarketProBackend.exe install .\SupermarketProBackend.xml

# 4) Start and verify.
.\SupermarketProBackend.exe start
.\SupermarketProBackend.exe status
Invoke-RestMethod http://127.0.0.1:8000/api/v1/health/live
```

Uninstall (never deletes data):

```powershell
.\SupermarketProBackend.exe stop
.\SupermarketProBackend.exe uninstall
```

## 4. Service account

The XML declares **`NT AUTHORITY\NetworkService`** in the element names
WinSW 2.12.0 actually parses (`<domain>` + `<user>`; `<username>` is a v3
element). Every earlier build *said* NetworkService but ran as
`LocalSystem` — the `<username>` block was silently ignored, `sc qc`
reported `SERVICE_START_NAME : LocalSystem`, and the ACL contract was never
exercised end to end under `S-1-5-20`.

**One switch decides it** — `render_service_xml.ps1 -ServiceAccount`, which
`setup.iss` fills from `{#ServiceAccountMode}`:

| Value | Rendered XML |
|---|---|
| `NetworkService` (shipped) | `<serviceaccount><domain>NT AUTHORITY</domain><user>NetworkService</user></serviceaccount>` |
| `LocalSystem` (fallback) | the whole block is removed — WinSW's documented default, i.e. exactly what every pre-F-09 build ran as |

Reverting is one line in `installer/setup.iss` plus a rebuild: no path, ACL
or data changes, because `grant_data_dir_acl.ps1` and `app/core/acl.py`
grant **SYSTEM** (`S-1-5-18`) Full control as well as NetworkService
Modify. No `<password>` (built-in accounts have none) and no
`<allowservicelogon>` (NetworkService already holds
`SeServiceLogonRight`; adding it would perform an LSA write at install).

`grant_data_dir_acl.ps1` gives the service account (NetworkService SID
`S-1-5-20`; LocalSystem has Full control by virtue of `S-1-5-18`):

| Location | Permission | Why |
|---|---|---|
| `C:\ProgramData\SupermarketPro` (+ children) | **Modify**, inherited | write `.env`-adjacent state, license, server id, backups, logs; inherited ACEs are first stripped so ordinary users cannot read `config\secrets.env` |
| `C:\Program Files\Supermarket Pro` (+ children) | **ReadAndExecute** only | import the code; **never** write — the install tree stays read-only |
| everything else | unchanged | no broad grants |

### 4.1 What was actually exercised under `S-1-5-20` (2026-11-29)

Not a unit test: a throwaway backend (the same files the payload ships) was
started through a scheduled task running as `NT AUTHORITY\NetworkService`
after `grant_data_dir_acl.ps1` + `python -m app.core.acl`, against SQLite so
no customer database was touched.

| Check | Result |
|---|---|
| `run_production.py --check` | exit 0, `app_env=production`, correct `data_dir` / `port` / `log_file` |
| short serve | `/health/live` **200**, `/health/ready` **200** |
| files the service created | `config\secrets.env`, `config\supermarket_endpoint.json`, `logs\backend.log`, `license\hmac.key`, `license\trial.state` — owner `NT AUTHORITY\NETWORK SERVICE` |
| pre-uvicorn timing | `startup_phases` 307 ms (`settings_import` 213, `acl` 57), socket served at 387 ms |
| install tree | `app\main.py`, `__pycache__\*.pyc`, `verification_keys.json`, the wrapper exe: **read OK**, never written |
| `%TEMP%` | `C:\Windows\ServiceProfiles\NetworkService\…\Temp`: create/write/delete OK |

Every runtime path was probed read **and** append as `S-1-5-20`:
`config\.env` and `config\database.env` are **read-only by contract** (append
denied on purpose); `secrets.env`, `supermarket_endpoint.json`, `logs\*`,
`data\server_id`, `license\*`, `backups\*` are read+write; a full export run
renders in memory, and `app/licensing/release_metadata.py` uses `%TEMP%`,
which works.

**Upgrade repair (measured).** Files written by an earlier install that ran
as `LocalSystem` can carry a *protected* DACL (the pre-R5 installer ran
`icacls <data root> /inheritance:r /T`), and a new inheritable grant on the
parent does not reach them. Before the fix, after both upgrade ACL steps,
`license\trial.state`, `license\hmac.key`, `backups\*.bak` and
`data\server_id` were still `PermissionError` for `S-1-5-20` — the trial
state could not be saved after an upgrade. `grant_data_dir_acl.ps1` now
re-runs `icacls <dir> /T /C /Q /inheritance:e` for `license`, `backups`,
`data` and `installers` (never `config`, `logs`, `postgres` or the data root
itself: those are owned by `app.core.acl` / PostgreSQL). After that pass the
same probe returns read+write **OK** on every writable file, and the
credentials stay read-only.

Known, deliberate limits: if `config\secrets.env` exists but is *corrupt*, the
service (read-only on that file by contract) exits 3 and the file must be
repaired as an administrator; and a PostgreSQL data directory is never
re-ACLed by either script.

An operator who prefers a dedicated account can add
`<serviceaccount><domain>.\</domain><user>SMPBackendSvc</user><password>…</password></serviceaccount>`
(v2 element names) and pass the same name to `-Account` in the ACL script.
The password for such an account belongs in the installer's secret store,
never in this XML.

## 5. Logging

| Stream | Destination | Rotation |
|---|---|---|
| Application (structlog, JSON) | `C:\ProgramData\SupermarketPro\logs\backend.log` | size-based, `LOG_MAX_BYTES` (5 MiB) × `LOG_BACKUP_COUNT` (10) retained — `app/core/logging.py` |
| Raw process stdout/stderr | `C:\ProgramData\SupermarketPro\logs\SupermarketProBackend.out.log` / `.err.log` | WinSW `roll-by-size`, 20 MiB, 10 files kept |

Both live under `DATA_DIR\logs`; nothing is written into Program Files.

## 6. Restart / failure policy

* `startmode=Automatic`, **no** `delayedAutoStart` → the SCM starts the
  service as soon as normal automatic services are launched. Delayed start
  was measured at **3 m 57 s** from boot to service start on a real PC
  (STARTUP_DELAY_REPORT.md F-01); the PostgreSQL ordering is expressed with
  a real `<depend>` (rendered by `render_service_xml.ps1 -PgService`) and
the launcher's bounded DB retry instead.
* `onfailure`: restart after 10 s, then 30 s, then indefinitely;
  `resetfailure=1 hour` clears the counter after a stable hour.
* Stop: WinSW sends Ctrl+C, waits `stoptimeout=30 sec` for a graceful
  exit (application lifespan shutdown), then terminates. A clean stop
  exits `0`, so it never triggers the restart policy.

## 7. Known limitations (R2)

* The service is **not** installed, and this directory contains no
  WinSW binary.
* The `<depend>` element is not in the template: the installer renders it
  with the PostgreSQL service name it actually resolved
  (`ProductionServiceRegister` → `render_service_xml.ps1 -PgService`).
* The `<executable>` points at the development venv layout; the
  packaging phase replaces it with the frozen/embedded runtime.
* Migrations and the RBAC seed remain manual pre-start steps — R2 never
  runs Alembic automatically.
* Verified by unit tests against the XML schema
  (`tests/unit/test_service_winsw.py`); an end-to-end `winsw install` on
  a real Windows service host is still a manual QA step.
