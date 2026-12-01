"""Purchase models: purchases, purchase lines.

Tables: purchases, purchase_lines

Design principles:
- Lines snapshot product name/SKU/unit/cost at time of purchase.
- Supplier balance increases by unpaid net (append-only supplier ledger).
- Lifecycle: draft -> received -> cancelled. Drafts are hard-deletable
  (audited); received documents are never deleted, only cancelled with a
  stock + payable reversal (Phase 0 rule 4: append-only documents).
"""

import uuid
from datetime import datetime

from sqlalchemy import (
    Boolean,
    DateTime,
    ForeignKey,
    Numeric,
    String,
    Text,
    func,
    text,
)
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.db.base import (
    Base,
    DocumentModel,
    TimestampMixin,
    UUIDMixin,
    numeric_money,
    numeric_quantity,
)
from app.models.enums import PurchaseStatus


class Purchase(DocumentModel):
    """Purchase invoice header."""

    __tablename__ = "purchases"

    invoice_number: Mapped[str] = mapped_column(String(50), nullable=False, unique=True, index=True)
    status: Mapped[str] = mapped_column(
        String(20),
        nullable=False,
        default=PurchaseStatus.DRAFT.value,
        server_default=PurchaseStatus.DRAFT.value,
        index=True,
    )
    client_request_id: Mapped[str | None] = mapped_column(
        String(100), unique=True, index=True, nullable=True,
    )
    received_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    cancelled_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    # Optional supplier: a purchase may be recorded without one (cash /
    # walk-in delivery). NULL means "no supplier" — never a placeholder
    # row. Ledger payables only exist when this is set.
    supplier_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("suppliers.id", ondelete="RESTRICT"),
        nullable=True,
        index=True,
    )
    user_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL"),
        nullable=True,
    )
    subtotal: Mapped[float] = numeric_money()
    discount: Mapped[float] = numeric_money(default=0, server_default="0")
    total: Mapped[float] = numeric_money()
    paid: Mapped[float] = numeric_money(default=0, server_default="0")
    # Explicit accounting choice (migration 0044): TRUE (default, and the
    # behaviour of every document created before the column existed) books
    # the unpaid remainder as a supplier payable at receipt. FALSE keeps
    # the invoice financially complete — total, paid and remaining stay
    # exactly as entered — but registers NO supplier payable for it.
    registers_payable: Mapped[bool] = mapped_column(
        Boolean,
        nullable=False,
        default=True,
        server_default=text("true"),
    )
    note: Mapped[str | None] = mapped_column(Text)
    device_id: Mapped[str | None] = mapped_column(String(100))
    purchase_date: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), nullable=False, index=True,
        server_default=func.now(),
    )

    # Relationships
    supplier: Mapped["Supplier | None"] = relationship(  # noqa: F821
        "Supplier",
        back_populates="purchases",
        lazy="selectin",
    )
    user: Mapped["User | None"] = relationship(  # noqa: F821
        "User",
        lazy="selectin",
    )
    lines: Mapped[list["PurchaseLine"]] = relationship(
        "PurchaseLine",
        back_populates="purchase",
        cascade="all, delete-orphan",
        lazy="selectin",
    )


class PurchaseLine(Base, UUIDMixin, TimestampMixin):
    """Purchase line item with product snapshot."""

    __tablename__ = "purchase_lines"

    purchase_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("purchases.id", ondelete="RESTRICT"),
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

    # Snapshot fields
    product_name: Mapped[str] = mapped_column(String(200), nullable=False)
    product_sku: Mapped[str | None] = mapped_column(String(50))
    product_barcode: Mapped[str | None] = mapped_column(String(50))
    product_unit: Mapped[str] = mapped_column(String(20), nullable=False)
    unit_cost: Mapped[float] = numeric_money()
    quantity: Mapped[float] = numeric_quantity()
    line_total: Mapped[float] = numeric_money()
    # Phase 6 packaging: document unit may be Box ×24 while stock adds base.
    purchase_unit_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("product_purchase_units.id", ondelete="RESTRICT"),
        nullable=True,
    )
    purchase_unit_name: Mapped[str | None] = mapped_column(String(50))
    unit_multiplier: Mapped[float | None] = mapped_column(Numeric(18, 3), nullable=True)
    base_qty_equivalent: Mapped[float | None] = mapped_column(
        Numeric(18, 3), nullable=True
    )
    # Optional catalog selling price attached to this line when the purchase
    # was entered (Phase 21). It is a REQUEST, not a valuation: the base
    # product price is only rewritten when the document is received, and the
    # snapshot here makes the intent survive a saved draft and documents
    # which selling price accompanied each historical purchase. NULL means
    # "the operator did not touch the price" — the catalog is left alone.
    selling_price: Mapped[float | None] = mapped_column(
        Numeric(18, 3), nullable=True
    )
    # Per-line inventory switch (migration 0043). FALSE records the line
    # FINANCIALLY only: its quantity, unit cost and line total stay in the
    # invoice and the history, but receipt adds no stock, writes no stock
    # movement, changes no PMP/valuation/packaging and rewrites no nominal
    # cost — and cancellation reverses nothing for it. TRUE is the column
    # default, so every line that predates 0043 keeps its old behaviour.
    affects_inventory: Mapped[bool] = mapped_column(
        Boolean,
        nullable=False,
        default=True,
        server_default=text("true"),
    )

    # Relationships
    purchase: Mapped["Purchase"] = relationship(
        "Purchase",
        back_populates="lines",
        lazy="selectin",
    )
    product: Mapped["Product"] = relationship(  # noqa: F821
        "Product",
        lazy="selectin",
    )
    variant: Mapped["ProductVariant | None"] = relationship(  # noqa: F821
        "ProductVariant",
        lazy="selectin",
    )
