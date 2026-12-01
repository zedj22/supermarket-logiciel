"""0043_purchase_line_affects_inventory

Revision ID: e2a7c4b9d183
Revises: c1f4a9d7b2e6 (0042_purchase_line_selling_price)
Create Date: 2026-12-01

Adds ``purchase_lines.affects_inventory`` — BOOLEAN NOT NULL, default TRUE.

A purchase invoice may now contain lines that exist only for the financial
record: a product already in the catalog is bought (or its cost is
regularised) without adding anything to stock — e.g. quantities were
already counted in, or the invoice is a costing document. Each line carries
its own switch:

* TRUE  — the receipt adds the line's base quantity to stock, writes the
          PURCHASE movement, recomputes PMP and updates the nominal cost
          (the pre-0043 behaviour);
* FALSE — the line keeps its quantity, unit cost and line total in the
          invoice, the history and the payable, but receipt writes no stock
          movement, changes no quantity, no PMP, no valuation and no
          nominal cost. Cancellation reverses nothing for it.

The server enforces the switch at posting time (``InventoryService
.receive_purchase`` / ``reverse_purchase`` skip FALSE lines); it is not a
UI-only flag.

ADDITIVE AND BACKWARD COMPATIBLE: one column with a TRUE default, so every
existing purchase line keeps exactly the behaviour it had — no backfill, no
data rewrite, no historical purchase touched, no stock or valuation
recalculated. Downgrade drops ONLY this column (the financial lines remain
as ordinary purchase lines).
"""

from typing import Union

import sqlalchemy as sa
from alembic import op

# revision identifiers, used by Alembic.
revision: str = "e2a7c4b9d183"
down_revision: Union[str, None] = "c1f4a9d7b2e6"  # type: ignore[assignment]
branch_labels: Union[str, list[str], None] = None  # type: ignore[assignment]
depends_on: Union[str, list[str], None] = None  # type: ignore[assignment]


def upgrade() -> None:
    op.add_column(
        "purchase_lines",
        sa.Column(
            "affects_inventory",
            sa.Boolean(),
            nullable=False,
            server_default=sa.text("true"),
        ),
    )


def downgrade() -> None:
    op.drop_column("purchase_lines", "affects_inventory")
