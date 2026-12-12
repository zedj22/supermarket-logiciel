"""Purchase + supplier-ledger persistence (Phase 11).

Repositories stay persistence-only: queries, filters, locks, and the
read models needed for history and idempotent replay. All business
rules live in the services.
"""

from __future__ import annotations

import uuid
from decimal import Decimal

from sqlalchemy import func, or_, select

from app.domain.unit_conversions import to_decimal
from app.domain.valuation import quantize_money
from app.models.enums import PurchaseStatus
from app.models.party import Supplier
from app.models.purchase import Purchase, PurchaseLine
from app.models.supplier_ledger import ENTRY_SIGN, SupplierLedgerEntry
from app.repositories.base import BaseRepository

PURCHASE_SORT_FIELDS = frozenset(
    {"purchase_date", "created_at", "invoice_number", "total", "status"}
)


class PurchaseRepository(BaseRepository[Purchase]):
    """Purchase document persistence."""

    model = Purchase

    @staticmethod
    def _base_stmt(
        q: str | None,
        status: str | None,
        supplier_id: uuid.UUID | None,
    ):
        stmt = select(Purchase)
        if status:
            stmt = stmt.where(Purchase.status == status)
        if supplier_id is not None:
            stmt = stmt.where(Purchase.supplier_id == supplier_id)
        if q:
            pattern = f"%{q.strip()}%"
            stmt = stmt.where(
                or_(
                    Purchase.invoice_number.ilike(pattern),
                    Purchase.note.ilike(pattern),
                    Purchase.supplier.has(Supplier.name.ilike(pattern)),
                )
            )
        return stmt

    def search(
        self,
        *,
        q: str | None = None,
        status: str | None = None,
        supplier_id: uuid.UUID | None = None,
        page: int = 1,
        page_size: int = 20,
    ) -> tuple[list[Purchase], int]:
        """Paginated purchase search, newest first.

        Ordered by purchase_date DESC with id DESC as a stable
        tie-breaker so pagination never repeats or skips rows.
        """
        stmt = self._base_stmt(q, status, supplier_id)
        total = self.db.scalar(
            select(func.count()).select_from(stmt.subquery())
        ) or 0
        rows = (
            self.db.execute(
                stmt.order_by(
                    Purchase.purchase_date.desc(), Purchase.id.desc()
                )
                .offset((page - 1) * page_size)
                .limit(page_size)
            )
            .scalars()
            .all()
        )
        return list(rows), total

    def find_by_client_request_id(self, client_request_id: str) -> Purchase | None:
        stmt = select(self.model).where(
            self.model.client_request_id == client_request_id
        )
        return self.db.execute(stmt).scalar_one_or_none()

    @staticmethod
    def _history_stmt(
        product_id: uuid.UUID,
        *,
        include_cancelled: bool,
        variant_id: uuid.UUID | None = None,
        base_only: bool = False,
    ):
        """One SELECT: line + header + supplier identity.

        Explicit columns (no ORM entity loading) keep this to a SINGLE
        query for a whole history page — notably it never walks
        ``Purchase.lines`` or ``Purchase.supplier`` per row (no N+1),
        and it does not depend on the supplier still being active.
        """
        statuses = [PurchaseStatus.RECEIVED.value]
        if include_cancelled:
            statuses.append(PurchaseStatus.CANCELLED.value)
        stmt = (
            select(
                PurchaseLine.id.label("line_id"),
                PurchaseLine.purchase_id.label("purchase_id"),
                PurchaseLine.product_id.label("product_id"),
                PurchaseLine.variant_id.label("variant_id"),
                PurchaseLine.product_unit.label("product_unit"),
                PurchaseLine.purchase_unit_name.label("purchase_unit_name"),
                PurchaseLine.unit_multiplier.label("unit_multiplier"),
                PurchaseLine.quantity.label("quantity"),
                PurchaseLine.unit_cost.label("unit_cost"),
                PurchaseLine.line_total.label("line_total"),
                PurchaseLine.base_qty_equivalent.label("base_qty_equivalent"),
                PurchaseLine.selling_price.label("line_selling_price"),
                PurchaseLine.affects_inventory.label("affects_inventory"),
                Purchase.invoice_number.label("invoice_number"),
                Purchase.status.label("purchase_status"),
                Purchase.purchase_date.label("purchase_date"),
                Purchase.received_at.label("received_at"),
                Purchase.supplier_id.label("supplier_id"),
                Supplier.name.label("supplier_name"),
                Supplier.archived_at.label("supplier_archived_at"),
            )
            .join(Purchase, Purchase.id == PurchaseLine.purchase_id)
            .outerjoin(Supplier, Supplier.id == Purchase.supplier_id)
            .where(
                PurchaseLine.product_id == product_id,
                Purchase.status.in_(statuses),
            )
        )
        # Variant scoping: a variant line's cost is only comparable with the
        # SAME variant's lines, and a base-product line only with lines that
        # carry no variant. Mixing them would suggest another article's cost.
        if base_only:
            stmt = stmt.where(PurchaseLine.variant_id.is_(None))
        elif variant_id is not None:
            stmt = stmt.where(PurchaseLine.variant_id == variant_id)
        return stmt

    def history_for_product(
        self,
        product_id: uuid.UUID,
        *,
        page: int = 1,
        page_size: int = 20,
        include_cancelled: bool = False,
        variant_id: uuid.UUID | None = None,
        base_only: bool = False,
    ) -> tuple[list, int]:
        """Received purchase lines of ONE product, newest first.

        Drafts are never history (they posted nothing); cancelled
        documents are excluded unless explicitly requested. Ordering by
        ``purchase_date DESC, id DESC`` is stable across pages.
        ``variant_id`` / ``base_only`` narrow the history to one variant or
        to base-product lines only.
        """
        stmt = self._history_stmt(
            product_id,
            include_cancelled=include_cancelled,
            variant_id=variant_id,
            base_only=base_only,
        )
        total = self.db.scalar(
            select(func.count()).select_from(stmt.subquery())
        ) or 0
        rows = self.db.execute(
            stmt.order_by(
                Purchase.purchase_date.desc(),
                Purchase.id.desc(),
                PurchaseLine.id.desc(),
            )
            .offset((page - 1) * page_size)
            .limit(page_size)
        ).all()
        return list(rows), total

    def latest_received_line_for_product(
        self,
        product_id: uuid.UUID,
        *,
        variant_id: uuid.UUID | None = None,
        base_only: bool = False,
    ):
        """The most recent received line of a product (cost suggestion).

        Scoped exactly like :meth:`history_for_product` so the suggestion
        never comes from a different variant.
        """
        return self.db.execute(
            self._history_stmt(
                product_id,
                include_cancelled=False,
                variant_id=variant_id,
                base_only=base_only,
            )
            .order_by(
                Purchase.purchase_date.desc(),
                Purchase.id.desc(),
                PurchaseLine.id.desc(),
            )
            .limit(1)
        ).first()

    def get_for_update(self, purchase_id: uuid.UUID) -> Purchase | None:
        """Fetch a purchase with a row-level lock.

        Receive/cancel serialize on this lock so a duplicate receive can
        never double-apply stock (GATE 17/18): the second transaction
        waits, then observes status != draft and raises 409.
        """
        stmt = (
            select(Purchase)
            .where(Purchase.id == purchase_id)
            .with_for_update()
        )
        return self.db.execute(stmt).scalar_one_or_none()


class SupplierLedgerEntryRepository(BaseRepository[SupplierLedgerEntry]):
    """Supplier ledger persistence (append-only, mirrors debt ledger)."""

    model = SupplierLedgerEntry

    def history_for_supplier(
        self,
        supplier_id: uuid.UUID,
        *,
        page: int = 1,
        page_size: int = 20,
    ) -> tuple[list[SupplierLedgerEntry], int]:
        stmt = select(self.model).where(self.model.supplier_id == supplier_id)
        total = self.db.scalar(
            select(func.count()).select_from(stmt.subquery())
        ) or 0
        # Ordering contract: newest entry first. ``id`` is the stable
        # tie-breaker for rows that share an ``entry_date`` (legacy rows and
        # raw-SQL imports). Entries posted by the app carry a microsecond
        # timestamp, so their order is chronological, never id-luck.
        rows = (
            self.db.execute(
                stmt.order_by(
                    self.model.entry_date.desc(), self.model.id.desc()
                )
                .offset((page - 1) * page_size)
                .limit(page_size)
            )
            .scalars()
            .all()
        )
        return list(rows), total

    def advance_posted_for_purchase(self, purchase_id: uuid.UUID) -> Decimal:
        """Advance credit a purchase booked when overpayments were still
        credited (legacy rows only).

        Receipt no longer posts ``advance`` entries, so for every document
        received under the current rule this is 0. Cancellation uses it to
        reverse EXACTLY what an older receipt posted.
        """
        total = self.db.scalar(
            select(func.coalesce(func.sum(self.model.amount), 0)).where(
                self.model.reference_purchase_id == purchase_id,
                self.model.entry_type == "advance",
            )
        )
        return to_decimal(total or 0)

    def find_by_client_request_id(
        self, client_request_id: str
    ) -> SupplierLedgerEntry | None:
        stmt = select(self.model).where(
            self.model.client_request_id == client_request_id
        )
        return self.db.execute(stmt).scalar_one_or_none()

    def balance_after_map(
        self, supplier_id: uuid.UUID
    ) -> dict[uuid.UUID, Decimal]:
        """Running payable balance AFTER every entry of one supplier.

        Chronological prefix sum mirroring ledger_sum_for_supplier:
        purchase +, manual_debt +, payment -, purchase_cancel -, quantized
        per step so values match suppliers.balance exactly. Computed
        (never stored).
        """
        rows = self.db.execute(
            select(
                self.model.id,
                self.model.entry_type,
                self.model.amount,
            )
            .where(self.model.supplier_id == supplier_id)
            .order_by(self.model.entry_date.asc(), self.model.id.asc())
        ).all()
        running = Decimal("0")
        result: dict[uuid.UUID, Decimal] = {}
        for entry_id, entry_type, amount in rows:
            running += to_decimal(amount) * ENTRY_SIGN.get(entry_type, 0)
            result[entry_id] = quantize_money(running)
        return result

    def ledger_sum_for_supplier(self, supplier_id: uuid.UUID) -> Decimal:
        """Authoritative payable from entries (ENTRY_SIGN applied).

        purchases + manual debts - payments - cancels.  Used to reconcile
        suppliers.balance (cached projection) against the append-only
        ledger in transactions and tests.
        """
        rows = self.db.execute(
            select(
                self.model.entry_type,
                func.coalesce(func.sum(self.model.amount), 0),
            )
            .where(self.model.supplier_id == supplier_id)
            .group_by(self.model.entry_type)
        ).all()
        totals = {entry_type: to_decimal(amount) for entry_type, amount in rows}
        total = Decimal("0")
        for entry_type, sign in ENTRY_SIGN.items():
            total += totals.get(entry_type, Decimal("0")) * sign
        return total
