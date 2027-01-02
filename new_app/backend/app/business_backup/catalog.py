"""Data inventory for the complete backup subsystem.

The classification below is the machine-readable version of
``docs/quality/backup_restore_architecture_audit.md``.

Every table in the current schema is classified.  A test asserts that
every SQLAlchemy table is covered, so a new table cannot be silently
omitted from the backup review.
"""

from __future__ import annotations

#: Tables whose DATA is business data and is fully backed up.
BUSINESS_TABLES: tuple[str, ...] = (
    "app_settings",
    "audit_logs",
    "categories",
    "customers",
    "debt_ledger_entries",
    "expenses",
    "inventory_movements",
    "invoice_clients",
    "invoice_document_counters",
    "invoice_document_lines",
    "invoice_documents",
    "loyalty_accounts",
    "loyalty_ledger_entries",
    "loyalty_settings",
    "pack_items",
    "packs",
    "permissions",
    "pos_holds",
    "product_barcodes",
    "product_favorites",
    "product_purchase_units",
    "product_selling_units",
    "product_stock_packages",
    "product_variants",
    "products",
    "promotion_products",
    "promotions",
    "purchase_lines",
    "purchase_return_lines",
    "purchase_returns",
    "purchases",
    "return_lines",
    "returns",
    "role_permissions",
    "roles",
    "sale_lines",
    "sale_payments",
    "sales",
    "supplier_ledger_entries",
    "suppliers",
    "user_roles",
    "users",
    "zakat_calculations",
    "zakat_payments",
)

#: Tables whose SCHEMA is backed up but whose DATA is machine/credential
#: bound and deliberately excluded from the dump:
#:
#: * ``auth_sessions`` — active authentication token fingerprints.  A
#:   restored install must never inherit live sessions; users log in again.
#: * ``devices`` — paired LAN machine identities and device token hashes.
#:   The destination PC pairs its own devices through the existing flow.
EXCLUDED_DATA_TABLES: tuple[str, ...] = ("auth_sessions", "devices")

#: Tables expected after a same-schema restore.
REQUIRED_TABLES: tuple[str, ...] = BUSINESS_TABLES + EXCLUDED_DATA_TABLES + (
    "alembic_version",
)

#: Manifest business-count keys shown in the restore preview.
PREVIEW_TABLES: tuple[tuple[str, str], ...] = (
    ("products", "products"),
    ("sales", "sales"),
    ("purchases", "purchases"),
    ("customers", "customers"),
    ("suppliers", "suppliers"),
    ("returns", "returns"),
    ("purchase_returns", "purchase_returns"),
    ("inventory_movements", "inventory_movements"),
    ("expenses", "expenses"),
    ("invoice_documents", "invoice_documents"),
)

#: Tables whose data must not appear in a backup file at all (defence in
#: depth check used by tests on the decrypted dump).
_NEVER_IN_DUMP_ROWS = {
    "auth_sessions": ("INSERT INTO public.auth_sessions", "COPY public.auth_sessions"),
    "devices": ("INSERT INTO public.devices", "COPY public.devices"),
}


def is_excluded_data_table(table: str) -> bool:
    return table in EXCLUDED_DATA_TABLES
