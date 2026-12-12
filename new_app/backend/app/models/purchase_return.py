"""Purchase return documents: partial returns against a received purchase.

Tables: purchase_returns, purchase_return_lines

A purchase return never edits or deletes the original purchase. Each
document snapshots the returned lines and quantities, restores nothing to
the supplier ledger beyond the purchase's still-unpaid amount, and posts a
stock decrease through the inventory movement journal.
"""

import uuid
from datetime import datetime

from sqlalchemy import DateTime, ForeignKey, Numeric, String, Text, func
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.db.base import (
    DocumentModel,
    TimestampMixin,
    UUIDMixin,
    Base,
    numeric_money,
    numeric_quantity,
)


class PurchaseReturn(DocumentModel):
    """One partial purchase-return document."""

    __tablename__ = "purchase_returns"

    return_number: Mapped[str] = mapped_column(
        String(50), nullable=False, unique=True, index=True
    )
    purchase_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("purchases.id", ondelete="RESTRICT"),
        nullable=False,
        index=True,
    )
    supplier_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("suppliers.id", ondelete="SET NULL"),
        nullable=True,
        index=True,
    )
    user_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL"),
        nullable=True,
    )
    reason: Mapped[str | None] = mapped_column(String(50), nullable=True)
    subtotal: Mapped[float] = numeric_money()
    total: Mapped[float] = numeric_money()
    #: Part of ``total`` posted against the supplier payable. This is the
    #: only part the current accounting model can settle.
    payable_reduction: Mapped[float] = mapped_column(
        Numeric(18, 3), nullable=False, server_default="0"
    )
    #: Part of ``total`` the current model cannot settle (a paid purchase,
    #: no supplier, or no registered payable). It stays explicit on the
    #: document; no supplier credit/refund account is invented.
    unapplied_amount: Mapped[float] = mapped_column(
        Numeric(18, 3), nullable=False, server_default="0"
    )
    note: Mapped[str | None] = mapped_column(Text)
    device_id: Mapped[str | None] = mapped_column(String(100))
    client_request_id: Mapped[str | None] = mapped_column(
        String(100), unique=True, index=True, nullable=True
    )
    return_date: Mapped[datetime] = mapped_column(
        DateTime(timezone=True),
        nullable=False,
        server_default=func.now(),
        index=True,
    )

    purchase: Mapped["Purchase"] = relationship(  # noqa: F821
        "Purchase", lazy="selectin"
    )
    supplier: Mapped["Supplier | None"] = relationship(  # noqa: F821
        "Supplier", lazy="selectin"
    )
    user: Mapped["User | None"] = relationship(  # noqa: F821
        "User", lazy="selectin"
    )
    lines: Mapped[list["PurchaseReturnLine"]] = relationship(
        "PurchaseReturnLine",
        back_populates="return_doc",
        cascade="all, delete-orphan",
        lazy="selectin",
    )


class PurchaseReturnLine(Base, UUIDMixin, TimestampMixin):
    """Returned quantity snapshot for one original purchase line."""

    __tablename__ = "purchase_return_lines"

    purchase_return_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("purchase_returns.id", ondelete="CASCADE"),
        nullable=False,
        index=True,
    )
    purchase_line_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("purchase_lines.id", ondelete="RESTRICT"),
        nullable=False,
        index=True,
    )
    product_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("products.id", ondelete="RESTRICT"),
        nullable=False,
        index=True,
    )
    variant_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("product_variants.id", ondelete="RESTRICT"),
        nullable=True,
        index=True,
    )

    product_name: Mapped[str] = mapped_column(String(200), nullable=False)
    product_sku: Mapped[str | None] = mapped_column(String(50))
    product_barcode: Mapped[str | None] = mapped_column(String(50))
    product_unit: Mapped[str] = mapped_column(String(20), nullable=False)
    purchase_unit_name: Mapped[str | None] = mapped_column(String(50))
    unit_multiplier: Mapped[float | None] = mapped_column(
        Numeric(18, 3), nullable=True
    )
    quantity: Mapped[float] = numeric_quantity()
    quantity_base: Mapped[float] = numeric_quantity()
    unit_cost: Mapped[float] = numeric_money()
    line_total: Mapped[float] = numeric_money()
    affects_inventory: Mapped[bool] = mapped_column(
        nullable=False, default=True
    )

    return_doc: Mapped["PurchaseReturn"] = relationship(
        "PurchaseReturn", back_populates="lines", lazy="selectin"
    )
    product: Mapped["Product"] = relationship(  # noqa: F821
        "Product", lazy="selectin"
    )
    variant: Mapped["ProductVariant | None"] = relationship(  # noqa: F821
        "ProductVariant", lazy="selectin"
    )
