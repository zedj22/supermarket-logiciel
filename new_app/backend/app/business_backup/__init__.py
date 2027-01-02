"""KlickPOS complete business backup and cross-PC restore subsystem.

This is an isolated, additive module.  It does not change any existing
business workflow, calculation, permission or licensing rule.

Public entry points:

* :mod:`app.business_backup.format` — the documented ``.kposbackup``
  portable container (plaintext manifest + encrypted payload).
* :mod:`app.business_backup.crypto` — AES-256-GCM + Scrypt password
  encryption using the ``cryptography`` library.
* :mod:`app.business_backup.gateway` — PostgreSQL dump / isolated restore
  / verification primitives.
* :mod:`app.business_backup.service` — backup, inspect and safe restore.
* :mod:`app.business_backup.maintenance` — controlled maintenance gate.
"""
