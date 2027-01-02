# User Guide — Complete Business Backup and Restore (`.kposbackup`)

This guide explains how to protect all KlickPOS business data in one portable, encrypted file and
how to restore it on the same PC or on a new PC, independently of license activation.

> **Important**
> * Keep the backup password safe. There is **no password recovery**: without the password the
>   encrypted file cannot be opened by anyone, including KlickPOS.
> * Restore **replaces all business data** on the destination PC. It is never a merge.
> * The backup does **not** transfer the license. The destination PC keeps its own license/trial
>   and activates through the normal licensing process.

---

## 1. What is inside a `.kposbackup` file?

One encrypted file containing:

* **All business data:** products, categories, barcodes, variants, selling/purchase units,
  packaging, packs, favorites, promotions; sales, lines, payments, held sales, returns, refunds,
  receipts/invoices and invoice documents; purchases, lines, purchase returns; customers, debts,
  suppliers and ledgers; inventory movements; expenses; cash/operations settings (`app_settings`);
  loyalty records; zakat records; users, roles, permissions and audit history.
* **Business files:** files in the managed business assets folder (product images/documents when
  present), with names, relative paths, sizes and checksums.
* **Verification data:** schema revision, row counts, row fingerprints, foreign keys, sequences
  and checksums, used to prove the restored data is complete and intact.

Deliberately **not** included: license activation, device fingerprint, license tokens/secrets,
login sessions (`auth_sessions`), paired-device identities (`devices`), `.env`, database
credentials, logs, caches and machine-specific settings. After a restore, users log in again and
destination devices are paired again as usual.

## 2. Create a backup (same PC or before moving to a new PC)

1. Open **Settings** → **Complete backup & restore** (visible to administrators with the backup
   permission).
2. In **Create complete backup**:
   * Enter an optional description (for example `Before moving to shop PC 2`).
   * Enter a password of at least 8 characters and type it again to confirm.
   * Choose a **destination folder** (for example a USB drive or a synced folder).
3. Click **Create backup** and wait for the progress indicator to finish. Keep KlickPOS open.
   You can keep selling during the backup; it reads a consistent snapshot and does not block POS.
4. When finished, the screen shows:
   * saved file path,
   * file size,
   * creation date and time,
   * confirmation that integrity was verified.

The file is named `kpos_backup_YYYYMMDD_HHMMSS_<id>.kposbackup`. Copy it with any file manager
to a USB drive, external disk or another PC. A copy of the file is also kept in the server backup
folder and listed under **Complete backups** on the screen.

### Password requirements

* Minimum 8 characters for a new backup (longer passphrases are better).
* Use a password you can remember or store in a password manager. Because encryption is
  authenticated and the key comes only from the password, a lost password means the file is
  permanently unreadable.

## 3. Restore on the same PC

1. Go to **Settings** → **Complete backup & restore** → **Restore from backup file**.
2. Click **Select backup file** and choose the `.kposbackup` file.
3. Enter the backup password.
4. Click **Verify backup**. KlickPOS decrypts and verifies the file **without changing anything**
   and shows a preview: source application version, backup date, business name, number of
   products, sales, purchases, customers, suppliers and business files, plus the restore impact.
   If the backup needs a schema upgrade, a note is shown.
5. Read the warning. Tick **I understand the current business data will be replaced**.
6. Click **Restore backup**, then confirm in the dialog.

During the restore the system enters a short maintenance state; other operations are refused
with a “try again shortly” message and no new sales can start. When it finishes, the screen shows
success, the **safety backup** filename and the number of restored files. You may need to log in
again.

## 4. Transfer to another PC (cross-PC)

1. On the old PC, create the backup as in section 2 and copy the `.kposbackup` file to a USB
   drive.
2. On the new PC, install KlickPOS normally and start it (the new installation starts in its own
   trial/license process; no license is copied from the old PC).
3. Sign in as an administrator on the new PC.
4. Open **Settings** → **Complete backup & restore** and follow section 3 using the file from the
   USB drive.
5. After the restore, log in again if asked, check products, sales, purchases, customers,
   suppliers and reports, and activate the license on the new PC through the normal licensing
   screen if needed.

The old PC's license state is never copied. The destination PC's license/trial remains its own.
Complete backup inspection and restore are data-protection actions: an administrator with the
backup permission can use them with an active license, an expired trial or missing activation.
Restoring does not activate the destination license; it stays in its own trial/license state.
Ordinary business screens remain locked when the trial is expired.

## 5. What happens during a restore (safety)

The restore is designed so that a failure never leaves the destination damaged or half restored:

1. Your password and the file are verified **before** anything changes.
2. A verified **safety backup** of the current destination data is created automatically. If it
   cannot be created, the restore stops.
3. The backup is restored into a separate temporary database and fully checked (schema version,
   every required table, row counts, row fingerprints, foreign keys, sequences, excluded
   machine/session tables empty).
4. Only after all checks pass is the temporary database switched in. If the switch or the
   post-switch check fails, the original database is put back.
5. Business files are swapped in with the previous folder kept aside; a failure rolls back both
   files and database.

Each critical restore step is recorded in an atomic restore journal (`restore_journal.json` in
the server backup folder). If the backend stops unexpectedly during a restore, startup recovery
runs before business requests are accepted and puts the original database and original business
files back automatically (idempotent; safe to retry). If the state is ambiguous or automatic
rollback fails, KlickPOS keeps both databases and both file copies, stops normal operation with
HTTP 503 `RESTORE_RECOVERY_REQUIRED` and reports the diagnostic for administrator recovery.

The previous database (`kpos_prev_<token>`) and the safety backup file are kept after a
successful restore so an administrator can recover manually if ever needed. They are not deleted
automatically, and the previous database is never removed unless the new one was fully verified
and operator retention allows it.

## 6. Compatibility rules

* **Same version / same schema:** restores directly.
* **Older compatible version:** allowed when the backup's schema revision is in this
  application's migration history; the schema is upgraded automatically in the temporary
  database during restore. Never downgraded.
* **Newer application / newer backup format:** refused with a clear message. Update KlickPOS on
  the destination PC and try again.
* **Missing migration path or unknown schema revision:** refused without changing anything.

## 7. Recovery procedures

### The restore failed

Nothing was replaced (or the original was put back automatically). Read the message and try
again or contact support. Check that the file is not corrupted and the password is correct.

### The app is unusable after an unexpected interruption

Restart KlickPOS normally first: startup recovery resolves journaled restore states and restores
the original database/files before serving business requests. If normal operation is still
stopped with `RESTORE_RECOVERY_REQUIRED`, read the diagnostic in the health/error message and ask
an administrator to check the PostgreSQL databases and the asset folders. Both databases and
both file copies are deliberately preserved in this state — do not delete them. A verified safety
backup file (`kpos_safety_...kposbackup`) is also kept in the backup folder and can be restored
with the same password. When the state is unambiguous, the recovery service marks the journal
`rolled_back`; when it is ambiguous, an administrator must resolve it and restart the backend.

### Forgot the backup password

Recovery is impossible by design. Use another backup file or the safety backup (which uses the
same password used for that restore).

### Restore refused because of database permissions

Klick POS can use a local least-privilege **restore helper** service (`KlickPOSRestoreHelper`).
The helper exposes only a local named pipe and performs the fixed, isolated restore database
operations for the application role without giving that role `CREATEDB`. The installer
configures it automatically; the backend only uses it when `RESTORE_HELPER_ENABLED=1` and its
protected client configuration is present. If the helper is unavailable or its identity cannot
be verified, the restore is refused **before any change** with a clear message.

Without the helper, an administrator can run the offline restore tool during a maintenance
window (stop the KlickPOS service, then run the `app.business_backup.cli` restore command with an
administrator database account, then start the service). When using a superuser account offline,
make sure the backend database account can still access the restored data.

## 8. Common errors

| Message / situation | Meaning and action |
|---|---|
| “Invalid file or wrong password” | The password is wrong or the file is damaged. Check the password; try another copy of the file. |
| “This backup is not compatible with this application version” | Backup made by a newer schema or unknown revision. Update KlickPOS, then retry. |
| “The backup could not be restored into the isolated database and verified…” | The archive failed verification or the SQL restore failed. Destination unchanged. Try another backup. |
| “A business transaction is still in progress; the restore did not start.” | A sale or other operation was active. Close ongoing operations and retry. |
| “Active business requests did not finish; the restore did not start.” | The system was too busy to enter maintenance. Retry after a moment. |
| “The database account used by the backend cannot create the isolated temporary database…” | See section 7 (permissions). Nothing was changed. |
| “Another backup or restore operation is already running.” | Wait for the current operation to finish. |
| Connection error | The backend is unreachable. Check that KlickPOS is running and retry. |
| Insufficient disk space / permission denied on folder | Free space or choose a writable folder; no backup is marked successful. |

## 9. Important warnings

* Restore is a **full replacement**. Any data entered on the destination PC after the backup was
  created is overwritten. The automatic safety backup preserves it for manual recovery.
* Do not edit, rename or truncate `.kposbackup` files; any change breaks authenticated
  encryption and the file will be refused.
* Do not copy license files, `.env` or database credentials between PCs; they are not part of the
  backup and each PC keeps its own.
* Do not attempt to restore while a sale/purchase/invoice operation is running.
* Keep at least one recent backup on a separate physical device.
* If you use external product image files, make sure they live in the managed business assets
  folder so they are included in the backup.
