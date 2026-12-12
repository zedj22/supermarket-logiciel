# Automatic PostgreSQL recovery — manual test on a development PC

Everything here uses a **throwaway lab instance**. Your real service
(`postgresql-x64-18`), the production backend on **8000**, your databases,
`.env` files and backups are never touched, and the dev backend never runs
elevated.

| Component | Port | Identity |
|---|---|---|
| Production backend (installed) | 8000 | Windows service |
| Development backend | 8010 | your user, unelevated |
| Lab PostgreSQL | 55432 | `klickpos-lab-pg` service |

Lab service name: `klickpos-lab-pg`. Lab data: `%TEMP%\klickpos_recovery_lab\`.
Anything else is out of scope for the helper script, which refuses to act.

---

## 0. Before you start

```powershell
# repo root
cd D:\prjts\supermarket_logiciel 2

# confirm the lab constants once
Select-String -Path tools\dev_recovery_lab.ps1 -Pattern "klickpos-lab-pg","55432"
```

Do **not** continue if you see a different service name or port there.

---

## 1. Create the lab (elevated, you run it)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass `
  -File tools\dev_recovery_lab.ps1 -Action Setup
```

The script:

1. refuses to run unless elevated, and unless the service is `klickpos-lab-pg`
   on port `55432` under `%TEMP%\klickpos_recovery_lab`;
2. `initdb` into that folder (trust auth, `127.0.0.1`, port 55432);
3. registers `klickpos-lab-pg` running as **LocalSystem** (acceptable for a
   lab only) using `pg_ctl.exe runservice`;
4. grants exactly one ACE, `(A;;LCRP;;;<your SID>)`, on that lab service —
   `SERVICE_START` + `SERVICE_QUERY_STATUS`, nothing else;
5. creates `klickpos_lab` and runs `alembic upgrade head` against it;
6. seeds the RBAC catalog with
   `python -m app.core.rbac_bootstrap --apply` — a freshly migrated database
   has **no roles and no permissions**, and without this the first
   administrator can log in but every page answers "not authorized". The
   seed writes only `roles` / `permissions` / `role_permissions`; `users` is
   never touched, so no PIN can be reset by re-running Setup;
7. prints the environment block for the dev backend.

Optional variants:

```powershell
# see current state (read-only)
... -Action Status

# use Network Service instead of LocalSystem (data dir ACLs may block it)
... -Action Setup -RunAsNetworkService
```

If it prints `Port 55432 is already in use`, stop and find out what owns it —
the script will not steal a port.

---

## 2. Start the development backend on 8010

In the **same PowerShell window** (or paste the block that Setup printed).
If your elevated window runs as a different account, `$env:TEMP` there is not
your user's temp: use the `PG_DATA_DIR` that Setup printed **verbatim** — the
watchdog compares it against the service's `-D` path.

```powershell
$env:DATABASE_URL     = 'postgresql+psycopg2://postgres@127.0.0.1:55432/klickpos_lab'
$env:APP_ENV          = 'development'
$env:PORT             = '8010'
$env:PG_SERVICE_NAME  = 'klickpos-lab-pg'
$env:PG_DATA_DIR      = "$env:TEMP\klickpos_recovery_lab\data"
$env:PG_PORT          = '55432'
$env:DEV_RECOVERY_LAB = '1'

cd D:\prjts\supermarket_logiciel 2\new_app\backend
.venv\Scripts\python.exe -m uvicorn app.main:app --host 127.0.0.1 --port 8010
```

Why every variable matters:

* `DEV_RECOVERY_LAB=1` + `PG_SERVICE_NAME` **in the process environment** +
  a `klickpos-lab-*` name + `PORT != 8000` are the four conditions for the
  watchdog to run outside production. A value in `.env` alone is ignored;
* `PG_DATA_DIR` and `PG_PORT` are the ownership proof. Without them the
  watchdog reports `unmanaged` and starts nothing;
* `PORT=8010` overrides the `.env` value 8000, so the dev guard can never be
  satisfied by accident on the production port.

Expected startup log lines (structlog, one JSON object per line):

```
db_recovery_watchdog_started  service=klickpos-lab-pg mode=development_lab
dev_recovery_lab_mode         service=klickpos-lab-pg port=8010
```

If you see `db_recovery_inactive reason=...` instead, the reason names the
failing condition (`lab_flag_missing`, `service_not_from_environment`,
`not_a_lab_service`, `production_port`).

### Prove the ports are right

```powershell
# which process listens where (PIDs, never localized text)
Get-NetTCPConnection -State Listen -LocalPort 8010,8000,55432 |
  Select-Object LocalPort,OwningProcess

# the backend's own answer
curl.exe -s http://127.0.0.1:8010/api/v1/health

# the production backend must show no new activity in its log
Get-Content "$env:ProgramData\SupermarketPro\logs\backend.log" -Tail 5
```

---

## 3. Start Flutter pinned to 8010

```powershell
cd D:\prjts\supermarket_logiciel 2\new_app
flutter run -d windows -- --server-url=http://127.0.0.1:8010
```

`--server-url` only accepts loopback and is never persisted, so your installed
pairing stays untouched. (Alternative: `--dart-define=SERVER_BASE_URL=http://127.0.0.1:8010`.)

Confirm the client talks to 8010:

1. the 8010 console logs `/api/v1/health` every 15 s (and immediately at
   start-up);
2. `Get-NetTCPConnection -RemotePort 8010 -State Established` lists the
   Flutter PID;
3. `%ProgramData%\SupermarketPro\logs\backend.log` gains no lines.

The strip is hidden while `/health` says `database: connected` and
`recovery.state: healthy`.

---

## 4. Scenarios

Record for each: the strip text/language, the `/health` `recovery` object, the
structlog lines, and the response time.

### 4.1 Graceful stop (the normal outage)

```powershell
# elevated
powershell -NoProfile -ExecutionPolicy Bypass -File tools\dev_recovery_lab.ps1 -Action Stop
```

Expected, in order:

| Time | What you see |
|---|---|
| ≤ ~3 s | amber strip `db_recovery_running_hint` ("recovering automatically…") in the active locale |
| ~2 s | `pg_outage_detected` (`detected_scm_state: 1` stopped, `detected_win32_exit_code`) |
| immediately | `pg_recovery_attempt`, then `pg_recovery_ready`, `db_recovery_healthy` |
| ≤ ~1 s after ready | strip turns green `db_recovery_recovered_hint` for 3 s, then hides |
| once | the current page refreshes itself (same hook as F5) — cart and open forms untouched |

`/health` during the outage: `database: disconnected`, `recovery.state`
`degraded` → `recovering` → `healthy`, `recovery.attempts: 1` while the
outage lasts and **`0` again once healthy**, plus a closed `last_outage`
object:

```json
{"detected_at":"…","detected_scm_state":1,"detected_scm_state_name":"stopped",
 "detected_win32_exit_code":0,"detected_service_exit_code":0,
 "final_scm_state":4,"final_scm_state_name":"running",
 "final_win32_exit_code":0,"final_service_exit_code":0,
 "attempts":1,"outcome":"recovered","ended_at":"…","duration_seconds":…}
```

What the two attempt counters mean (they are never the same field):

| Field | Meaning | After a successful recovery |
|---|---|---|
| `recovery.attempts` | `StartServiceW` calls issued for the **current** outage | `0` (no outage is open) |
| `last_outage.attempts` | calls the **last closed** outage consumed | stays `1` — the evidence |
| `last_outage.detected_*` | why it stopped: first stable SCM sample (state, `win32_exit_code`, `service_exit_code`) | unchanged by the recovery |
| `last_outage.final_*` | the SCM sample when the record closed (`running` / `0`) | what the recovery produced |

The stop reason is captured **at detection**, before any start attempt. If
the first sample is still `STOP_PENDING` (state 3, exit code 0) it is refined
to the real `STOPPED` answer (state 1, e.g. `win32_exit_code: 1066` with a
service-specific code) — but never after the watchdog has started the
service, so a recovered crash cannot overwrite the reason with `running/0`.

### 4.2 Forced kill (stale `postmaster.pid` / crash)

```powershell
# elevated
powershell -NoProfile -ExecutionPolicy Bypass -File tools\dev_recovery_lab.ps1 -Action Kill
... -Action Status      # confirms the stale postmaster.pid is present
```

The service is now stopped **without** a clean shutdown. Recovery must still
succeed: `SELECT 1` is the only thing that marks it healthy, and PostgreSQL
itself handles the stale pid file on start.

If it does **not** recover, the `last_outage`/log entry will carry the SCM
state and the service exit codes (`detected_win32_exit_code`,
`detected_service_exit_code`) — that is the "why did it stop" answer. If it
**does** recover, `detected_*` keeps the crash reason (1066 /
`ERROR_SERVICE_SPECIFIC_ERROR` for a killed postmaster is typical) while
`final_*` shows `running` / `0`.

### 4.3 START_PENDING / slow start

Hard to force with `pg_ctl`. Two things to verify instead:

* during 4.1/4.2, `pg_scm_state` must never be followed by
  `StartServiceW` while the state is 2/3/5/6/7 — the log shows
  `pg_service_pending_timeout` only when the bounded wait expires;
* set `shared_preload_libraries` to something heavy in
  `%TEMP%\klickpos_recovery_lab\data\postgresql.conf` to slow the start, or
  simply observe the `start_pending` state in the log timeline.

Expected distinct states: `recovering` while waiting, `start_timeout` if the
wait hint elapses, `running_not_ready` if the service is RUNNING but
`SELECT 1` keeps failing (stale pid, wrong credentials, recovery in progress).
None of these latch; the next cycle retries.

### 4.4 Disabled service (terminal, needs an administrator)

```powershell
# elevated — lab only
sc.exe config klickpos-lab-pg start= disabled
powershell ... -File tools\dev_recovery_lab.ps1 -Action Stop
```

Expected: `/health` → `recovery.state: "disabled"`, `last_error:
"service_disabled"`; the strip shows the administrator hint in ar/fr/en and
stays; **no attempt loop** (one `pg_service_disabled` log line).

Restore afterwards:

```powershell
sc.exe config klickpos-lab-pg start= demand
```

### 4.5 Access denied (remove the ACE)

```powershell
# elevated, lab only: rebuild the DACL without the LCRP entry
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$sd  = (sc.exe sdshow klickpos-lab-pg) -join ''
sc.exe sdset klickpos-lab-pg ($sd.Replace("(A;;LCRP;;;$sid)", ''))
```

Then restart the dev backend (fresh limiter) and stop the lab service.
Expected: `recovery.state: "failed"`, `last_error: "access_denied"`, one
`pg_recovery_denied` log line with the hint, strip = administrator message,
no blind retries.

Re-grant exactly as Setup does (or re-run Setup after Teardown).

### 4.6 Repeated failure → terminal state

With the ACE still removed **and** a fresh backend, force at least five failed
attempts by stopping the service repeatedly, or lower the budget in a scratch
build. Expected sequence: 5 × `pg_recovery_attempt` with growing cooldowns
(30 → 60 s), then one `pg_recovery_terminal_state reason=recovery_limit`;
`/health` → `state: "failed"`, `last_error: "recovery_limit"`; the strip
switches to the administrator message and the API never calls `StartServiceW`
again until the database is healthy (or the process restarts).

Cooldown must **not** be mistaken for exhaustion: between attempts the state
is `degraded` with `last_error: "cooldown"`, and recovery resumes by itself.

### 4.7 Sale in progress when the connection drops

1. Open POS, add a product to the cart.
2. Stop the lab service (4.1), then press **Pay**.
3. Expected: the sale fails with the localized "database unavailable" message
   (never "unexpected error"), the **cart is preserved**, and the strip shows
   the recovery state. No automatic retry of the sale is ever attempted.
4. When the strip turns green, press **Pay again**.

Why no duplicate is possible: the POS reuses **one** `client_request_id` for
that attempt (`pendingClientRequestId`, kept on failure) and the backend
deduplicates on it, so a command that committed before the response was lost
returns the original sale instead of creating a second one. Purchases/
returns use the same rule (one id per dialog/attempt).

Verify in the lab database:

```powershell
& "$env:TEMP\klickpos_recovery_lab\...\psql.exe" ...   # or use pgAdmin
# SELECT client_request_id, count(*) FROM sales GROUP BY 1 HAVING count(*) > 1;
```

(the exact `psql.exe` path is the `-PgBinDir` printed by Setup); expected:
0 rows.

---

## 5. Teardown (always)

```powershell
# elevated
powershell -NoProfile -ExecutionPolicy Bypass `
  -File tools\dev_recovery_lab.ps1 -Action Teardown
```

It stops and deletes `klickpos-lab-pg`, removes the lab ACE with the service,
deletes `%TEMP%\klickpos_recovery_lab` (path-guarded), and refuses to touch
anything whose name is not the lab service. Verify:

```powershell
Get-Service klickpos-lab-pg -ErrorAction SilentlyContinue   # nothing
Test-Path "$env:TEMP\klickpos_recovery_lab"                # False
Get-NetTCPConnection -LocalPort 55432 -State Listen        # nothing
```

Your real `postgresql-x64-18` and port 8000 were never addressed by any of
these commands.

---

## 6. What this does **not** prove

* The production installer path (ISCC is not installed in this environment;
  `setup.iss` is not compiled).
* The `S-1-5-20` ACE specifically — the lab grants it to your SID because the
  dev backend runs as you. The installer grants it to Network Service on the
  owned production service only.
* A real WinSW-managed backend on 8000.
* Reboot / service-start ordering behaviour.
