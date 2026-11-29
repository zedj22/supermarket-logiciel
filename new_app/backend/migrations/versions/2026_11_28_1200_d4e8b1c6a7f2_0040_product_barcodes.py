"""0040_product_barcodes

Revision ID: d4e8b1c6a7f2
Revises: c4a9e2f7b183
Create Date: 2026-11-28

Multiple barcodes per product.

ONE new table, nothing existing touched:

product_barcodes
   product_id  UUID NOT NULL → products.id ON DELETE CASCADE
               (one product, many codes)
   barcode     VARCHAR(50) NOT NULL, UNIQUE INDEX — the same width and the
               same exact-match comparison `products.barcode` already uses,
               so one scan can never resolve to two products
   id / created_at / updated_at — the standard UUID + timestamp columns

Deliberately NOT changed:
   * products.barcode stays the PRIMARY barcode — existing rows, APIs,
     sale/invoice/purchase snapshots, price labels and imports keep reading
     the column they always read.
   * NO column is added to products and NO row is rewritten, so this
     revision preserves every existing product and its main barcode
     exactly as it is. The secondary set starts empty for every product.
   * NO comma-separated string: secondary codes are normalized rows.

Downgrade drops ONLY the table this revision added.
"""

import sqlalchemy as sa
from alembic import op

# revision identifiers, used by Alembic.
revision: str = "d4e8b1c6a7f2"
down_revision = "c4a9e2f7b183"
branch_labels = None
depends_on = None

UUID_PK_SERVER_DEFAULT = sa.text("gen_random_uuid()")


def upgrade() -> None:
    op.create_table(
        "product_barcodes",
        sa.Column(
            "product_id",
            sa.Uuid(),
            sa.ForeignKey("products.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("barcode", sa.String(length=50), nullable=False),
        sa.Column(
            "id",
            sa.Uuid(),
            server_default=UUID_PK_SERVER_DEFAULT,
            nullable=False,
        ),
        sa.Column(
            "created_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.Column(
            "updated_at",
            sa.DateTime(timezone=True),
            server_default=sa.text("now()"),
            nullable=False,
        ),
        sa.PrimaryKeyConstraint("id"),
    )
    op.create_index(
        op.f("ix_product_barcodes_id"), "product_barcodes", ["id"], unique=False
    )
    op.create_index(
        op.f("ix_product_barcodes_product_id"),
        "product_barcodes",
        ["product_id"],
        unique=False,
    )
    # UNIQUE (not merely indexed): two products may never share a code
    # that the POS would resolve with a single equality lookup.
    op.create_index(
        op.f("ix_product_barcodes_barcode"),
        "product_barcodes",
        ["barcode"],
        unique=True,
    )


def downgrade() -> None:
    op.drop_index(
        op.f("ix_product_barcodes_barcode"), table_name="product_barcodes"
    )
    op.drop_index(
        op.f("ix_product_barcodes_product_id"), table_name="product_barcodes"
    )
    op.drop_index(op.f("ix_product_barcodes_id"), table_name="product_barcodes")
    op.drop_table("product_barcodes")
