"""0044_purchase_registers_payable

Revision ID: b7d1c3e5f9a2
Revises: e2a7c4b9d183 (0043_purchase_line_affects_inventory)
Create Date: 2026-12-01

Adds ``purchases.registers_payable`` — BOOLEAN NOT NULL, default TRUE.

A purchase invoice may now state, explicitly, that its unpaid remainder must
NOT become a supplier payable:

* TRUE  — the pre-0044 behaviour: receipt books ``total - paid`` as a
          supplier payable with a ``purchase`` ledger entry;
* FALSE — the invoice keeps its full total, its paid amount and its
          remaining amount (they are document facts and never rewritten),
          but receipt books NO payable for it. The ledger is left untouched.

ADDITIVE AND BACKWARD COMPATIBLE: one column with a TRUE default, so every
existing purchase keeps exactly the accounting it already had — no backfill,
no data rewrite, no supplier balance recalculated, no historical document
touched. Downgrade drops ONLY this column (the documents remain as ordinary
purchases whose payable was handled the old way).
"""

from typing import Union

import sqlalchemy as sa
from alembic import op

# revision identifiers, used by Alembic.
revision: str = "b7d1c3e5f9a2"
down_revision: Union[str, None] = "e2a7c4b9d183"  # type: ignore[assignment]
branch_labels: Union[str, list[str], None] = None  # type: ignore[assignment]
depends_on: Union[str, list[str], None] = None  # type: ignore[assignment]


def upgrade() -> None:
    op.add_column(
        "purchases",
        sa.Column(
            "registers_payable",
            sa.Boolean(),
            nullable=False,
            server_default=sa.text("true"),
        ),
    )


def downgrade() -> None:
    op.drop_column("purchases", "registers_payable")
