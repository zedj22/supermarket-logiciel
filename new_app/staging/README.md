# KlickPOS staging build (isolated)

This directory holds the **staging-only** build and run scripts. Nothing here
is part of the official production build, the Installer or the production key
or database configuration.

## What is different from production

| | Official build | Staging build |
|---|---|---|
| Trust registry | `backend/app/licensing/verification_keys.json` | `backend/app/licensing/verification_keys.staging.json` |
| Trusted key ids | `test-2026` (unchanged) | `stg-2026-11` (only) |
| Database | production `supermarket_pro` | **dedicated** `supermarket_pro_staging` (required) |
| Data directory | `<DATA_DIR>` from the installer (ProgramData) | `%LOCALAPPDATA%\KlickPOS\Staging` |
| HTTP | production service on 8000 | `127.0.0.1:8010` |
| UDP discovery | enabled per production config | **disabled** (`DISCOVERY_ENABLED=0`) |
| Executable | `supermarket_pos.exe` | `KlickPOS-Staging.exe` |
| Output directory | Flutter `build\windows\x64\runner\Release` | `new_app\dist\KlickPOS-Staging` |

Everything else is identical: the activation-code parser (`SMP1.`/`SMPr1.`),
Ed25519 signature verification, device-fingerprint binding, unknown-key
rejection and the packaged public-key loader.

The staging registry contains **public key material only**. No private signing
key, AES secret, Firebase credential or service-account file is part of the
staging build. The staging key id/public half is copied from
`license_manager/deploy/staging/verification_keys.staging.json`.

The registry file (`backend/app/licensing/verification_keys.staging.json`) is a
development-workspace file: it is listed in `customer_package.json`
(`exclude_paths`, `must_exclude`, `forbidden_filenames`), removed by
`installer/stage_payload.ps1` during the customer-payload copy and rejected by
the payload boundary check. It therefore never reaches an official install, and
a `APP_ENV=production` backend refuses the `staging` trust profile (or an
explicit path to that registry) at startup. Keeping the file here is what lets
this staging flow keep working.

## Build the staging bundle

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File new_app\staging\build_staging_bundle.ps1
```

Optional dry run (prints the destinations, writes nothing):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File new_app\staging\build_staging_bundle.ps1 -Plan
```

The script only reads the Flutter release folder, copies it to
`new_app\dist\KlickPOS-Staging`, renames the copy to `KlickPOS-Staging.exe`,
and writes `STAGING-BUILD.json`. It refuses any output path outside
`new_app\dist`, refuses the official Release directory and the `installer\`
tree, and verifies the official `supermarket_pos.exe` hash is unchanged.

## One-time database preparation (separate staging database)

Run these **once**, manually, against the local PostgreSQL server. Never point
these commands at `supermarket_pro`.

```powershell
# 1. Create a dedicated role and an empty staging database (prompts for the
#    admin password; do not put passwords in files).
psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 `
  -c "CREATE ROLE klickpos_staging LOGIN PASSWORD 'choose-a-strong-password';"
psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 `
  -c "CREATE DATABASE supermarket_pro_staging OWNER klickpos_staging;"

# 2. Apply the existing migrations to the staging database ONLY.
cd new_app\backend
$env:DATABASE_URL = 'postgresql://klickpos_staging:<password>@127.0.0.1:5432/supermarket_pro_staging'
$env:APP_ENV = 'development'
.\.venv\Scripts\python.exe -m alembic upgrade head
.\.venv\Scripts\python.exe -m alembic current   # expect the head revision

Remove-Item Env:\DATABASE_URL                   # avoid accidental reuse
```

`migrations/env.py` reads `settings.DATABASE_URL`, and the process environment
outranks `backend\.env`, so exporting the staging URL is what targets the
staging database. Verify `alembic current` names the staging database before
and after. Do not run `alembic` while `DATABASE_URL` is unset — it would then
resolve `backend\.env` and hit `supermarket_pro`.

Note: PostgreSQL grants `CONNECT` to `PUBLIC` by default. The dedicated role
prevents cross-database *writes*, but if you need strict connection isolation
use a separate PostgreSQL instance/port for staging rather than changing
production ACLs.

## Launch the staging backend

```powershell
$env:KLICKPOS_STAGING_DATABASE_URL = 'postgresql://klickpos_staging:<password>@127.0.0.1:5432/supermarket_pro_staging'
powershell -NoProfile -ExecutionPolicy Bypass -File new_app\dist\KlickPOS-Staging\run_staging_backend.ps1
```

Validate without starting anything (prints the plan, writes nothing):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File new_app\staging\run_staging_backend.ps1 -Check
```

The launcher refuses to start when:

* `KLICKPOS_STAGING_DATABASE_URL` is missing, empty or not a PostgreSQL URL;
* the URL names the live database `supermarket_pro` (or equals an inherited
  `DATABASE_URL`);
* the data directory is inside the repository or Program Files.

It sets, for the child process only: `DATABASE_URL` (from the staging
variable), `DATA_DIR=%LOCALAPPDATA%\KlickPOS\Staging`, `APP_ENV=development`,
`LICENSE_TRUST_PROFILE=staging`, `HOST=127.0.0.1`, `PORT=8010`,
`DISCOVERY_ENABLED=0`, `DISCOVERY_PORT=0`, `LAN_MODE=0`, and clears
`LICENSE_VERIFICATION_KEYS_FILE` and `LICENSE_STATE_DIR`.

Because `DATA_DIR` points at a fresh directory, the backend's dotenv file
(`<DATA_DIR>\config\.env`) does not exist and `new_app\backend\.env` is never
read. It starts Uvicorn directly — no `--reload`, no migration step, no
installer.

## Test activation with `stg-2026-11`

1. Start the staging backend as above (`http://127.0.0.1:8010`).
2. Run `new_app\dist\KlickPOS-Staging\KlickPOS-Staging.exe` and point the
   client at `http://127.0.0.1:8010`.
3. Open Licensing → activation, request a code, have the License Manager sign
   it with `stg-2026-11`, then paste the `SMP1.…` code.

Licensing state is written under `%LOCALAPPDATA%\KlickPOS\Staging\license`,
never into the repository and never into the production data directory. Stop
the staging backend with `Ctrl+C`; the installed production service is never
started, stopped, replaced or reconfigured by this flow.
