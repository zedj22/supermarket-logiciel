"""Purchase document service (Phase 11).

Owns the purchase lifecycle: create (atomic create+receive or draft),
draft editing, receive posting, cancellation reversal, draft deletion.

Transaction policy: every mutation runs inside ONE
``BaseService.transaction()`` (services are not nestable — an inner
commit would break atomicity). The inventory receipt/reversal helpers
on ``InventoryService`` therefore run WITHOUT opening their own
transaction; the supplier ledger and status flip commit together with
stock, movements and audit (decision record §16).

State machine: draft -> received -> cancelled.
- draft: editable, hard-deletable (audited)
- received: immutable; only cancellable (reversal, never deletion)
- cancelled: terminal, immutable
"""

from __future__ import annotations

import math
import uuid
from datetime import datetime, timezone
from decimal import Decimal
from typing import Any

import structlog
from sqlalchemy.orm import Session

from app.core.exceptions import (
    BusinessRuleError,
    ConflictError,
    NotFoundError,
    ValidationError,
)
from app.domain.purchase_benefit import (
    BenefitLineInput,
    BenefitResult,
    compute_expected_benefit,
)
from app.domain.unit_conversions import QTY_QUANTUM, to_decimal
from app.domain.valuation import quantize_money
from app.models.audit import AuditLog
from app.models.enums import AuditAction, PurchaseStatus
from app.models.purchase import Purchase, PurchaseLine
from app.models.supplier_ledger import SupplierLedgerEntry
from app.repositories.catalog import (
    ProductRepository,
    ProductVariantRepository,
    PurchaseUnitRepository,
)
from app.repositories.party import SupplierRepository
from app.repositories.purchase import (
    PurchaseRepository,
    SupplierLedgerEntryRepository,
)
from app.schemas.purchase import (
    PurchaseCreateRequest,
    PurchaseHistoryItem,
    PurchaseHistoryResponse,
    PurchaseLineRequest,
    PurchaseLineResponse,
    PurchaseListResponse,
    PurchaseResponse,
    PurchaseReturnResponse,
    PurchaseUpdateRequest,
)
from app.services.base import BaseService
from app.services.inventory import InventoryService
from app.services.purchase_returns import (
    PurchaseReturnService,
    to_return_response,
)

logger = structlog.get_logger(__name__)

VALID_STATUSES = frozenset(s.value for s in PurchaseStatus)


def _generate_invoice_number() -> str:
    """PUR-YYYYMMDD-HHMMSS-mmm-xxxx (Phase 8 INV- pattern, own prefix)."""
    now = datetime.now(timezone.utc)
    suffix = uuid.uuid4().hex[:4]
    return (
        f"PUR-{now.strftime('%Y%m%d-%H%M%S')}-"
        f"{now.microsecond // 1000:03d}-{suffix}"
    )


class PurchaseService(BaseService):
    """Application service for purchase documents."""

    def __init__(self, db: Session):
        super().__init__(db)
        self.repo = PurchaseRepository(db)
        self.suppliers = SupplierRepository(db)
        self.ledger = SupplierLedgerEntryRepository(db)
        self.products = ProductRepository(db)
        self.variants = ProductVariantRepository(db)
        self.units = PurchaseUnitRepository(db)
        self.inventory = InventoryService(db)

    # ── Reads ──────────────────────────────────────────────────────────

    def list(
        self,
        *,
        page: int = 1,
        page_size: int = 20,
        q: str | None = None,
        status: str | None = None,
        supplier_id: uuid.UUID | None = None,
    ) -> PurchaseListResponse:
        if status is not None and status not in VALID_STATUSES:
            raise ValidationError(
                message="Invalid purchase status filter",
                details={"status": status, "allowed": sorted(VALID_STATUSES)},
            )
        rows, total = self.repo.search(
            q=q,
            status=status,
            supplier_id=supplier_id,
            page=page,
            page_size=page_size,
        )
        return PurchaseListResponse(
            items=[to_response(p) for p in rows],
            total=total,
            page=page,
            page_size=page_size,
            pages=max(1, math.ceil(total / page_size)) if page_size else 1,
        )

    def get(self, purchase_id: uuid.UUID) -> Purchase:
        return self.repo.get_by_id_or_none(purchase_id)

    def detail(self, purchase_id: uuid.UUID) -> PurchaseResponse:
        """Purchase detail plus partial-return tracking and history."""
        purchase = self.repo.get_by_id_or_none(purchase_id)
        if purchase is None:
            raise NotFoundError(
                message="Purchase not found",
                details={"purchase_id": str(purchase_id)},
            )
        returns = PurchaseReturnService(self.db)
        return to_response(
            purchase,
            returned_quantities=returns.returned_quantities(purchase_id),
            returned_total=returns.returned_total(purchase_id),
            returns=[
                to_return_response(row)
                for row in returns.return_history(purchase_id)
            ],
        )

    def product_history(
        self,
        product_id: uuid.UUID,
        *,
        page: int = 1,
        page_size: int = 20,
        variant_id: uuid.UUID | None = None,
        base_only: bool = False,
    ) -> PurchaseHistoryResponse:
        """Read-only purchase history for ONE product.

        Only RECEIVED documents count: a draft posted nothing and a
        cancelled document was reversed, so neither may drive the cost
        suggestion or the history list. Supplier identity is read from
        the supplier row (name) but the history keeps working when that
        supplier is archived — nothing here filters on archive state.
        Single query per page (`history_for_product` selects explicit
        columns) plus one LIMIT 1 for the latest line: no N+1.

        ``variant_id`` / ``base_only`` scope BOTH the rows and the
        ``latest`` suggestion: variants hold their own stock and price, so
        mixing them would suggest another article's cost.
        """
        product = self.products.get_by_id(product_id)
        if product is None:
            raise NotFoundError(
                message="Product not found",
                details={"product_id": str(product_id)},
            )
        variant = None
        if variant_id is not None:
            variant = self.variants.get_by_id(variant_id)
            if variant is None or variant.product_id != product.id:
                raise NotFoundError(
                    message="Variant not found",
                    details={
                        "product_id": str(product_id),
                        "variant_id": str(variant_id),
                    },
                )
        rows, total = self.repo.history_for_product(
            product_id,
            page=page,
            page_size=page_size,
            variant_id=variant_id,
            base_only=base_only,
        )
        latest_row = self.repo.latest_received_line_for_product(
            product_id,
            variant_id=variant_id,
            base_only=base_only,
        )
        # The price a sale would charge for this target: a variant's own
        # price when configured, otherwise the inherited product price.
        effective_price = product.price
        if variant is not None and variant.price is not None:
            effective_price = variant.price
        return PurchaseHistoryResponse(
            product_id=product.id,
            product_unit=product.unit,
            current_selling_price=quantize_money(
                to_decimal(effective_price)
            ),
            latest=(
                _history_item(latest_row._mapping)
                if latest_row is not None
                else None
            ),
            items=[_history_item(row._mapping) for row in rows],
            total=total,
            page=page,
            page_size=page_size,
            pages=max(1, math.ceil(total / page_size)) if page_size else 1,
        )

    # ── Create ─────────────────────────────────────────────────────────

    def create(
        self,
        request: PurchaseCreateRequest,
        *,
        actor_id: uuid.UUID | None,
    ) -> tuple[Purchase, bool]:
        """Create a purchase; ``receive=True`` posts it atomically.

        Idempotency (GATE 18): a repeat ``client_request_id`` returns the
        original document with ``idempotent_replay=True`` and never
        receives stock twice.
        """
        crid = request.client_request_id
        if crid is not None:
            existing = self.repo.find_by_client_request_id(crid)
            if existing is not None:
                logger.info(
                    "purchase_idempotent_replay",
                    client_request_id=crid,
                    purchase_id=str(existing.id),
                )
                return existing, True

        supplier = None
        if request.supplier_id is not None:
            supplier = self.suppliers.get_by_id(request.supplier_id)
            if supplier is None:
                raise NotFoundError(
                    message="Supplier not found",
                    details={"supplier_id": str(request.supplier_id)},
                )
        lines = self._resolve_lines(request.lines)
        totals = self._compute_totals(lines, request.discount, request.paid)
        invoice_number = _generate_invoice_number()
        device_id = request.device_id
        user_id = actor_id

        try:
            with self.transaction():
                purchase = Purchase(
                    invoice_number=invoice_number,
                    status=PurchaseStatus.DRAFT.value,
                    supplier_id=supplier.id if supplier is not None else None,
                    user_id=user_id,
                    subtotal=float(totals["subtotal"]),
                    discount=float(totals["discount"]),
                    total=float(totals["total"]),
                    paid=float(totals["paid"]),
                    registers_payable=request.registers_payable,
                    note=request.note,
                    device_id=device_id,
                    client_request_id=crid,
                )
                self.repo.create(purchase)
                for snap in lines:
                    self.db.add(_build_line(purchase.id, snap))
                self.db.flush()
                # The header was constructed in-session, so its `lines`
                # collection still holds the constructor's empty value —
                # reload it from the just-flushed rows before posting.
                self.db.refresh(purchase, ["lines"])

                self._audit(
                    AuditAction.CREATE,
                    entity_id=purchase.id,
                    actor_id=actor_id,
                    details=(
                        f"created purchase {invoice_number} "
                        f"({len(lines)} lines, total {totals['total']})"
                    ),
                )

                if request.receive:
                    self._post_receive(purchase, actor_id=actor_id)
                    purchase_id = purchase.id
                else:
                    purchase_id = purchase.id

            saved = self.repo.get_by_id(purchase_id)
            if saved is None:  # pragma: no cover — commit succeeded
                raise ConflictError(
                    message="Purchase committed but could not be re-read",
                    details={"purchase_id": str(purchase_id)},
                )
            logger.info(
                "purchase_created",
                purchase_id=str(saved.id),
                invoice_number=invoice_number,
                status=saved.status,
                total=str(totals["total"]),
                lines=len(lines),
            )
            return saved, False

        except ConflictError:
            # Unique client_request_id race: another request won — return
            # theirs (Phase 8/9 pattern; failed attempts never consume keys).
            if crid is not None:
                winner = self.repo.find_by_client_request_id(crid)
                if winner is not None:
                    logger.info(
                        "purchase_idempotent_race_replay",
                        client_request_id=crid,
                        purchase_id=str(winner.id),
                    )
                    return winner, True
            raise

    # ── Draft editing ──────────────────────────────────────────────────

    def update(
        self,
        purchase_id: uuid.UUID,
        request: PurchaseUpdateRequest,
        *,
        actor_id: uuid.UUID | None,
    ) -> Purchase:
        """Partial update of a DRAFT purchase (GATE 13).

        Received and cancelled documents are immutable: any PUT returns
        409 (INVALID_PURCHASE_STATE / PURCHASE_ALREADY_CANCELLED).
        ``lines`` (when present) replace the whole line set and the
        snapshots + totals are recomputed.
        """
        updates = request.model_dump(exclude_unset=True)

        with self.transaction():
            purchase = self._lock(purchase_id)
            self._require_editable(purchase)
            if (
                request.expected_version is not None
                and int(purchase.version or 1) != request.expected_version
            ):
                raise ConflictError(
                    message=(
                        "Purchase draft was modified by another user"
                    ),
                    code="PURCHASE_VERSION_CONFLICT",
                    details={
                        "purchase_id": str(purchase.id),
                        "expected_version": request.expected_version,
                        "current_version": int(purchase.version or 1),
                    },
                )

            if "supplier_id" in updates:
                next_supplier_id = updates["supplier_id"]
                if next_supplier_id != purchase.supplier_id:
                    if next_supplier_id is None:
                        # Explicit null clears the link ("no supplier").
                        purchase.supplier_id = None
                    else:
                        supplier = self.suppliers.get_by_id(next_supplier_id)
                        if supplier is None:
                            raise NotFoundError(
                                message="Supplier not found",
                                details={"supplier_id": str(next_supplier_id)},
                            )
                        purchase.supplier_id = supplier.id

            if request.lines is not None:
                lines = self._resolve_lines(request.lines)
                # Replace the whole set through the relationship so the
                # delete-orphan cascade removes old rows and the in-memory
                # collection matches what totals are computed from.
                purchase.lines.clear()
                for snap in lines:
                    purchase.lines.append(_build_line(purchase.id, snap))
            else:
                lines = None  # totals stay anchored on existing lines

            subtotal = self._lines_subtotal(purchase)
            discount = (
                quantize_money(to_decimal(request.discount))
                if request.discount is not None
                else quantize_money(to_decimal(purchase.discount))
            )
            if discount > subtotal:
                raise ValidationError(
                    message="Discount cannot exceed the subtotal",
                    details={
                        "discount": str(discount),
                        "subtotal": str(subtotal),
                    },
                )
            total = quantize_money(subtotal - discount)
            paid = (
                quantize_money(to_decimal(request.paid))
                if request.paid is not None
                else quantize_money(to_decimal(purchase.paid))
            )
            # Overpaying a draft is allowed: `paid > total` is not an
            # inconsistency. The draft stores the entered amount, and
            # `_post_receive` settles this invoice with min(paid, total)
            # only — the excess is informational and posts nothing.
            # Nothing is posted before reception.

            purchase.subtotal = float(subtotal)
            purchase.discount = float(discount)
            purchase.total = float(total)
            purchase.paid = float(paid)
            if "registers_payable" in updates:
                purchase.registers_payable = bool(
                    updates["registers_payable"]
                )
            if "note" in updates:
                purchase.note = request.note
            if "device_id" in updates:
                purchase.device_id = request.device_id
            # Optimistic concurrency: every successful draft update bumps
            # the DocumentModel version so a stale editor's PUT is rejected.
            purchase.version = int(purchase.version or 1) + 1

            self._audit(
                AuditAction.UPDATE,
                entity_id=purchase.id,
                actor_id=actor_id,
                details=(
                    "updated draft "
                    + ", ".join(sorted(updates))
                    + (f" ({len(lines)} lines)" if lines is not None else "")
                ),
            )
            self.db.flush()

        logger.info(
            "purchase_updated",
            purchase_id=str(purchase_id),
            fields=sorted(updates),
        )
        return self.repo.get_by_id_or_none(purchase_id)

    # ── Receive / cancel / delete ──────────────────────────────────────

    def receive(
        self, purchase_id: uuid.UUID, *, actor_id: uuid.UUID | None
    ) -> Purchase:
        """draft -> received: ONE atomic transaction (§16).

        The FOR UPDATE row lock + state guard IS the receive
        idempotency (GATE 18): a duplicate request waits, then returns
        409 PURCHASE_ALREADY_RECEIVED — stock is never increased twice.
        """
        with self.transaction():
            purchase = self._lock(purchase_id)
            invoice_number = purchase.invoice_number
            self._post_receive(purchase, actor_id=actor_id)
        logger.info(
            "purchase_received",
            purchase_id=str(purchase_id),
            invoice_number=invoice_number,
        )
        return self.repo.get_by_id_or_none(purchase_id)

    def cancel(
        self, purchase_id: uuid.UUID, *, actor_id: uuid.UUID | None
    ) -> Purchase:
        """received -> cancelled: symmetric reversal transaction.

        Stock -base qty (movements ``purchase_delete``), packaging
        reduced, payable reversed CAPPED at the current balance (§13 —
        shortfall recorded in the ledger note, never a silent clamp),
        PMP untouched (GATE 12).
        """
        with self.transaction():
            purchase = self._lock(purchase_id)
            invoice_number = purchase.invoice_number
            self._post_cancel(purchase, actor_id=actor_id)
        logger.info(
            "purchase_cancelled",
            purchase_id=str(purchase_id),
            invoice_number=invoice_number,
        )
        return self.repo.get_by_id_or_none(purchase_id)

    def delete(
        self, purchase_id: uuid.UUID, *, actor_id: uuid.UUID | None
    ) -> None:
        """Hard-delete a DRAFT only (Phase 0 rule 4, audited).

        Received documents are never deleted — cancel is the reversible
        replacement; cancelled documents are terminal.
        """
        with self.transaction():
            purchase = self._lock(purchase_id)
            invoice_number = purchase.invoice_number
            if purchase.status == PurchaseStatus.CANCELLED.value:
                raise ConflictError(
                    message="Cancelled purchases are never deleted",
                    code="PURCHASE_ALREADY_CANCELLED",
                    details={"purchase_id": str(purchase_id)},
                )
            if purchase.status != PurchaseStatus.DRAFT.value:
                raise ConflictError(
                    message=(
                        "Received purchases cannot be deleted — cancel "
                        "them instead"
                    ),
                    code="INVALID_PURCHASE_STATE",
                    details={
                        "purchase_id": str(purchase_id),
                        "status": purchase.status,
                    },
                )
            self._audit(
                AuditAction.DELETE,
                entity_id=purchase.id,
                actor_id=actor_id,
                details=f"deleted draft {invoice_number}",
            )
            self.repo.delete(purchase)
        logger.info(
            "purchase_deleted",
            purchase_id=str(purchase_id),
            invoice_number=invoice_number,
        )

    # ── Internals: posting ─────────────────────────────────────────────

    def _post_receive(
        self, purchase: Purchase, *, actor_id: uuid.UUID | None
    ) -> None:
        """Draft -> received posting. Caller owns the transaction."""
        self._require_status(
            purchase,
            expected=PurchaseStatus.DRAFT.value,
            operation="receive",
        )
        self._assert_totals(purchase)

        total = quantize_money(to_decimal(purchase.total))
        paid = quantize_money(to_decimal(purchase.paid))
        # Three SEPARATE concepts, never conflated:
        #   * `paid`              — the full amount entered, kept on the
        #                           document for display and audit;
        #   * `allocated_payment` — what settles THIS invoice, capped at its
        #                           total: min(paid, total);
        #   * `excess`            — paid - allocated_payment: INFORMATIONAL
        #                           only, never money moved anywhere.
        # The supplier ledger and the cached supplier balance are driven
        # ONLY by this invoice's own payable below, so an excess can never
        # create credit, reduce existing credit, offset another balance or
        # post any supplier ledger row.
        allocated_payment = min(paid, total)
        excess = quantize_money(paid - allocated_payment)
        unpaid = quantize_money(total - allocated_payment)
        # Supplier payables only exist when the purchase has a supplier.
        # A no-supplier purchase still receives stock; its unpaid remainder
        # is simply not attributed to any supplier ledger account (and an
        # overpayment stays on the document with no invented advance account).
        supplier = None
        if purchase.supplier_id is not None:
            supplier = self.suppliers.get_for_update(purchase.supplier_id)
            if supplier is None:  # pragma: no cover — FK guarantees existence
                raise NotFoundError(
                    message="Supplier not found",
                    details={"supplier_id": str(purchase.supplier_id)},
                )

        summaries = self.inventory.receive_purchase(
            purchase,
            user_id=actor_id,
            device_id=purchase.device_id,
        )
        # Financial-only lines stay in the invoice (they are part of the
        # subtotal/total and of the payable) but post nothing to stock. The
        # count is recorded so the audit trail states exactly what was
        # stocked and what was only costed.
        financial_only = sum(
            1 for ln in purchase.lines if not ln.affects_inventory
        )

        # Only what this document actually owes is booked. `registers_payable
        # = FALSE` is an explicit accounting choice: total/paid/remaining
        # stay on the invoice, the supplier ledger is left untouched.
        payable = unpaid if purchase.registers_payable else Decimal("0")
        if supplier is not None and payable > 0:
            self.db.add(
                SupplierLedgerEntry(
                    supplier_id=supplier.id,
                    entry_type="purchase",
                    amount=payable,
                    reference_purchase_id=purchase.id,
                    note=f"Purchase {purchase.invoice_number}",
                    user_id=actor_id,
                )
            )
        # An overpayment posts NOTHING: no advance / credit entry, no
        # negative balance and no discount of the invoice total. `excess`
        # only annotates the audit trail.
        if supplier is not None and payable > 0:
            balance = quantize_money(to_decimal(supplier.balance))
            supplier.balance = float(quantize_money(balance + payable))

        purchase.status = PurchaseStatus.RECEIVED.value
        purchase.received_at = datetime.now(timezone.utc)
        # Bump the version on receipt too: a stale editor can no longer
        # pass the optimistic guard (the status guard also rejects it).
        purchase.version = int(purchase.version or 1) + 1
        # Catalog selling prices ride the SAME transaction as the receipt:
        # a failed posting rolls the price back with the stock, and a draft
        # (which never reaches this method) leaves the catalog untouched.
        self._apply_selling_prices(purchase, actor_id=actor_id)
        self._audit(
            AuditAction.RECEIVE,
            entity_id=purchase.id,
            actor_id=actor_id,
            details=(
                f"received {purchase.invoice_number}: "
                f"{len(summaries)} stock lines, "
                f"{financial_only} financial-only lines, "
                f"payable +{payable}"
                + ("" if purchase.registers_payable else " (not registered)")
                + (
                    f", excess {excess} not credited"
                    if excess > 0
                    else ""
                )
            ),
        )
        self.db.flush()

    def _post_cancel(
        self, purchase: Purchase, *, actor_id: uuid.UUID | None
    ) -> None:
        """received -> cancelled reversal. Caller owns the transaction."""
        self._require_status(
            purchase,
            expected=PurchaseStatus.RECEIVED.value,
            operation="cancel",
        )
        self._assert_totals(purchase)

        # No supplier ⇒ nothing was ever posted to a payable ledger, so
        # the cancellation only reverses stock (no ledger reconciliation).
        supplier = None
        if purchase.supplier_id is not None:
            supplier = self.suppliers.get_for_update(purchase.supplier_id)
            if supplier is None:  # pragma: no cover — FK guarantees existence
                raise NotFoundError(
                    message="Supplier not found",
                    details={"supplier_id": str(purchase.supplier_id)},
                )

        summaries = self.inventory.reverse_purchase(
            purchase,
            user_id=actor_id,
            device_id=purchase.device_id,
        )
        # Only stock-affecting lines were ever posted, so only those are
        # reversed; the financial-only ones never touched inventory.
        financial_only = sum(
            1 for ln in purchase.lines if not ln.affects_inventory
        )

        # Payable reversal capped at the current balance (§13): pooled
        # balance may already have been settled by later payments —
        # the shortfall is explicit in the note, never a silent clamp.
        total = quantize_money(to_decimal(purchase.total))
        paid = quantize_money(to_decimal(purchase.paid))
        unpaid = quantize_money(max(total - paid, Decimal("0")))
        # Receipt no longer posts an advance for an overpayment, but a legacy
        # document received before that rule may still carry one. Reverse
        # EXACTLY what the ledger holds, so old rows stay reconcilable.
        legacy_advance = quantize_money(
            self.ledger.advance_posted_for_purchase(purchase.id)
        )
        # Reversal is EXACTLY what receipt posted: a payable had been booked
        # only when the document registers one. Anything else is never
        # touched.
        reverse = Decimal("0")
        if supplier is not None:
            balance = quantize_money(to_decimal(supplier.balance))
            if purchase.registers_payable:
                # Never a negative reversal: a supplier already in credit
                # (negative balance) owes nothing for this invoice.
                reverse = max(
                    Decimal("0"), min(unpaid, balance)
                )
            if reverse > 0:
                note = f"Purchase {purchase.invoice_number} cancelled"
                shortfall = quantize_money(unpaid - reverse)
                if shortfall > 0:
                    note = (
                        f"{note} (shortfall {shortfall} already settled "
                        f"by later payments)"
                    )
                self.db.add(
                    SupplierLedgerEntry(
                        supplier_id=supplier.id,
                        entry_type="purchase_cancel",
                        amount=reverse,
                        reference_purchase_id=purchase.id,
                        note=note,
                        user_id=actor_id,
                    )
                )
            if legacy_advance > 0:
                # Symmetric reversal of a legacy advance: the credit given to
                # the supplier by that older invoice is removed again (never
                # silently erased — it stays visible as its own ledger pair).
                self.db.add(
                    SupplierLedgerEntry(
                        supplier_id=supplier.id,
                        entry_type="advance_cancel",
                        amount=legacy_advance,
                        reference_purchase_id=purchase.id,
                        note=(
                            f"Overpayment on purchase "
                            f"{purchase.invoice_number} cancelled"
                        ),
                        user_id=actor_id,
                    )
                )
            if reverse > 0 or legacy_advance > 0:
                supplier.balance = float(
                    quantize_money(balance - reverse + legacy_advance)
                )

            # Reconciliation (§13): cached balance must equal Σ ledger
            # entries. Flush first — sessions may run with autoflush off,
            # and the SQL projection must see the just-appended cancel
            # entry.
            self.db.flush()
            expected = quantize_money(
                self.ledger.ledger_sum_for_supplier(supplier.id)
            )
            actual = quantize_money(to_decimal(supplier.balance))
            if expected != actual:
                raise ConflictError(
                    message=(
                        "Supplier ledger/balance mismatch after cancellation"
                    ),
                    details={
                        "supplier_id": str(supplier.id),
                        "ledger_sum": str(expected),
                        "balance": str(actual),
                    },
                )

        purchase.status = PurchaseStatus.CANCELLED.value
        purchase.cancelled_at = datetime.now(timezone.utc)
        self._audit(
            AuditAction.VOID,
            entity_id=purchase.id,
            actor_id=actor_id,
            details=(
                f"cancelled {purchase.invoice_number}: "
                f"{len(summaries)} stock lines reversed, "
                f"{financial_only} financial-only lines unchanged, "
                f"payable -{reverse}"
                + (
                    f", legacy advance -{legacy_advance}"
                    if legacy_advance > 0
                    else ""
                )
            ),
        )
        self.db.flush()

    # ── Internals: catalog price update ────────────────────────────────

    def _apply_selling_prices(
        self, purchase: Purchase, *, actor_id: uuid.UUID | None
    ) -> None:
        """Apply the catalog selling prices requested by the lines.

        Runs ONLY from :meth:`_post_receive`, inside the posting
        transaction, so a draft, a cancelled document, or a failed save
        can never change the catalog.

        Target and policy
        -----------------
        * base-product line  -> ``products.price`` (the base retail price);
        * variant line       -> ``product_variants.price``. When that
          variant inherited the product price (NULL), the value is pinned
          on the VARIANT so sibling variants and the base product keep
          their price. Only the target a sale would actually charge is
          changed.

        Nothing else is written: selling-unit prices, multipliers,
        wholesale prices, promotions and the weighted-average cost stay
        exactly as configured.

        Determinism
        -----------
        Lines are processed in a fixed order — distinct targets sorted by
        (product_id, variant_id) — and the product row is locked before
        its variant. Two concurrent postings that touch several products
        therefore acquire locks in the same order and cannot deadlock,
        and the final value never depends on ORM/DB row order.

        Final-price policy (documented): **last successful posting wins**
        per target. Two invoices received at different times leave the
        price of the one that committed last; an older draft posted after
        a newer invoice also wins, because receiving is what expresses
        the operator's current intent. Conflicting prices for the SAME
        target inside one document are rejected at line-resolution time,
        so a single posting can never be order-dependent. A value equal to
        the current effective price is a no-op (no pointless audit row).
        """
        targets: dict[tuple[uuid.UUID, uuid.UUID | None], Decimal] = {}
        for line in purchase.lines:
            if line.selling_price is None:
                continue
            targets[(line.product_id, line.variant_id)] = quantize_money(
                to_decimal(line.selling_price)
            )

        for product_id, variant_id in sorted(
            targets, key=lambda key: (str(key[0]), str(key[1] or ""))
        ):
            target = targets[(product_id, variant_id)]
            product = self.products.get_for_update(product_id)
            if product is None:  # pragma: no cover — FK guarantees existence
                continue
            if product.archived_at is not None:
                logger.warning(
                    "purchase_price_update_skipped_archived",
                    purchase_id=str(purchase.id),
                    product_id=str(product.id),
                )
                continue

            if variant_id is None:
                current = quantize_money(to_decimal(product.price))
                if current == target:
                    continue
                product.price = float(target)
                self._audit(
                    AuditAction.UPDATE,
                    entity_id=product.id,
                    actor_id=actor_id,
                    details=(
                        f"catalog selling price {current} -> {target} "
                        f"from purchase {purchase.invoice_number}"
                    ),
                    entity_type="product",
                )
                continue

            variant = self.variants.get_for_update(variant_id)
            if variant is None:  # pragma: no cover — FK guarantees existence
                continue
            if variant.archived_at is not None:
                logger.warning(
                    "purchase_price_update_skipped_archived_variant",
                    purchase_id=str(purchase.id),
                    variant_id=str(variant.id),
                )
                continue
            current = quantize_money(
                to_decimal(
                    variant.price
                    if variant.price is not None
                    else product.price
                )
            )
            if current == target:
                continue
            variant.price = target
            self._audit(
                AuditAction.UPDATE,
                entity_id=variant.id,
                actor_id=actor_id,
                details=(
                    f"variant selling price {current} -> {target} "
                    f"from purchase {purchase.invoice_number}"
                ),
                entity_type="product_variant",
            )

    # ── Internals: guards / validation ─────────────────────────────────

    def _lock(self, purchase_id: uuid.UUID) -> Purchase:
        purchase = self.repo.get_for_update(purchase_id)
        if purchase is None:
            raise NotFoundError(
                message="Purchase not found",
                details={"purchase_id": str(purchase_id)},
            )
        return purchase

    @staticmethod
    def _require_status(
        purchase: Purchase, *, expected: str, operation: str
    ) -> None:
        status = purchase.status
        if status == expected:
            return
        if operation == "receive":
            if status == PurchaseStatus.RECEIVED.value:
                raise ConflictError(
                    message="Purchase already received",
                    code="PURCHASE_ALREADY_RECEIVED",
                    details={"purchase_id": str(purchase.id)},
                )
            if status == PurchaseStatus.CANCELLED.value:
                raise ConflictError(
                    message="Cancelled purchases are never re-received",
                    code="PURCHASE_ALREADY_CANCELLED",
                    details={"purchase_id": str(purchase.id)},
                )
        else:  # cancel
            if status == PurchaseStatus.CANCELLED.value:
                raise ConflictError(
                    message="Purchase already cancelled",
                    code="PURCHASE_ALREADY_CANCELLED",
                    details={"purchase_id": str(purchase.id)},
                )
            if status == PurchaseStatus.DRAFT.value:
                raise ConflictError(
                    message="Draft purchases are deleted, not cancelled",
                    code="INVALID_PURCHASE_STATE",
                    details={
                        "purchase_id": str(purchase.id),
                        "status": status,
                    },
                )
        raise ConflictError(
            message=f"Purchase cannot be {operation}ed in status {status}",
            code="INVALID_PURCHASE_STATE",
            details={"purchase_id": str(purchase.id), "status": status},
        )

    @staticmethod
    def _require_editable(purchase: Purchase) -> None:
        if purchase.status == PurchaseStatus.RECEIVED.value:
            raise ConflictError(
                message="Received purchases are immutable — cancel instead",
                code="INVALID_PURCHASE_STATE",
                details={
                    "purchase_id": str(purchase.id),
                    "status": purchase.status,
                },
            )
        if purchase.status == PurchaseStatus.CANCELLED.value:
            raise ConflictError(
                message="Cancelled purchases are immutable",
                code="PURCHASE_ALREADY_CANCELLED",
                details={"purchase_id": str(purchase.id)},
            )

    @staticmethod
    def _assert_totals(purchase: Purchase) -> None:
        """Re-assert stored header totals against persisted lines (§16)."""
        subtotal = sum(
            (to_decimal(ln.line_total) for ln in purchase.lines),
            Decimal("0"),
        )
        expected_subtotal = quantize_money(subtotal)
        stored_subtotal = quantize_money(to_decimal(purchase.subtotal))
        expected_total = quantize_money(
            expected_subtotal - to_decimal(purchase.discount)
        )
        stored_total = quantize_money(to_decimal(purchase.total))
        if expected_subtotal != stored_subtotal or expected_total != stored_total:
            raise ConflictError(
                message="Purchase totals are inconsistent with its lines",
                details={
                    "purchase_id": str(purchase.id),
                    "subtotal": f"{stored_subtotal}/{expected_subtotal}",
                    "total": f"{stored_total}/{expected_total}",
                },
            )

    @staticmethod
    def _lines_subtotal(purchase: Purchase) -> Decimal:
        return quantize_money(
            sum(
                (to_decimal(ln.line_total) for ln in purchase.lines),
                Decimal("0"),
            )
        )

    @staticmethod
    def _compute_totals(
        lines: list[dict[str, Any]],
        discount: Decimal,
        paid: Decimal,
    ) -> dict[str, Decimal]:
        subtotal = quantize_money(
            sum((ln["line_total"] for ln in lines), Decimal("0"))
        )
        disc = quantize_money(to_decimal(discount))
        if disc > subtotal:
            raise ValidationError(
                message="Discount cannot exceed the subtotal",
                details={"discount": str(disc), "subtotal": str(subtotal)},
            )
        total = quantize_money(subtotal - disc)
        paid_amount = quantize_money(to_decimal(paid))
        # `paid > total` is legal: the excess is an overpayment (supplier
        # advance) booked at receipt, not a reason to reject the invoice.
        return {
            "subtotal": subtotal,
            "discount": disc,
            "total": total,
            "paid": paid_amount,
        }

    def _resolve_lines(
        self, request_lines: list[PurchaseLineRequest]
    ) -> list[dict[str, Any]]:
        """Validate each line and build its persistence snapshot.

        Raises structured errors (NOT_FOUND for missing products,
        PURCHASE_LINE_INVALID for archived/invalid targets) before any
        row is written. Snapshots mirror GATE 15: name/SKU/unit/cost are
        frozen at document time.
        """
        resolved: list[dict[str, Any]] = []
        # One catalog target may appear on several lines (e.g. the same
        # article split over two supplier lots). Only the price is
        # ambiguous: two DIFFERENT requested prices for one target would
        # make the final catalog value depend on row order, so they are
        # rejected here instead of silently letting one win.
        requested_prices: dict[tuple[uuid.UUID, uuid.UUID | None], Decimal] = {}

        def _register_price(
            target: tuple[uuid.UUID, uuid.UUID | None],
            selling_price: Decimal | None,
            line_index: int,
        ) -> None:
            if selling_price is None:
                return
            price = quantize_money(to_decimal(selling_price))
            previous = requested_prices.get(target)
            if previous is not None and previous != price:
                raise BusinessRuleError(
                    message=(
                        "Conflicting selling prices for the same product "
                        "on one purchase"
                    ),
                    code="PURCHASE_LINE_INVALID",
                    details={
                        "line": line_index,
                        "product_id": str(target[0]),
                        "variant_id": (
                            str(target[1]) if target[1] is not None else None
                        ),
                        "first_selling_price": str(previous),
                        "selling_price": str(price),
                    },
                )
            requested_prices[target] = price

        for idx, req in enumerate(request_lines):
            product = self.products.get_by_id(req.product_id)
            if product is None:
                raise NotFoundError(
                    message="Product not found on purchase line",
                    details={"line": idx, "product_id": str(req.product_id)},
                )
            if product.archived_at is not None:
                raise BusinessRuleError(
                    message="Purchase lines cannot reference archived products",
                    code="PURCHASE_LINE_INVALID",
                    details={"line": idx, "product_id": str(product.id)},
                )

            variant = None
            if req.variant_id is not None:
                variant = self.variants.get_by_id(req.variant_id)
                if (
                    variant is None
                    or variant.product_id != product.id
                    or variant.archived_at is not None
                ):
                    raise BusinessRuleError(
                        message="Purchase line references an invalid variant",
                        code="PURCHASE_LINE_INVALID",
                        details={"line": idx, "variant_id": str(req.variant_id)},
                    )

            unit = None
            if req.purchase_unit_id is not None:
                unit = self.units.get_by_id(req.purchase_unit_id)
                if (
                    unit is None
                    or unit.product_id != product.id
                    or unit.archived_at is not None
                    or to_decimal(unit.multiplier) <= 0
                ):
                    raise BusinessRuleError(
                        message="Purchase line has an invalid purchase unit",
                        code="PURCHASE_LINE_INVALID",
                        details={
                            "line": idx,
                            "purchase_unit_id": str(req.purchase_unit_id),
                        },
                    )

            qty = to_decimal(req.quantity)
            cost = to_decimal(req.unit_cost)
            if unit is not None and qty != qty.to_integral_value():
                # Whole packages only (Phase 6 receive_packages constraint) —
                # rejected at draft time, not deferred to receive time.
                raise BusinessRuleError(
                    message="Package lines must be whole packages",
                    code="PURCHASE_LINE_INVALID",
                    details={"line": idx, "quantity": str(qty)},
                )
            multiplier = to_decimal(unit.multiplier) if unit else Decimal("1")
            base_qty = (qty * multiplier).quantize(QTY_QUANTUM)
            _register_price(
                (product.id, variant.id if variant else None),
                req.selling_price,
                idx,
            )

            name = product.name
            sku = product.sku
            barcode = product.barcode
            if variant is not None:
                name = f"{product.name} ({variant.name})"
                sku = variant.sku or sku
                barcode = variant.barcode or barcode

            resolved.append(
                {
                    "product_id": product.id,
                    "variant_id": variant.id if variant else None,
                    "product_name": name,
                    "product_sku": sku,
                    "product_barcode": barcode,
                    "product_unit": product.unit,
                    "purchase_unit_id": unit.id if unit else None,
                    "purchase_unit_name": unit.name if unit else None,
                    "unit_multiplier": multiplier if unit else None,
                    "quantity": qty,
                    "unit_cost": cost,
                    "base_qty_equivalent": base_qty,
                    "line_total": quantize_money(qty * cost),
                    # Selling price is a CATALOG request, never valuation:
                    # it is snapshotted on the line for the draft round
                    # trip and applied only on receipt.
                    "selling_price": req.selling_price,
                    # Stored explicitly: the per-line stock switch survives
                    # the draft round trip and is enforced by the posting
                    # code, never inferred from the client at receive time.
                    "affects_inventory": bool(req.affects_inventory),
                }
            )
        return resolved

    # ── Audit ──────────────────────────────────────────────────────────

    def _audit(
        self,
        action: AuditAction,
        *,
        entity_id: uuid.UUID,
        actor_id: uuid.UUID | None,
        details: str = "",
        entity_type: str = "purchase",
    ) -> None:
        """Append an audit row inside the current transaction."""
        self.db.add(
            AuditLog(
                user_id=actor_id,
                action=action.value,
                entity_type=entity_type,
                entity_id=entity_id,
                details=details,
            )
        )


# ── Mapping helpers ─────────────────────────────────────────────────────


def _build_line(purchase_id: uuid.UUID, snap: dict[str, Any]) -> PurchaseLine:
    return PurchaseLine(
        purchase_id=purchase_id,
        product_id=snap["product_id"],
        variant_id=snap["variant_id"],
        product_name=snap["product_name"],
        product_sku=snap["product_sku"],
        product_barcode=snap["product_barcode"],
        product_unit=snap["product_unit"],
        unit_cost=float(snap["unit_cost"]),
        quantity=float(snap["quantity"]),
        line_total=float(snap["line_total"]),
        purchase_unit_id=snap["purchase_unit_id"],
        purchase_unit_name=snap["purchase_unit_name"],
        unit_multiplier=snap["unit_multiplier"],
        base_qty_equivalent=snap["base_qty_equivalent"],
        selling_price=snap["selling_price"],
        affects_inventory=snap["affects_inventory"],
    )


def to_response(
    purchase: Purchase,
    *,
    idempotent_replay: bool = False,
    returned_quantities: dict[uuid.UUID, Decimal] | None = None,
    returned_total: Decimal | None = None,
    returns: list[PurchaseReturnResponse] | None = None,
) -> PurchaseResponse:
    """Map a purchase header + lines onto the API response."""
    supplier_name = (
        purchase.supplier.name if purchase.supplier is not None else None
    )
    returned_quantities = returned_quantities or {}
    returns = returns or []
    returned_total = quantize_money(returned_total or Decimal("0"))
    total = quantize_money(to_decimal(purchase.total))
    net_total = quantize_money(max(total - returned_total, Decimal("0")))
    paid = quantize_money(to_decimal(purchase.paid))

    # Return arithmetic per line. Every value comes from the STORED
    # original line plus the CONFIRMED return quantities: stored purchase
    # data is never rewritten (data-integrity rule). Returns are summed
    # across all confirmed return documents, never just the latest one.
    lines: list[PurchaseLineResponse] = []
    original_qty_total = Decimal("0")
    returned_qty_total = Decimal("0")
    remaining_qty_total = Decimal("0")

    # Expected resale benefit — ONE canonical domain calculation. Selling
    # price resolution: the line snapshot wins; otherwise the effective
    # base catalog price (variant price when set, else product price). A
    # missing / zero catalog price is never invented: the line is excluded.
    benefit_inputs: list[BenefitLineInput] = []
    for ln in purchase.lines:
        returned_qty = to_decimal(
            returned_quantities.get(ln.id, Decimal("0"))
        ).quantize(QTY_QUANTUM)
        product = getattr(ln, "product", None)
        variant = getattr(ln, "variant", None)
        catalog_price: Decimal | None = None
        evaluable = product is not None
        if product is not None:
            if variant is not None and variant.price is not None:
                catalog_price = to_decimal(variant.price)
            elif product.price is not None:
                catalog_price = to_decimal(product.price)
        benefit_inputs.append(
            BenefitLineInput(
                line_id=ln.id,
                quantity=to_decimal(ln.quantity),
                unit_cost=to_decimal(ln.unit_cost),
                returned_quantity=returned_qty,
                multiplier=(
                    to_decimal(ln.unit_multiplier)
                    if ln.unit_multiplier is not None
                    else None
                ),
                selling_price=(
                    to_decimal(ln.selling_price)
                    if ln.selling_price is not None
                    else None
                ),
                catalog_price=catalog_price,
                evaluable=evaluable,
            )
        )
    benefit_discount = to_decimal(purchase.discount)
    original_benefit = compute_expected_benefit(
        benefit_inputs, discount=benefit_discount, remaining=False
    )
    remaining_benefit = compute_expected_benefit(
        benefit_inputs, discount=benefit_discount, remaining=True
    )
    benefit_by_line_id = {b.line_id: b for b in benefit_inputs}

    for ln in purchase.lines:
        original_qty = to_decimal(ln.quantity).quantize(QTY_QUANTUM)
        returned_qty = to_decimal(
            returned_quantities.get(ln.id, Decimal("0"))
        ).quantize(QTY_QUANTUM)
        remaining_qty = max(original_qty - returned_qty, Decimal("0"))
        unit_cost = quantize_money(to_decimal(ln.unit_cost))
        line_total = quantize_money(to_decimal(ln.line_total))
        returned_amount = quantize_money(returned_qty * unit_cost)
        original_qty_total += original_qty
        returned_qty_total += returned_qty
        remaining_qty_total += remaining_qty
        benefit_input = benefit_by_line_id.get(ln.id)
        selling_used: Decimal | None = None
        if benefit_input is not None:
            multiplier = (
                to_decimal(ln.unit_multiplier)
                if ln.unit_multiplier is not None
                else Decimal("1")
            )
            if multiplier > 0:
                if ln.selling_price is not None:
                    candidate = to_decimal(ln.selling_price)
                    selling_used = candidate if candidate >= 0 else None
                elif benefit_input.catalog_price is not None:
                    candidate = to_decimal(benefit_input.catalog_price)
                    selling_used = candidate if candidate > 0 else None
        lines.append(
            PurchaseLineResponse(
                id=ln.id,
                product_id=ln.product_id,
                variant_id=ln.variant_id,
                product_name=ln.product_name,
                product_sku=ln.product_sku,
                product_barcode=ln.product_barcode,
                product_unit=ln.product_unit,
                purchase_unit_id=ln.purchase_unit_id,
                purchase_unit_name=ln.purchase_unit_name,
                unit_multiplier=(
                    to_decimal(ln.unit_multiplier)
                    if ln.unit_multiplier is not None
                    else None
                ),
                quantity=original_qty,
                unit_cost=unit_cost,
                base_qty_equivalent=(
                    to_decimal(ln.base_qty_equivalent)
                    if ln.base_qty_equivalent is not None
                    else None
                ),
                line_total=line_total,
                original_line_total=line_total,
                selling_price=(
                    quantize_money(to_decimal(ln.selling_price))
                    if ln.selling_price is not None
                    else None
                ),
                affects_inventory=bool(ln.affects_inventory),
                returned_quantity=returned_qty,
                remaining_returnable_quantity=remaining_qty,
                returned_line_amount=returned_amount,
                net_line_total=quantize_money(
                    max(line_total - returned_amount, Decimal("0"))
                ),
                expected_selling_price=(
                    quantize_money(selling_used)
                    if selling_used is not None
                    else None
                ),
                expected_benefit=original_benefit.line_benefits.get(ln.id),
                remaining_expected_benefit=remaining_benefit.line_benefits.get(
                    ln.id
                ),
            )
        )

    # Supplier money stays separated: the return value applied to the
    # payable, the value that could NOT be applied (no supplier credit or
    # cash refund exists in this model), and the payable that remains.
    applied_reduction = quantize_money(
        sum(
            (
                to_decimal(getattr(row, "payable_reduction", Decimal("0")))
                for row in returns
            ),
            Decimal("0"),
        )
    )
    unapplied_amount = quantize_money(
        sum(
            (
                to_decimal(getattr(row, "unapplied_amount", Decimal("0")))
                for row in returns
            ),
            Decimal("0"),
        )
    )
    net_remaining = quantize_money(
        max(total - paid - applied_reduction, Decimal("0"))
    )
    return PurchaseResponse(
        id=purchase.id,
        invoice_number=purchase.invoice_number,
        status=purchase.status,
        supplier_id=purchase.supplier_id,
        supplier_name=supplier_name,
        user_id=purchase.user_id,
        subtotal=quantize_money(to_decimal(purchase.subtotal)),
        discount=quantize_money(to_decimal(purchase.discount)),
        total=total,
        paid=quantize_money(to_decimal(purchase.paid)),
        remaining=quantize_money(
            max(
                to_decimal(purchase.total) - to_decimal(purchase.paid),
                Decimal("0"),
            )
        ),
        overpayment=quantize_money(
            max(
                to_decimal(purchase.paid) - to_decimal(purchase.total),
                Decimal("0"),
            )
        ),
        registers_payable=bool(purchase.registers_payable),
        note=purchase.note,
        device_id=purchase.device_id,
        client_request_id=purchase.client_request_id,
        purchase_date=purchase.purchase_date,
        received_at=purchase.received_at,
        cancelled_at=purchase.cancelled_at,
        created_at=purchase.created_at,
        updated_at=purchase.updated_at,
        lines=lines,
        returned_total=returned_total,
        net_total=net_total,
        original_quantity_total=original_qty_total.quantize(QTY_QUANTUM),
        returned_quantity_total=returned_qty_total.quantize(QTY_QUANTUM),
        remaining_quantity_total=remaining_qty_total.quantize(QTY_QUANTUM),
        applied_payable_reduction=applied_reduction,
        unapplied_return_amount=unapplied_amount,
        net_remaining=net_remaining,
        returns=returns,
        idempotent_replay=idempotent_replay,
        version=int(getattr(purchase, "version", 1) or 1),
        expected_benefit_total=original_benefit.total,
        expected_benefit_cost=original_benefit.cost_basis,
        expected_benefit_percent=original_benefit.percent,
        expected_benefit_gross_margin_percent=(
            original_benefit.gross_margin_percent
        ),
        expected_benefit_eligible_lines=original_benefit.eligible_lines,
        expected_benefit_excluded_lines=original_benefit.excluded_lines,
        remaining_expected_benefit_total=remaining_benefit.total,
        remaining_expected_benefit_cost=remaining_benefit.cost_basis,
        remaining_expected_benefit_percent=remaining_benefit.percent,
        remaining_expected_benefit_gross_margin_percent=(
            remaining_benefit.gross_margin_percent
        ),
        remaining_expected_benefit_eligible_lines=(
            remaining_benefit.eligible_lines
        ),
        remaining_expected_benefit_excluded_lines=(
            remaining_benefit.excluded_lines
        ),
    )


def _history_item(row) -> PurchaseHistoryItem:
    """Map one labelled history row (repository projection) to the API."""
    multiplier = row["unit_multiplier"]
    base_qty = row["base_qty_equivalent"]
    selling_price = row["line_selling_price"]
    unit_cost = quantize_money(to_decimal(row["unit_cost"]))
    # Cost per BASE unit: the only figure comparable with a purchase in a
    # different package (a Box ×24 at 2 400 is 100 per base unit). Lines
    # already in base units pass through unchanged.
    base_unit_cost = unit_cost
    if multiplier is not None:
        divisor = to_decimal(multiplier)
        if divisor > 0 and divisor != 1:
            base_unit_cost = quantize_money(unit_cost / divisor)
    return PurchaseHistoryItem(
        line_id=row["line_id"],
        purchase_id=row["purchase_id"],
        invoice_number=row["invoice_number"],
        status=row["purchase_status"],
        purchase_date=row["purchase_date"],
        received_at=row["received_at"],
        supplier_id=row["supplier_id"],
        supplier_name=row["supplier_name"],
        supplier_archived=bool(row["supplier_archived_at"]),
        variant_id=row["variant_id"],
        product_unit=row["product_unit"],
        purchase_unit_name=row["purchase_unit_name"],
        unit_multiplier=(
            to_decimal(multiplier) if multiplier is not None else None
        ),
        quantity=to_decimal(row["quantity"]),
        unit_cost=unit_cost,
        line_total=quantize_money(to_decimal(row["line_total"])),
        base_qty_equivalent=(
            to_decimal(base_qty) if base_qty is not None else None
        ),
        base_unit_cost=base_unit_cost,
        selling_price=(
            quantize_money(to_decimal(selling_price))
            if selling_price is not None
            else None
        ),
        affects_inventory=bool(row["affects_inventory"]),
    )
