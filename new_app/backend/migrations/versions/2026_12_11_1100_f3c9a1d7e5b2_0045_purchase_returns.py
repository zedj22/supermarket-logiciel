"""0045_purchase_returns

Revision ID: f3c9a1d7e5b2
Revises: b7d1c3e5f9a2 (0044_purchase_registers_payable)
Create Date: 2026-12-11

Adds the two append-only purchase-return tables. They store each partial
return against a received purchase without editing the original document.

No existing table or row is rewritten. Downgrade drops only these two new
tables.
"""

from typing import Union

import sqlalchemy as sa
from alembic import op

revision: str = "f3c9a1d7e5b2"
down_revision: Union[str, None] = "b7d1c3e5f9a2"  # type: ignore[assignment]
branch_labels: Union[str, list[str], None] = None  # type: ignore[assignment]
depends_on: Union[str, list[str], None] = None  # type: ignore[assignment]


def upgrade() -> None:
    op.create_table(
        "purchase_returns",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("return_number", sa.String(length=50), nullable=False),
        sa.Column("purchase_id", sa.Uuid(), nullable=False),
        sa.Column("supplier_id", sa.Uuid(), nullable=True),
        sa.Column("user_id", sa.Uuid(), nullable=True),
        sa.Column("reason", sa.String(length=50), nullable=True),
        sa.Column("subtotal", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column("total", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column(
            "payable_reduction",
            sa.Numeric(18, 3),
            server_default="0",
            nullable=False,
        ),
        sa.Column(
            "unapplied_amount",
            sa.Numeric(18, 3),
            server_default="0",
            nullable=False,
        ),
        sa.Column("note", sa.Text(), nullable=True),
        sa.Column("device_id", sa.String(length=100), nullable=True),
        sa.Column("client_request_id", sa.String(length=100), nullable=True),
        sa.Column(
            "return_date",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.Column("created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), server_default=sa.text("now()"), nullable=False),
        sa.Column("version", sa.Integer(), server_default="1", nullable=False),
        sa.ForeignKeyConstraint(["purchase_id"], ["purchases.id"], ondelete="RESTRICT"),
        sa.ForeignKeyConstraint(["supplier_id"], ["suppliers.id"], ondelete="SET NULL"),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"], ondelete="SET NULL"),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index("ix_purchase_returns_id", "purchase_returns", ["id"])
    op.create_index(
        "ix_purchase_returns_return_number",
        "purchase_returns",
        ["return_number"],
        unique=True,
    )
    op.create_index("ix_purchase_returns_purchase_id", "purchase_returns", ["purchase_id"])
    op.create_index("ix_purchase_returns_supplier_id", "purchase_returns", ["supplier_id"])
    op.create_index("ix_purchase_returns_return_date", "purchase_returns", ["return_date"])
    op.create_index(
        "ix_purchase_returns_client_request_id",
        "purchase_returns",
        ["client_request_id"],
        unique=True,
    )

    op.create_table(
        "purchase_return_lines",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("purchase_return_id", sa.Uuid(), nullable=False),
        sa.Column("purchase_line_id", sa.Uuid(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("variant_id", sa.Uuid(), nullable=True),
        sa.Column("product_name", sa.String(length=200), nullable=False),
        sa.Column("product_sku", sa.String(length=50), nullable=True),
        sa.Column("product_barcode", sa.String(length=50), nullable=True),
        sa.Column("product_unit", sa.String(length=20), nullable=False),
        sa.Column("purchase_unit_name", sa.String(length=50), nullable=True),
        sa.Column("unit_multiplier", sa.Numeric(18, 3), nullable=True),
        sa.Column("quantity", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column("quantity_base", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column("unit_cost", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column("line_total", sa.Numeric(18, 3), server_default="0", nullable=False),
        sa.Column("affects_inventory", sa.Boolean(), nullable=False, server_default=sa.text("true")),
        sa.Column("created_at", sa.DateTime(timezone=True), server_default=sa.text("now()"), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), server_default=sa.text("now()"), nullable=False),
        sa.ForeignKeyConstraint(["purchase_return_id"], ["purchase_returns.id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["purchase_line_id"], ["purchase_lines.id"], ondelete="RESTRICT"),
        sa.ForeignKeyConstraint(["product_id"], ["products.id"], ondelete="RESTRICT"),
        sa.ForeignKeyConstraint(["variant_id"], ["product_variants.id"], ondelete="RESTRICT"),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index("ix_purchase_return_lines_id", "purchase_return_lines", ["id"])
    op.create_index(
        "ix_purchase_return_lines_purchase_return_id",
        "purchase_return_lines",
        ["purchase_return_id"],
    )
    op.create_index(
        "ix_purchase_return_lines_purchase_line_id",
        "purchase_return_lines",
        ["purchase_line_id"],
    )
    op.create_index(
        "ix_purchase_return_lines_product_id",
        "purchase_return_lines",
        ["product_id"],
    )


def downgrade() -> None:
    op.drop_table("purchase_return_lines")
    op.drop_table("purchase_returns")
