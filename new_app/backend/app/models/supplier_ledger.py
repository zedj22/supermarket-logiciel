"""Supplier ledger model: supplier_ledger_entries (Phase 11).

Table: supplier_ledger_entries

Design principles (mirrors debt_ledger_entries, Phase 9):
- Immutable append-only ledger entries.
- suppliers.balance is a cached projection, rebuilt/reconciled from
  entries; the ledger is authoritative.
- Entry types: purchase (payable incurred at receive), manual_debt
  (payable added by the owner, no purchase involved), payment (payable
  reduced), purchase_cancel (payable reversed by a cancellation),
  advance (LEGACY: an overpayment credited before receipts stopped
  creating supplier credit) and advance_cancel (that legacy advance
  returned by a cancellation). Current receipts never post either type.
- Amounts are always stored positive; the sign is derived from
  entry_type (purchase +, manual_debt +, payment -, purchase_cancel -,
  advance -, advance_cancel +).
"""

import uuid
from datetime import datetime, timezone

from sqlalchemy import DateTime, ForeignKey, Index, String, Text, func
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.db.base import Base, TimestampMixin, UUIDMixin, numeric_money

#: Ledger direction per entry type.  Amounts are stored positive; the
#: sign applied to the payable balance is derived from the type.
#:
#: ``manual_debt`` is an owner-recorded payable increase that is *not* a
#: purchase: it never creates a purchase row, inventory movement, product
#: cost or fiscal document, but it does increase what the supplier is
#: owed, so the existing payment workflow can settle it.
ENTRY_SIGN: dict[str, int] = {
    "purchase": 1,
    "manual_debt": 1,
    "payment": -1,
    "purchase_cancel": -1,
    "purchase_return": -1,
    # LEGACY only: overpayments received before the current rule were
    # booked as a CREDIT (negative payable). Current receipts never create
    # one; the type stays so old rows keep reconciling.
    "advance": -1,
    # Cancelling a purchase that carried an advance gives it back: the
    # credit is removed again (symmetric reversal, never a silent erase).
    "advance_cancel": 1,
}


class SupplierLedgerEntry(Base, UUIDMixin, TimestampMixin):
    """Immutable ledger entry for supplier payables tracking."""

    __tablename__ = "supplier_ledger_entries"

    supplier_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("suppliers.id", ondelete="RESTRICT"),
        nullable=False,
        index=True,
    )
    entry_type: Mapped[str] = mapped_column(
        String(20), nullable=False, index=True,
    )
    amount: Mapped[float] = numeric_money()
    reference_purchase_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("purchases.id", ondelete="SET NULL"),
        nullable=True,
        index=True,
    )
    note: Mapped[str | None] = mapped_column(Text)
    # Phase 11 idempotency: client-supplied key for payment commands;
    # unique when present (receive/cancel entries leave it NULL).
    client_request_id: Mapped[str | None] = mapped_column(
        String(100), unique=True, index=True, nullable=True,
    )
    user_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL"),
        nullable=True,
    )
    entry_date: Mapped[datetime] = mapped_column(
        DateTime(timezone=True),
        nullable=False,
        # Python-side default: MICROSECOND precision. The SQLite server
        # default (CURRENT_TIMESTAMP) has one-second precision, so two
        # entries posted in the same second got the same entry_date and the
        # newest-first history fell back to a random UUID order. The server
        # default stays for rows inserted by raw SQL (imports, restores).
        default=lambda: datetime.now(timezone.utc),
        server_default=func.now(),
    )

    # Relationships
    supplier: Mapped["Supplier"] = relationship(  # noqa: F821
        "Supplier",
        back_populates="ledger_entries",
        lazy="selectin",
    )
    reference_purchase: Mapped["Purchase | None"] = relationship(  # noqa: F821
        "Purchase",
        lazy="selectin",
    )
    user: Mapped["User | None"] = relationship(  # noqa: F821
        "User",
        lazy="selectin",
    )

    __table_args__ = (
        # Ledger read path: one supplier's history, newest first (GATE 21).
        Index(
            "ix_supplier_ledger_entries_supplier_entry_date",
            "supplier_id",
            "entry_date",
        ),
        # Phase 14 §5.7 — supplier movement block over any date window,
        # across every supplier at once.
        Index(
            "ix_supplier_ledger_entries_entry_date",
            "entry_date",
        ),
    )
