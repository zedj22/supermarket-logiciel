"""0042_purchase_line_selling_price

Revision ID: c1f4a9d7b2e6
Revises: a8c3f5d21e64 (0041_release_archived_product_barcodes)
Create Date: 2026-11-30

Adds ``purchase_lines.selling_price`` — NUMERIC(18, 3), NULLABLE.

The purchase line dialog offers the product's current BASE selling price
and lets the operator change it. That value is a REQUEST, not part of the
purchase valuation:

* it is stored with the line so a saved draft keeps the operator's
  intended price until it is received (and so a held draft cannot retarget
  a different product's price);
* it is applied to ``products.price`` ONLY when the document is
  received, inside the same transaction as stock/PMP/payable posting;
* it documents, per historical line, which selling price accompanied that
  purchase (older rows stay NULL — no value is ever invented).

ADDITIVE ONLY: one nullable column, no default, no backfill, no data
rewrite. Every existing purchase, sale, stock row and price keeps its
current value, and pre-existing lines simply report "no recorded selling
price". Downgrade drops ONLY this column.
"""

from typing import Union

import sqlalchemy as sa
from alembic import op

# revision identifiers, used by Alembic.
revision: str = "c1f4a9d7b2e6"
down_revision: Union[str, None] = "a8c3f5d21e64"  # type: ignore[assignment]
branch_labels: Union[str, list[str], None] = None  # type: ignore[assignment]
depends_on: Union[str, list[str], None] = None  # type: ignore[assignment]


def upgrade() -> None:
    op.add_column(
        "purchase_lines",
        sa.Column("selling_price", sa.Numeric(18, 3), nullable=True),
    )


def downgrade() -> None:
    op.drop_column("purchase_lines", "selling_price")
