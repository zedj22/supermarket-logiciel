# `test_settings_receipt_print_mode` — 12 failures: cause and resolution

Status: **resolved in the test harness. No application change.**

## Symptom

`pytest tests/unit/test_settings_receipt_print_mode.py` failed 12 of 12 tests
with the same traceback:

```
app\api\dependencies.py:89: in get_current_user
    raise UnauthorizedError(message="Missing authentication token")
E   app.core.exceptions.UnauthorizedError: Missing authentication token
```

Every test, including `test_defaults_are_disabled_and_zero` (a plain `GET`)
and the two validation tests that expect `422`, died before the route body
ran.

## Root cause — FastAPI 0.141.1 include behaviour, not the endpoint

The file builds its own `FastAPI()` app and stubs auth out of it:

```python
app = FastAPI()
app.include_router(settings_router, prefix=SETTINGS_URL)
for route in app.routes:                       # <-- the defect
    for dep in getattr(getattr(route, "dependant", None), "dependencies", []):
        app.dependency_overrides[dep.call] = lambda: _Admin()
```

FastAPI 0.140+ includes a router **lazily**. `app.routes` no longer holds the
expanded `APIRoute` objects; it holds a single `_IncludedRouter` proxy. Proof,
printed on this machine with the pinned version (fastapi **0.141.1**,
Python 3.10.11, SQLAlchemy 2.0.54):

```
ROUTE /openapi.json          dependant? False
ROUTE /docs                  dependant? False
ROUTE /docs/oauth2-redirect  dependant? False
ROUTE /redoc                 dependant? False
ROUTE _IncludedRouter(original_router=<fastapi.routing.APIRouter ...>,
      include_context=..., _effective_candidates=[], ...)   dependant? False
```

So the loop over `app.routes` found **no** `dependant`, registered **zero**
overrides, and `get_current_user` ran for real. `_Admin` never reached the
route. The router object itself still owns its `APIRoute`s, which is why every
other test file (`tests/unit/test_settings.py`, which uses the real login
flow) was unaffected.

Evidence that this is a harness defect and not a behaviour defect:

* the same assertions pass against the real login flow in
  `tests/unit/test_settings.py` (`GET`/`PUT /api/v1/settings`, partial update,
  `422` for unknown keys);
* the production endpoint code (`app/api/v1/settings.py`) was not touched;
* the failure is `401`-before-validation for *every* route of the file, which
  no endpoint logic can produce;
* after the one-line target change, the same 12 tests pass unchanged.

## Resolution

`tests/unit/test_settings_receipt_print_mode.py`, `api` fixture: iterate
`settings_router.routes` instead of `app.routes`. All assertions, the
parametrised modes and the `422` expectations are unchanged — nothing was
weakened or skipped.

```
51 passed, 1 warning in 134.33s
```

(that run also covers `test_license_acl.py`, `test_installer_acl.py` and
`test_backup_acl.py`).

## Consequence for the installer work

The release build is unaffected: the failure was in a test fixture only, and
`app/api/v1/settings.py`, `app/services/settings.py` and the
`receipt_print_mode` migration `0042`/`0039`/`0038` behave exactly as before.
