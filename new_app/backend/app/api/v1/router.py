"""API v1 router.

Central router that includes all feature-specific sub-routers.
Each feature module adds its router here.

Phase 16: the router carries the **device guard** as a router-level
dependency, so it runs before every endpoint's own dependencies on every
route below (including ones added later). It is a no-op unless
``LAN_MODE=1``.

Phase 17 §17.7: the router also carries the **app-wide rate-limit backstop**
(per client IP), which is the roadmap Phase 3 "Rate limiting" control that
D-08 deferred to this security pass.

Phase L0: the router additionally carries the **license guard** as the
last router-level dependency, so it runs after rate limiting and the
device guard on every route below (pairing errors are never masked by
licensing ones). It is a complete no-op unless
``LICENSE_ENFORCEMENT != "off"``. With ``=trial`` (Phase L1) the guard
enforces the Free Trial engine (expired installs get HTTP 403
``trial_expired``), and with ``=on`` (Phase L2-B) the combined decision
admits either a valid Lifetime license or an active trial; without one,
expired/missing state is HTTP 403 ``trial_expired`` /
``license_required`` and unverifiable state HTTP 503
``license_status_unavailable``.
"""

from fastapi import APIRouter, Depends

from app.api.device_guard import device_guard
from app.api.v1.audit import router as audit_router
from app.api.v1.auth import router as auth_router
from app.api.v1.backups import router as backups_router
from app.api.v1.business_backups import router as business_backups_router
from app.api.v1.categories import router as categories_router
from app.api.v1.customers import router as customers_router
from app.api.v1.dashboard import dashboard_router
from app.api.v1.debts import router as debts_router
from app.api.v1.devices import router as devices_router
from app.api.v1.expenses import router as expenses_router
from app.api.v1.exports import router as exports_router
from app.api.v1.factures import router as factures_router
from app.api.v1.hardware import router as hardware_router
from app.api.v1.health import router as health_router
from app.api.v1.inventory import router as inventory_router
from app.api.v1.invoice_clients import router as invoice_clients_router
from app.api.v1.license import router as license_router
from app.api.v1.loyalty import router as loyalty_router
from app.api.v1.packs import router as packs_router
from app.api.v1.pos import pos_router, sales_router
from app.api.v1.print import router as print_router
from app.api.v1.product_transfer import router as product_transfer_router
from app.api.v1.products import router as products_router
from app.api.v1.promotions import router as promotions_router
from app.api.v1.purchases import router as purchases_router
from app.api.v1.reports import reports_router
from app.api.v1.returns import router as returns_router
from app.api.v1.settings import router as settings_router
from app.api.v1.storage import router as storage_router
from app.api.v1.suppliers import router as suppliers_router
from app.api.v1.system import router as system_router
from app.api.v1.users import router as users_router
from app.api.v1.zakat import router as zakat_router
from app.core.rate_limit import api_rate_guard
from app.licensing.guard import license_guard

api_router = APIRouter(
    dependencies=[
        Depends(api_rate_guard),
        Depends(device_guard),
        Depends(license_guard),
    ]
)

api_router.include_router(health_router, tags=["health"])
api_router.include_router(system_router, tags=["system"])
api_router.include_router(auth_router, prefix="/auth", tags=["auth"])
api_router.include_router(users_router, prefix="/users", tags=["users"])
# Product transfer (import/export) MUST be included before products_router:
# FastAPI matches routes in declaration order, and products_router has a
# /{product_id} catch-all that would otherwise swallow /import and /export.
api_router.include_router(
    product_transfer_router, prefix="/products", tags=["products"]
)
api_router.include_router(products_router, prefix="/products", tags=["products"])
api_router.include_router(promotions_router, prefix="/promotions", tags=["promotions"])
api_router.include_router(packs_router, prefix="/packs", tags=["packs"])
api_router.include_router(categories_router, prefix="/categories", tags=["categories"])
api_router.include_router(customers_router, prefix="/customers", tags=["customers"])
api_router.include_router(loyalty_router, prefix="/loyalty", tags=["loyalty"])
api_router.include_router(suppliers_router, prefix="/suppliers", tags=["suppliers"])
api_router.include_router(debts_router, prefix="/debts", tags=["debts"])
api_router.include_router(factures_router, prefix="/factures", tags=["factures"])
api_router.include_router(
    invoice_clients_router, prefix="/invoice-clients", tags=["invoice-clients"]
)
# Phase L2-A: Lifetime licensing (activation request / activate / status).
# Pre-login surface already covered by the license-guard allowlist.
api_router.include_router(license_router, prefix="/license", tags=["license"])
api_router.include_router(expenses_router, prefix="/expenses", tags=["expenses"])
api_router.include_router(inventory_router, prefix="/inventory", tags=["inventory"])
api_router.include_router(sales_router, prefix="/sales", tags=["sales"])
api_router.include_router(purchases_router, prefix="/purchases", tags=["purchases"])
api_router.include_router(returns_router, prefix="/returns", tags=["returns"])
api_router.include_router(reports_router, prefix="/reports", tags=["reports"])
api_router.include_router(exports_router, prefix="/exports", tags=["exports"])
api_router.include_router(print_router, prefix="/print", tags=["print"])
api_router.include_router(dashboard_router, prefix="/dashboard", tags=["dashboard"])
api_router.include_router(pos_router, prefix="/pos", tags=["pos"])
api_router.include_router(devices_router, prefix="/devices", tags=["devices"])
# Objective 3: server-PC hardware discovery (printers/scanners/USB/COM).
# Distinct from /devices above, which is the LAN pairing registry.
api_router.include_router(hardware_router, prefix="/hardware", tags=["hardware"])
api_router.include_router(audit_router, prefix="/audit", tags=["audit"])
api_router.include_router(settings_router, prefix="/settings", tags=["settings"])
api_router.include_router(backups_router, prefix="/backups", tags=["backups"])
# Complete business backup / cross-PC restore (.kposbackup) — isolated
# additive surface; the existing /backups routes above are unchanged.
api_router.include_router(
    business_backups_router,
    prefix="/business-backups",
    tags=["business-backups"],
)
api_router.include_router(storage_router, prefix="/storage", tags=["storage"])
api_router.include_router(zakat_router, prefix="/zakat", tags=["zakat"])
