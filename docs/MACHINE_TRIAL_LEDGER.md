# Machine-wide Free Trial Ledger — Prevent Trial Reset After Uninstall/Reinstall

Status: implemented (2027-01-01).

## Root cause

The Free Trial was recorded only in `<LICENSE_STATE_DIR>/trial.state`
(`<DATA_DIR>\license\trial.state`). `TrialManager.ensure_started()` created a
new 10-day trial with a fresh random `install_id` whenever that file did not
exist. Older installers deleted `<DATA_DIR>\license` on uninstall (and the
trial history had no other copy), so uninstall → reinstall produced a new
trial indefinitely. Deleting `trial.state` while the backend was stopped had
the same effect.

## Fix

A second, independent trial record now lives on a fixed machine-wide path
that does not depend on `DATA_DIR`, the installation tree or the database:

```
C:\ProgramData\KlickPOS\Licensing\
  hmac.key              per-machine HMAC key (DPAPI machine scope on Windows)
  trial-ledger.state    {v, install_id, first_launch_at, last_seen_at,
                         max_seen_at, trial_days, machine_id}
```

* `app/licensing/machine_ledger.py` — `MachineTrialLedger`, built on the
  existing `StateStore` (atomic write, HMAC-SHA256, DPAPI machine scope).
* `machine_id` is SHA-256 of the Windows `MachineGuid` only. A PC rename, a
  disk change or a Windows feature update does not change it. A ledger copied
  from another PC fails verification (and DPAPI cannot unseal it anyway).
* `TrialManager.from_settings()` attaches the ledger (the backend path). Rules:
  * `trial.state` missing, ledger present → the original trial is restored
    with the same `install_id` and `first_launch_at` (an expired trial stays
    expired). Never a new trial.
  * ledger missing, `trial.state` present → the existing trial is adopted
    into the ledger (upgrade from older builds).
  * both present → the earliest `first_launch_at` and the highest
    `max_seen_at` win; neither file can extend or restart the trial.
  * corrupted ledger or trial state, or a missing/replaced `hmac.key` →
    fail closed (no fresh trial; licensing returns 503 or refuses requests).
  * both files absent → genuinely new PC → one 10-day trial.
* Request path (`status()`) stays read-only and still treats a missing
  `trial.state` as "no usable trial" (fail closed); the startup path
  (`ensure_started()`, lifespan) restores from the ledger.
* The ledger holds no paid license data: `license.state` and the Lifetime
  activation stay in `<DATA_DIR>\license` and are untouched by this change.
* Backward compatible: existing installations adopt their current trial on
  first start after upgrade; existing Lifetime licenses, activated keys,
  database, backups and restore behavior are unchanged.

## Installer

* `installer/setup.iss` — creates `{commonappdata}\KlickPOS\Licensing`
  (PRODUCTION); REHEARSAL pins `MACHINE_LICENSE_LEDGER_DIR` inside the
  isolated rehearsal root so rehearsal never touches the live machine ledger.
  Ordinary uninstall deletes only `{app}` (program files) and logs that the
  machine ledger is preserved.
* `new_app/backend/winsw/grant_data_dir_acl.ps1` — applies a protected DACL
  to the ledger directory: inheritance removed; SYSTEM and Administrators
  Full; the service account Modify; no ordinary users.
* `installer/INSTALL_NOTES.txt` — documents one trial per PC and ledger
  preservation.

## Configuration

`MACHINE_LICENSE_LEDGER_DIR` (default empty):
* Windows → `%ProgramData%\KlickPOS\Licensing`
* other platforms (development/tests) → `<backend>\data\machine-licensing`
* tests/conftest redirects it to a per-test temporary directory.

## Honest limitations

A local administrator can delete the whole ledger directory, edit and
re-seal state with DPAPI, or patch the backend. This is the same accepted
boundary as the rest of the offline licensing design. No hardware change is
required for protection, and no internet access is used.

## Tests

`new_app/backend/tests/unit/test_trial_machine_ledger.py` covers first trial,
reinstall, uninstall, repair, upgrade, reboot, expiry, clock rollback,
corrupt/missing state, HMAC key loss/replacement, machine mismatch, Lifetime
license, database restore, restore helper, new device, and MachineGuid-only
binding.
