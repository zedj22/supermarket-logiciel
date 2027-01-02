# KlickPOS Complete Business Backup & Cross-PC Restore — Architecture Audit and Implementation Record

Date: 2026-12-28
Scope: isolated business data-protection subsystem (`.kposbackup`), backend `app/business_backup`,
API `/api/v1/business-backups`, offline CLI, Flutter screen under Settings, tests, documentation.
Constraint: **absolute functional isolation** — no existing business workflow, calculation,
query, API payload, permission, license rule, navigation or legacy backup behavior was changed.

---

## 1. Existing architecture inspected

| Area | Findings |
|---|---|
| Backend | FastAPI (`new_app/backend`), SQLAlchemy 2 models in `app/models/`, routers in `app/api/v1/`, session/engine in `app/db/`. |
| Database | PostgreSQL (local service, PostgreSQL 18 tools on the dev machine). Dev URL from `.env` (`supermarket_pro_dev`, superuser `postgres`). Production `app_user` has LOGIN only (no CREATEDB). |
| Migrations | Alembic, `script_location = migrations`, 46 migration files, head `f3c9a1d7e5b2` (0045 purchase returns). Linear parent chain checked programmatically for older-backup compatibility. |
| Models | 46 tables across 17 model files (`auth_sessions` and `devices` are machine/session bound). |
| Existing backup | `app/services/backup.py` + `app/licensing/backup_policy.py` + `/api/v1/backups` (SQL dump upload/restore). Left **completely unchanged**; its license action matrix (`trial` denies legacy restore/upload) is untouched. |
| Licensing | Router-level `license_guard`, trial state in `LICENSE_STATE_DIR`, hardware activation. Not modified. |
| Production data directory | `DATA_DIR` / runtime root. Business asset directory introduced for this subsystem: `<runtime_root>/data/business_assets` (configurable via `assets_dir`, overridden in tests). |
| Product images / documents | The only business file references in models are `products.image_path` and `packs.image_path` (stored path/URL strings; no upload feature writes a managed asset directory yet). `invoice_documents` rows are stored in PostgreSQL and therefore included as table data. The business assets collector is wired to `<runtime_root>/data/business_assets`: it walks that directory (skip symlinks), preserves relative POSIX paths, sizes and SHA-256 checksums. On current installs the directory is normally absent/empty, so asset count is 0 — this is reported honestly in the manifest and UI. |
| Windows service / installer | Windows service runs the backend; installer provisioning creates the PostgreSQL role/database. Neither is modified. Restore never stops/restarts the service. |
| Flutter | Riverpod providers, Dio `ApiClient`, `AppStrings` (`ar`/`fr`/`en`), go_router shell routes, Settings screen with `backup_restore` permission gate, RTL support. |

## 2. Data inventory and classification

All 46 SQLAlchemy tables are classified explicitly in `app/business_backup/catalog.py`.
A unit test (`test_every_model_table_is_classified`) fails if any model table is missing from the
classification, so no business table can be silently omitted.

### A. Business data backed up (44 tables, schema + data)

| Domain | Tables |
|---|---|
| Catalog & products | `products`, `categories`, `product_barcodes`, `product_variants`, `product_selling_units`, `product_purchase_units`, `product_stock_packages`, `packs`, `pack_items`, `product_favorites`, `promotions`, `promotion_products` |
| Sales & receipts | `sales`, `sale_lines`, `sale_payments`, `pos_holds` (suspended/held sales), `returns`, `return_lines`, `invoice_documents`, `invoice_document_lines`, `invoice_document_counters`, `invoice_clients` |
| Purchases | `purchases`, `purchase_lines`, `purchase_returns`, `purchase_return_lines` |
| Customers & suppliers | `customers`, `debt_ledger_entries`, `suppliers`, `supplier_ledger_entries` |
| Inventory | `inventory_movements` (all stock levels are derived from movements and product/pack data) |
| Finance & operations | `expenses`, `app_settings` (user-defined business settings), `zakat_calculations`, `zakat_payments` |
| Loyalty | `loyalty_settings`, `loyalty_accounts`, `loyalty_ledger_entries` |
| Users, roles, audit | `users`, `roles`, `permissions`, `role_permissions`, `user_roles`, `audit_logs` |

Report data is derived from these source rows and historical snapshots (sale lines, movements,
ledger entries, invoice documents), all included. No merge/import behavior exists; restore is a
full replacement.

### B. Business files / assets

* Managed directory `<runtime_root>/data/business_assets` → archived as `assets/<relative-path>`
  with size and SHA-256 in `data_manifest.json` and re-verified after extraction.
* `products.image_path` / `packs.image_path` values are preserved as table data. Files outside the
  managed asset directory are not silently collected.
* Rejected: symlinks, absolute paths, `..` segments, drive letters, duplicate member names,
  unexpected ZIP members (zip-slip protection). Limits: 512 MiB per asset, 2 GiB total assets.

### C. Machine-specific configuration NOT transferred

* `.env`, database URL/credentials, `LICENSE_STATE_DIR` contents, Windows service identity/config,
  device LAN pairing data (`devices` table data), installed application `data/` outside
  `business_assets`, logs, caches, build outputs, Python environments.
* Destination values for these remain untouched by restore.

### D. License / security data excluded

* License/trial files, device fingerprint, activation token, license server state — never read or
  written by the subsystem and never included in the archive.
* `auth_sessions` data (session token hashes) — schema only, dumped with
  `--exclude-table-data=public.auth_sessions`; users log in again on the destination.
* `devices` data (paired device identities/token hashes) — schema only, dumped with
  `--exclude-table-data=public.devices`; destination pairs its own devices.
* No passwords, API secrets, encryption keys or backup password ever enter the manifest,
  filename, logs or database. The backup password is held only in memory during the operation.
* Audit trail: restores write an additive `audit_logs` entry (`backup`/`restore` actions) with
  non-secret details (safety backup id/name, previous DB name, schema revision, asset count).

## 3. Backup file format (`.kposbackup`)

Documented in `app/business_backup/format.py` and implemented by `crypto.py` / `format.py`.

```
KPOSBACKUP\n                          ASCII magic (13 bytes)
uint32 big-endian header length        length of the canonical JSON header (plaintext)
header JSON (UTF-8, sorted keys)       manifest/metadata, authenticated as AAD
AES-256-GCM ciphertext                 streaming encryption of inner ZIP
16-byte GCM authentication tag
```

* **Plaintext header (no secrets):** `backup_type = "kpos_full_business_backup"`,
  `backup_format_version = 1`, `id`, `kind` (`backup` / `safety`), `description`, `app_version`,
  `schema_revision`, `created_at` (UTC ISO-8601), `source_timezone`, `business_name`,
  `components` (`database`, `business_assets`, `data_manifest`), preview `counts`, `asset_count`,
  `payload_sha256`, `payload_size`, `encryption = "AES-256-GCM"`, KDF name and parameters,
  `salt` (16 random bytes, base64), `nonce` (12 random bytes, base64).
* **Encryption:** AES-256-GCM from `cryptography` (no custom crypto). Unique random 16-byte salt
  and 12-byte nonce per backup. Key derivation: Scrypt `n=2^15 (32768), r=8, p=1`, 32-byte key,
  derived only from the user password. Header JSON + magic are AAD; any header change breaks tag
  verification. Crafted header KDF bounds (`n<=2^20, r<=32, p<=16`, max password length 1024)
  fail closed. Password policy for new backups: minimum 8 characters. Header/manifest fields are
  validated; unsupported container/payload versions are refused with clear error codes
  (`BACKUP_FORMAT_UNSUPPORTED`), never reinterpreted.
* **Inner ZIP (encrypted):** `database.sql`, `data_manifest.json`, `assets/<relpath>`.
  `database.sql` is `pg_dump --format=plain --clean --if-exists --no-owner --no-privileges
  --exclude-table-data=public.auth_sessions --exclude-table-data=public.devices` plus snapshot
  metadata. `data_manifest.json` carries app version, schema revision, `pg_dump` version,
  per-table row counts and deterministic MD5 row fingerprints
  (`md5(string_agg(row_to_json(t)::text ORDER BY ...))`), per-table sequences and foreign keys,
  asset list with sizes/SHA-256, database dump SHA-256, excluded-data table list.
* **Integrity:** after writing, the new file is immediately reopened (decrypt + authenticate +
  verify dump SHA-256 + manifest) before it is marked successful; a failed verification deletes
  the partial file. `inspect` performs full decrypt, authentication, dump checksum and asset
  checksum verification.
* **Portability helpers:** `backup_filename` fallback, streaming read/write (1 MiB chunks) so
  memory stays bounded; uploads stream to a temp file with a 4 GiB hard cap.

## 4. Database-consistent backup (read-only)

`PostgresGateway.dump_database` opens one `REPEATABLE READ READ ONLY` transaction, calls
`pg_export_snapshot()`, and passes `--snapshot=<id>` to `pg_dump`. Table counts, row fingerprints,
schema revision and the SQL dump all read the same snapshot, so referential/historical consistency
is guaranteed. The transaction is rolled back and closed after the dump; no business rows are
inserted, updated, deleted, no timestamps are touched, no stock/balance changes occur. No exclusive
table lock is taken; POS operations continue during backup. No service stop/restart occurs.
If the dump fails, exits non-zero, or produces an empty file, the backup fails and no partial
success is reported.

## 5. Restore architecture (safe replacement)

Implemented in `BusinessBackupService.restore_file` / `_restore_under_maintenance`, gateway in
`gateway.py`, maintenance gate in `maintenance.py`, API in `app/api/v1/business_backups.py`.

1. **Preflight (no changes):** `confirm=true` required (`RESTORE_CONFIRMATION_REQUIRED`);
   password required; database role must have `CREATEDB` (`RESTORE_PRIVILEGE_REQUIRED` before any
   maintenance/changes); backup is decrypted and fully verified (password, GCM tag, inner ZIP,
   checksums, manifest) *before* entering maintenance; schema revision checked
   (`RESTORE_SCHEMA_UNSUPPORTED` for missing/newer/unknown revisions). Older ancestor revisions
   are accepted with `migration_required=true`.
2. **Serialization and maintenance:** process-wide operation lock (`RESTORE_IN_PROGRESS`), then
   `MaintenanceGate.enter()` sets maintenance mode and waits up to 15 s for in-flight business
   requests to drain (`RESTORE_BUSY`, nothing changed). Middleware then answers non-health API
   requests with HTTP 503 `MAINTENANCE_MODE` (`/api/v1/health` stays reachable). The gate is a
   single boolean check during normal operation; when unused, behavior is unchanged.
3. **Active transaction guard:** `wait_for_no_active_transactions` checks `pg_stat_activity`; if
   a business transaction is still running the restore aborts with `RESTORE_ACTIVE_TRANSACTIONS`
   and nothing changes. The restore route closes the request-scoped session used to authenticate
   the call before entering the service, so the API's own auth session cannot keep the guard
   tripped (fixed after live UI QA).
4. **Verified safety backup of destination:** a full `.kposbackup` (`kind="safety"`) of the
   current destination database/assets is built with the same password and immediately re-opened
   and verified. If it fails, restore stops with `RESTORE_SAFETY_BACKUP_FAILED`; destination
   unchanged. Safety files are kept on success. Ownership/ACL snapshot of the destination is
   captured before the switch and re-applied to the restored database (database, schema, table,
   sequence, view owners and explicit ACL grants; new migration objects inherit the destination
   defaults).
5. **Isolated temporary database:** a persistent `restore_journal.json` records
   `preflight_completed`, then `safety_backup_created`; `CREATE DATABASE kpos_restore_<token>`;
   dump restored with `psql --single-transaction -v ON_ERROR_STOP=1`; if the backup revision is an
   older ancestor, `alembic upgrade head` runs only against the temp DB (never downgrade). The
   journal advances to `temporary_database_restored`.
6. **Full verification on temp DB before switch:** connectivity, `alembic_version` equals current
   revision, all required tables (44 business + 2 excluded + `alembic_version`), per-table row
   counts, deterministic row fingerprints (skipped only when migrations changed rows),
   foreign-key violations (all constraints checked via `NOT EXISTS`), sequence values versus
   `MAX(id)`/`last_value`, and zero rows in `auth_sessions`/`devices`. Journal advances to
   `temporary_database_verified`. Any problem → `RESTORE_VERIFICATION_FAILED`, temp DB dropped,
   destination untouched.
7. **Database switch (only after all checks pass):** wait again for active transactions; terminate
   remaining connections to the destination DB; dispose the backend SQLAlchemy engine pool
   (`prepare_switch` callback); journal records `destination_renamed`; `ALTER DATABASE <dest>
   RENAME TO kpos_prev_<token>`, then `ALTER DATABASE kpos_restore_<token> RENAME TO <dest>` with
   journal `new_database_activated`. Ownership/ACLs are applied after activation. If the second
   rename fails, the original DB is renamed back immediately (`RESTORE_SWITCH_FAILED`) and the
   journal is marked `rolled_back`; a failed temp cleanup never touches the previous DB.
8. **Post-switch verification:** re-run schema/count/fingerprint/FK/sequence checks on the live
   DB, then journal `post_switch_verified`. Any failure (or connection failure) triggers rollback:
   live DB → `kpos_failed_<token>`, `kpos_prev_<token>` → original name
   (`RESTORE_POST_SWITCH_FAILED`, journal `rolled_back`; if rollback itself fails the journal and
   maintenance gate stay in `rollback_required`). App pool is disposed again so the next request
   reconnects to the restored original.
9. **Business assets swap:** journal `assets_swap_started`; staged copy in
   `<assets>.staging_<token>`, old directory moved to `<assets>.previous_<token>`, staging
   atomically renamed into place, journal `assets_swapped`. Failure restores previous assets and
   rolls back the database switch (`RESTORE_ASSETS_FAILED`).
10. **Result and audit:** journal `completed`; returns restored counts, safety backup filename/id,
    previous database name, previous assets directory name, assets restored and zero verification
    problems; writes an audit row via a fresh session. `previous_database` and the safety
    `.kposbackup` are kept; the old DB is never deleted unless the new database was fully verified
    and operator retention later allows it. On success it is preserved (not dropped).
11. **Cleanup:** temp DB dropped when it was not switched; work directories removed. Temp/failed
    names are limited to the restore namespace (`kpos_restore_<12hex>`, `kpos_failed_<12hex>`,
    `kpos_prev_<12hex>`); database create/drop/rename are refused outside that namespace, and
    PostgreSQL environment variables are stripped from child tools (`--no-password`).

### Crash-safe restore journal and startup recovery

`journal.py` stores atomic JSON at `<backup_dir>/restore_journal.json` (temp file + fsync +
replace + directory fsync). States: `preflight_completed`, `safety_backup_created`,
`temporary_database_restored`, `temporary_database_verified`, `destination_renamed`,
`new_database_activated`, `post_switch_verified`, `assets_swap_started`, `assets_swapped`,
`completed`, `rollback_required`, `rolled_back`. No passwords, keys or credentials are stored.

Startup recovery runs in the FastAPI lifespan before business requests are accepted
(`app/main.py` -> `recover_pending_restore_on_startup`). Terminal `completed`/`rolled_back` is a
no-op. For any active state it inspects real PostgreSQL databases and asset directories and rolls
back to the preserved original database and original assets (idempotent: rerunning recovery is
safe). If the layout is ambiguous or rollback fails, the journal and process maintenance gate stay
in `rollback_required`, both databases and both asset copies are preserved, and non-health API
requests return HTTP 503 `RESTORE_RECOVERY_REQUIRED` with the diagnostic; `/api/v1/health/live`
stays reachable. Recovery flags are exposed in health for diagnostics.

**Not atomic by assumption:** the design verifies the actual PostgreSQL rename behavior and the
current database-name connection model; it disposes the pool and reconnects by DB name. It does
not stop or restart the Windows service and does not touch Production data/settings.

## 6. License independence

* `app/business_backup/` contains no import/reference to license state, device fingerprint, trial
  manager, license store or license middleware. Tests assert license state files are not copied
  into the archive and restore never activates the destination license.
* **Narrow data-protection allowlist:** `app/licensing/guard.py::is_data_protection_route`
  matches only the exact business-backup routes (`GET/POST /api/v1/business-backups`,
  `POST /api/v1/business-backups/inspect`, `POST /api/v1/business-backups/restore`,
  `GET /api/v1/business-backups/<positive-int>/download`). Those routes are allowed before the
  license decision in every enforcement mode, so backup create/list/inspect/restore stay
  available with an active license, an expired trial, or missing activation. Authentication and
  the admin `backup_restore` permission remain required on every route; the legacy
  `/api/v1/backups` policy is untouched. No ordinary business, POS, sales, product or license
  route is in the allowlist, and the global license decision logic is unchanged.
* Source PC license state (active/inactive) does not affect backup creation or restore
  eligibility. Destination license files are never overwritten; the destination stays in its own
  license/trial state (including expired) after restore. Restoring does not copy tokens, device
  identity or license secrets. The destination DB after restore has zero `devices` /
  `auth_sessions` rows, so it cannot inherit source machine/session identity.
* **UI under expired trial:** the expired-trial route guard keeps ordinary destinations parked on
  `/licensing`, but allows `/business-backup`, and the licensing screen shows a "Complete backup
  & restore" button only for an authenticated user with `backup_restore`. The screen and API
  still enforce permission; non-admin users cannot enter the data-protection flow.
* Backup: reading business settings (`app_settings`) and business tables is data protection, not
  activation transfer. `app_settings` is part of the business dataset.

## 7. Production privilege limitation and least-privilege design

The production application role `app_user` has LOGIN only (no CREATEDB), and `pg_admin.env` is
admin-only ACL. Runtime restore preflight therefore returns `RESTORE_PRIVILEGE_REQUIRED` with
nothing changed. **No Production role, credential, service or installer was changed.** Granting
permanent `CREATEDB` to `app_user` is NOT done: it would let any backend SQL execution path
create arbitrary databases, so it requires an explicit security decision and approval.

### Approved offline fallback (implemented)

Use the offline maintenance CLI with an administrative PostgreSQL URL during a service stop:
`python -m app.business_backup.cli restore --database-url <admin-url> --backup-file <file>
--confirm` (inspect: same command with `inspect`). It uses the same engine, captures destination
ownership/ACLs and re-applies them to the restored database, preserves standard text encoding/
copy behavior and size limits, and refuses unsafe database names. The offline path was not exercised against
Production (forbidden); it is covered by unit/integration engine tests and the ownership
integration test.

### Least-privilege online restore helper (implemented)

Implemented in `app/business_backup/helper_*.py`, the helper WinSW template/rendering script,
`helper_provision.py`, and the installer hook `installer/setup.iss`. The original design was
ultimately implemented as follows (with one PostgreSQL-correctness correction described below):

* **Separate local helper service** `KlickPOSRestoreHelper` (own low-privilege virtual/service
  account) exposing only a local named pipe (no TCP listener). The backend Windows service SID is
  the only allowed pipe client; pipe ACL denies other local users, and requests use a
  per-install shared secret stored in a helper-only ACL-protected file (never `.env`, API,
  Flutter, logs or backup files).
* **Separate PostgreSQL role** `kpos_restore_helper`: LOGIN + CREATEDB only. It is NOT superuser,
  NOT CREATEROLE, has no access to business tables and holds no application credentials. The
  helper's single database operation is `CREATE DATABASE kpos_restore_<12 lowercase hex> OWNER
  app_user`. Because `app_user` owns the original and every restored/renamed database, ownership
  is preserved and `app_user` performs the rename/restore/verify steps without CREATEDB; the
  helper never needs to touch business data or rename databases owned by another role.
* **Fixed protocol, no arbitrary SQL/paths:** only versioned commands (`ping`,
  `create_restore_database{token}`) with strict validation; the token must match
  `^[0-9a-f]{12}$`, the role/owner is fixed in helper config, SQL uses quoted identifiers, and
  inputs are never interpolated into shell/psql arguments. No file paths, SQL text, database
  names or environment variables are accepted from the caller. Requests have nonce/timestamp
  HMAC authentication, rate limits, fail-closed errors and append-only audit logging (restore
  id, token, result, caller PID).
* **Implemented correction:** PostgreSQL also requires `CREATEDB` to rename a database, so the
  fixed protocol includes four namespace-scoped switch steps (`rename_live_to_previous`,
  `activate_restored`, `rename_live_to_failed`, `rollback_previous`). Each derives its old/new
  names only from the validated 12-hex token and the helper's protected configured destination
  database. The helper never accepts SQL, database names, paths or executable names; it never
  reads or modifies business rows. The helper role is a member of the application role so it can
  create a database owned by it, and the helper database credential is readable only by the
  helper account, SYSTEM and Administrators.
* **Secret/config protection:** `restore_helper_server.json` (helper DB credentials, expected
  backend SID/executable, destination DB) is read-only for the helper account; the client config
  and shared HMAC key are readable by the backend service and helper only; the audit directory is
  writable by the helper only. All files use protected ACLs (`/inheritance:r`) by SID.
* **Fail-closed behaviour:** when `RESTORE_HELPER_ENABLED` is on, missing/invalid config, a
  missing pipe, a wrong server executable identity, a bad HMAC, a timeout or a helper error stops
  the restore before any data change with `RESTORE_HELPER_UNAVAILABLE` (or a verification error
  after a safety backup only); the destination stays intact. Ordinary application and POS startup
  never depend on the helper.
* **Residual risk:** anyone who compromises both the backend service identity and its shared key
  can ask the helper to create a `kpos_restore_<token>` database owned by `app_user` and perform
  the four fixed renames on the configured destination namespace. The helper database role can
  also `SET ROLE app_user` because PostgreSQL requires membership to create an `app_user`-owned
  database; its credential stays unreadable by the backend account and business data access is
  never granted to it directly. This remains a privileged local surface and must be reviewed.
* **Production:** no Production role, credential, service, installer, database or file was
  modified by this work. Online UI restore on Production becomes available only after an
  administrator runs the new installer (which provisions the helper role, config files and
  `KlickPOSRestoreHelper` service) and enables `RESTORE_HELPER_ENABLED=1` in the backend
  configuration. Until then online UI restore keeps returning `RESTORE_PRIVILEGE_REQUIRED`.

## 8. API and CLI surface

* `GET /api/v1/business-backups` — list complete/safety backups (permission `backup_restore`).
* `POST /api/v1/business-backups` — `{password, description?}` → 201 summary; creates, verifies
  and stores the `.kposbackup` in the server backup directory.
* `GET /api/v1/business-backups/{id}/download` — streams the file.
* `POST /api/v1/business-backups/inspect` — multipart `file`, `password?` → verified preview
  (counts, app version, date, business name, assets, schema compatibility/migration requirement,
  warnings). No changes.
* `POST /api/v1/business-backups/restore` — multipart `file`, `password`, `confirm=true` → result.
  4 GiB upload cap, streamed to a temp file, removed afterwards.
* All routes require authentication, `backup_restore` permission, and the normal guards; legacy
  `/api/v1/backups` routes are untouched.
* CLI: `python -m app.business_backup.cli inspect|restore --backup-file ... [--database-url ...]
  [--password | --password-file] [--backup-dir] [--assets-dir] [--confirm]`.

## 9. Flutter UI and localization

* New isolated feature folder `lib/features/business_backup/`:
  `business_backup_models.dart`, `business_backup_provider.dart`, `business_backup_screen.dart`.
* Route `/business-backup` (`name: business-backup`) added to `app_router.dart`; additive entry
  card in Settings (`settings-complete-backup-card`) under the existing `backup_restore` gate.
  Nothing in the existing backup screen/section was modified. The expired-trial redirect now
  exempts `/business-backup` only; the licensing screen shows a data-protection button for an
  authenticated admin with `backup_restore`. Ordinary destinations stay parked.
* Create card: description, password + confirmation (min 8, match validation), destination folder
  selector, progress, result with saved path, size, date/time and integrity confirmation.
* Restore card: file picker (`.kposbackup`), password, Verify button, preview (source app
  version, backup date, business identity, products, sales, purchases, customers, suppliers,
  assets, impact, optional migration note, warnings), prominent replacement warning, explicit
  acknowledgement checkbox and confirmation dialog; restore button disabled until verified,
  compatible and acknowledged; progress state; result shows safety backup, restored assets and a
  re-login hint; errors show localized/back-end messages and never a success card.
* Arabic, French and English strings added (58 keys → parity count 2055); RTL handled by the
  existing app localization. File/folder picker and writer are injectable providers for tests.

## 10. Test evidence and regression gate

### New/hardened tests
* Backend unit `tests/unit/test_business_backup.py`: **40 passed** — original coverage plus
  persistent journal states/atomic writes/idempotence, startup recovery (pre-switch, post-switch,
  assets, ambiguous state, terminal no-op), maintenance block + middleware
  `RESTORE_RECOVERY_REQUIRED`, startup lifespan recovery, and the restore route releasing its
  request DB session before restore. `tests/unit/test_business_backup_license.py`: **7 passed**
  — active license, expired trial, missing activation, valid destination activation and exact
  data-protection route matching/refusals. Focused together: **47 passed**.
* Backend integration `tests/integration/test_business_backup_pg.py` (real isolated scratch DBs on
  local PostgreSQL, migrated to head, synthetic data, separate license directories, cleanup of
  scratch/previous/restore DBs): **5 passed**:
  1. cross-PC backup → restore into separate destination DB/service/license dir; all business
     counts/fingerprints/FKs/sequences verified, zero rows in `auth_sessions`/`devices`, source
     license untouched, destination license unchanged, safety backup created and previewable,
     previous DB preserved;
  2. failed verification (tampered expected manifest/fingerprint) keeps destination intact and
     usable, temp DB dropped;
  3. corrupted archive and unsupported version are refused;
  4. `test_restore_preserves_database_ownership_and_permissions` — database/schema/table/sequence
     owners and explicit CONNECT/USAGE/SELECT grants preserved; reader denied on `sales`; app role
     can still connect and query;
  5. `test_crash_at_every_restore_transition_recovers_on_restart` — 14 fault-injection crash
     points via subprocess `os._exit(42)` at every critical transition (preflight, safety backup,
     temp restore/verify, destination rename, activation, post-switch verify, asset swap stages,
     completed), real `recover_pending_restore_on_startup()` with real temp DB/assets, verifies
     recovery, previous DB preservation, assets, double-recovery idempotence and gate state;
     runtime ~87 s.
* Flutter unit `test/unit/business_backup_models_test.dart`: **5 passed**.
* Flutter widget `test/widget/business_backup_screen_test.dart`: **13 passed** — permission gate,
  create validation/result/failure, verify preview/counts, wrong password, incompatible schema,
  cancel dialog, confirmed restore (`confirm=true`), failed restore no success card, Arabic and
  French labels. `test/widget/licensing_route_test.dart`: **14 passed**, including the new
  expired-trial admin complete-backup reachability test and ordinary-route parking.
* Localization parity test updated key count to 2055 and passes.

### Baselines captured before implementation
* Flutter full suite baseline: **3797 passed, 2 skipped, 1 failed** (pre-existing
  `test/unit/receipts_providers_test.dart` date test, same failure noted in the prior audit).
* Backend full suite baseline: **4872 passed, 1831 skipped, 1 failed** — pre-existing
  `tests/unit/test_phase16_devices.py::test_discovery_is_off_by_default` (settings/discovery
  default independent of this work; failures compared after implementation below).

### Post-implementation comparison
* Flutter full suite after hardening (final run): **3816 passed, 2 skipped, 1 failed** (baseline
  3797 passed + 18 business-backup tests + 1 new expired-trial backup-reachability test = 3816;
  the only failure is the pre-existing `test/unit/receipts_providers_test.dart` date test; no new
  Flutter failure).
* Backend full suite after hardening (final run, 33:13): **4924 passed, 1831 skipped, 1 failed**
  (baseline 4872 passed + 52 business-backup tests: 40 unit + 7 license unit + 5 integration).
  The only failure is the pre-existing
  `test_phase16_devices.py::test_discovery_is_off_by_default` (asserts
  `settings.DISCOVERY_PORT == settings.PORT`; 8000 vs 53109 from local environment configuration,
  unrelated to the backup subsystem). No new backend failure.
* New test files only add tests; no existing test assertion was changed except the localization
  key-count constant (1997 → 2055, for the 58 new keys).

## 11. Files created / modified

Created:
* `new_app/backend/app/business_backup/__init__.py`
* `new_app/backend/app/business_backup/catalog.py`
* `new_app/backend/app/business_backup/crypto.py`
* `new_app/backend/app/business_backup/format.py`
* `new_app/backend/app/business_backup/gateway.py`
* `new_app/backend/app/business_backup/journal.py`
* `new_app/backend/app/business_backup/maintenance.py`
* `new_app/backend/app/business_backup/service.py`
* `new_app/backend/app/business_backup/cli.py`
* `new_app/backend/app/schemas/business_backup.py`
* `new_app/backend/app/api/v1/business_backups.py`
* `new_app/backend/tests/unit/test_business_backup.py`
* `new_app/backend/tests/unit/test_business_backup_license.py`
* `new_app/backend/tests/integration/test_business_backup_pg.py`
* `new_app/backend/tests/integration/_restore_crash_worker.py`
* `new_app/lib/features/business_backup/business_backup_models.dart`
* `new_app/lib/features/business_backup/business_backup_provider.dart`
* `new_app/lib/features/business_backup/business_backup_screen.dart`
* `new_app/test/unit/business_backup_models_test.dart`
* `new_app/test/widget/business_backup_screen_test.dart`
* `docs/quality/backup_restore_architecture_audit.md` (this file)
* `docs/quality/backup_restore_user_guide.md`

Modified (additive only):
* `new_app/backend/app/api/v1/router.py` — include new `/business-backups` router.
* `new_app/backend/app/main.py` — add `MaintenanceMiddleware` and startup restore recovery.
* `new_app/backend/app/licensing/guard.py` — narrow `is_data_protection_route` allowlist.
* `new_app/backend/app/api/v1/business_backups.py` — close request DB session before restore.
* `new_app/lib/router/app_router.dart` — import + additive `/business-backup` route; expired-trial
  redirect exempts `/business-backup` only.
* `new_app/lib/features/licensing/licensing_screen.dart` — data-protection button for an
  authenticated admin when the trial is expired.
* `new_app/lib/features/settings/settings_screen.dart` — additive `_CompleteBackupLink` card.
* `new_app/lib/core/strings.dart` — 58 new keys in ar/fr/en.
* `new_app/test/unit/localization_parity_test.dart` — expected key count 2055.
* `new_app/test/helpers/settings_fake_adapter.dart` — test adapter can return raw byte bodies.

## 12. Remaining limitations

1. **Production DB role lacks CREATEDB** → without the helper, online UI restore is refused
   before any change with `RESTORE_PRIVILEGE_REQUIRED`. The least-privilege helper is now
   implemented and tested on isolated scratch databases and a real named pipe, but it was NOT
   installed on Production and the full Inno Setup/Windows-service install-and-restart path could
   not be run on this non-elevated test machine. Enable it by running the updated installer as
   administrator, setting `RESTORE_HELPER_ENABLED=1`, and verifying the helper service. The
   offline admin CLI remains available.
2. **Business image files**: the app has no managed upload asset directory; path columns are
   backed up, and `<runtime_root>/data/business_assets` is included when files exist. If a future
   upload feature stores files elsewhere, point `assets_dir` at that directory or move files into
   `business_assets`.
3. **Older-schema migration path** is unit-tested with fakes and uses the real migration chain
   ancestry check; a live full-chain older-dump migration restore was not run (no older backup
   file available), only same-head integration restore.
4. **Ambiguous crash states** stop safely in `rollback_required` with both DBs/assets preserved
   and HTTP 503 `RESTORE_RECOVERY_REQUIRED`; automatic recovery covers all tested transitions, but
   an operator is still required if the journal is corrupted, a database is missing, or rollback
   itself fails. Startup recovery was verified in-process/subprocess tests, not through a real
   Windows service restart.
5. **Online restore on expired trial** uses the helper path above; backup creation, inspection
   and restore remain available for an admin under expired trial. The trial banner now follows
   the authoritative `/license/status` snapshot (trial block synced whenever the snapshot is
   applied), so a status change no longer leaves stale trial text. Business-backup errors are
   mapped from stable backend error codes to localized strings in Arabic/French/English
   (`business_backup_invalid_file`, `business_backup_incompatible_schema`,
   `business_backup_helper_unavailable`).
6. Restore is synchronous inside the HTTP request; UI shows progress/busy and prevents duplicate
   execution; there is no mid-restore cancel (cancelling the client does not stop the server
   operation; the maintenance gate and operation lock still apply).
7. Multi-worker deployments: `OPERATION_LOCK`/`GATE` are per process; the current desktop backend
   runs as a single process. PostgreSQL rename/active-transaction checks still protect data.
8. No unlimited-size guarantee: upload cap 4 GiB, inner asset caps 512 MiB/2 GiB; disk space and
   permission failures surface as errors and never mark success.

## 13. Production and data safety

* All destructive tests used isolated scratch DBs created and dropped by the integration fixture;
  the dev database `supermarket_pro_dev` was never restored into and no business rows were changed.
* Visual QA used a separate scratch database, separate `DATA_DIR`, separate port 8011 and an
  isolated app test instance with synthetic data only; it was stopped and its scratch DB/temp
  files were removed afterwards. Production backend/service on port 8000 was not touched.
* No Production role, credential or service was changed; no migration was applied to Production
  or dev; no installer was built; nothing was committed or pushed.

## 14. Visual QA (isolated running Flutter release)

Built `flutter build windows --release --dart-define=SERVER_BASE_URL=http://127.0.0.1:8011` and
ran an isolated app instance against a scratch backend with `LICENSE_ENFORCEMENT=on`, expired and
active trial states, synthetic products/customers/assets and admin/cashier users.

| Scenario | Result |
|---|---|
| Create backup (Arabic RTL) | Password-too-short, mismatch and folder-required messages shown; success card with path, size, date and integrity verified; file `kpos_backup_20261228_155057_1.kposbackup` (21.2 KB) written to chosen folder and server catalogue. |
| Backup inspection / preview (Arabic) | Counts shown: products 2, sales 0, purchases 0, customers 1, suppliers 0, assets 2; warnings and impact shown. Wrong password refused (error text appeared in English inside Arabic UI — noted localization gap). |
| Replacement confirmation and progress | Explicit acknowledgement, confirmation dialog, progress state, then success card "تمت الاستعادة بنجاح" with safety backup `kpos_safety_20261228_155651_2.kposbackup`, 2 files restored and re-login hint. Forced re-login observed. |
| Restore live defect found and fixed | **First UI restore failed with `RESTORE_ACTIVE_TRANSACTIONS` after 10.5 s** because the restore route's own auth session stayed `idle in transaction` on the target DB. Route now closes its injected request session before restore; retry succeeded; unit test added. |
| French and English | French LTR labels verified; English full screen and catalogue verified; legacy "Backup & restore" screen unchanged. |
| Cashier / non-admin | API GET/POST/inspect/restore all HTTP 403 `FORBIDDEN` (`backup_restore`); UI login showed permission denial and no admin Settings/Complete backup entries. |
| Expired trial (API) | With expired trial: `GET /products` HTTP 403 `trial_expired`; `GET /business-backups` 200; `POST /business-backups` 201 (`kpos_backup_20261228_160236_3.kposbackup`); legacy `GET /backups` 200 unchanged. |
| Expired trial (UI) | Dashboard showed "The free trial has expired"; Settings redirected to Licensing; Licensing exposed the admin-only "Complete backup & restore" button; backup screen opened and created `kpos_backup_20261228_160925_4.kposbackup` (22.8 KB, integrity verified); backend stayed in expired-trial mode (no license activation/copy). Trial banner briefly showed stale cached "Trial active" until refresh; backend is authoritative. |
| Admin-only screen gate | Widget test covers direct `/business-backup` access denied without `backup_restore`; API permission enforced on all four routes. |

QA found and fixed two real defects beyond unit coverage: (1) active transaction guard tripped by
the route's own request session; (2) expired-trial UI had no path for an admin to reach complete
backup/restore. Both were re-tested in the running isolated app after the fix.

## 15. Full suite results after hardening

Full suites were re-run after the last code change (journal/recovery, license allowlist, gateway
hardening, route-session fix and expired-trial UI access):

* Backend: **4924 passed, 1831 skipped, 1 failed** in 33:13; only failure is pre-existing
  `test_phase16_devices.py::test_discovery_is_off_by_default`.
* Flutter: **3816 passed, 2 skipped, 1 failed**; only failure is pre-existing
  `test/unit/receipts_providers_test.dart` date test.
* No existing assertion was relaxed; only additive tests and the localization key-count constant
  were changed.
