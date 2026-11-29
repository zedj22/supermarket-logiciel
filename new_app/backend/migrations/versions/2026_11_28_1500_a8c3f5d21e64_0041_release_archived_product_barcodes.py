"""0041_release_archived_product_barcodes

Data-only cleanup for the multiple-barcode feature.

`DELETE /api/v1/products/{id}` is a soft archive (the product row and its
history are preserved). Before this revision, archiving left the product's
main barcode in ``products.barcode`` and its secondary rows in
``product_barcodes``. Both columns are GLOBALLY unique, and the POS lookup
already filters archived products, so those values could never be reused by
a new article — re-creating a deleted product failed with
"Product with this barcode already exists".

New archives release their codes inside the archive transaction. This
revision applies the same rule to products that were archived before the
fix: their secondary rows are removed and their main barcode is cleared.
No active product, sale, invoice, purchase, or inventory row is touched
(historical lines snapshot the barcode text they were created with).

Revision ID: a8c3f5d21e64
Revises: d4e8b1c6a7f2
Create Date: 2026-11-28 15:00:00
"""

from __future__ import annotations

from alembic import op

revision = "a8c3f5d21e64"
down_revision = "d4e8b1c6a7f2"
branch_labels = None
depends_on = None


def upgrade() -> None:
    # Secondary codes of archived products: the rows exist only to make the
    # product scannable, and an archived product is not scannable.
    op.execute(
        "DELETE FROM product_barcodes WHERE product_id IN ("
        "SELECT id FROM products WHERE archived_at IS NOT NULL)"
    )
    # Main barcode: release the globally unique value.
    op.execute(
        "UPDATE products SET barcode = NULL "
        "WHERE archived_at IS NOT NULL AND barcode IS NOT NULL"
    )


def downgrade() -> None:
    # Irreversible by design: the released code values were not copied
    # anywhere, and restoring them would re-block barcodes that may already
    # belong to newer products. Schema is unchanged, so there is nothing to
    # undo structurally.
    pass
