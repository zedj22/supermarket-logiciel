"""Partial purchase-return service.

Creates one append-only return document against a RECEIVED purchase. The
original purchase and its lines are never edited or deleted. Each call runs
in one transaction: return document + lines + stock movements + supplier
payable reduction + audit either all commit or all roll back.

Business rules:
- only received purchases can be returned;
- quantity is in the original line's document unit and may never exceed the
  remaining returnable quantity (purchased - already returned);
- zero/negative quantities and products outside the purchase are rejected;
- repeated client_request_id returns the original document;
- the purchase row is locked, so two returns cannot consume the same
  remaining quantity concurrently.
"""

from __future__ import annotations

import uuid
from datetime import datetime, timezone
from decimal import Decimal

import structlog
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.core.exceptions import (
    ConflictError,
    NotFoundError,
    ValidationError,
)
from app.domain.unit_conversions import QTY_QUANTUM, to_decimal
from app.domain.valuation import quantize_money
from app.models.audit import AuditLog
from app.models.enums import AuditAction, PurchaseStatus
from app.models.purchase_return import PurchaseReturn, PurchaseReturnLine
from app.models.supplier_ledger import SupplierLedgerEntry
from app.repositories.party import SupplierRepository
from app.repositories.purchase import (
    PurchaseRepository,
    SupplierLedgerEntryRepository,
)
from app.repositories.purchase_return import PurchaseReturnRepository
from app.schemas.purchase import (
    PurchaseReturnCreateRequest,
    PurchaseReturnLineResponse,
    PurchaseReturnListResponse,
    PurchaseReturnResponse,
)
from app.services.base import BaseService
from app.services.inventory import InventoryService

logger = structlog.get_logger(__name__)

_ZERO = Decimal("0")


def _generate_return_number() -> str:
    now = datetime.now(timezone.utc)
    suffix = uuid.uuid4().hex[:4]
    return (
        f"PRET-{now.strftime('%Y%m%d-%H%M%S')}-"
        f"{now.microsecond // 1000:03d}-{suffix}"
    )


def to_return_response(ret: PurchaseReturn, *, replay: bool = False) -> PurchaseReturnResponse:
    supplier_name = ret.supplier.name if ret.supplier is not None else None
    return PurchaseReturnResponse(
        id=ret.id,
        return_number=ret.return_number,
        purchase_id=ret.purchase_id,
        invoice_number=ret.purchase.invoice_number if ret.purchase else "",
        supplier_id=ret.supplier_id,
        supplier_name=supplier_name,
        user_id=ret.user_id,
        reason=ret.reason,
        subtotal=quantize_money(to_decimal(ret.subtotal)),
        total=quantize_money(to_decimal(ret.total)),
        payable_reduction=quantize_money(
            to_decimal(ret.payable_reduction)
        ),
        unapplied_amount=quantize_money(
            to_decimal(ret.unapplied_amount)
        ),
        note=ret.note,
        device_id=ret.device_id,
        client_request_id=ret.client_request_id,
        return_date=ret.return_date,
        lines=[
            PurchaseReturnLineResponse(
                id=ln.id,
                purchase_line_id=ln.purchase_line_id,
                product_id=ln.product_id,
                variant_id=ln.variant_id,
                product_name=ln.product_name,
                product_sku=ln.product_sku,
                product_barcode=ln.product_barcode,
                product_unit=ln.product_unit,
                purchase_unit_name=ln.purchase_unit_name,
                unit_multiplier=(
                    to_decimal(ln.unit_multiplier)
                    if ln.unit_multiplier is not None
                    else None
                ),
                quantity=to_decimal(ln.quantity),
                quantity_base=to_decimal(ln.quantity_base),
                unit_cost=quantize_money(to_decimal(ln.unit_cost)),
                line_total=quantize_money(to_decimal(ln.line_total)),
                affects_inventory=ln.affects_inventory,
            )
            for ln in ret.lines
        ],
        idempotent_replay=replay,
    )


class PurchaseReturnService(BaseService):
    def __init__(self, db: Session):
        super().__init__(db)
        self.purchases = PurchaseRepository(db)
        self.returns = PurchaseReturnRepository(db)
        self.suppliers = SupplierRepository(db)
        self.ledger = SupplierLedgerEntryRepository(db)
        self.inventory = InventoryService(db)

    def list_for_purchase(self, purchase_id: uuid.UUID) -> PurchaseReturnListResponse:
        purchase = self.purchases.get_by_id_or_none(purchase_id)
        if purchase is None:
            raise NotFoundError(
                message="Purchase not found",
                details={"purchase_id": str(purchase_id)},
            )
        rows = self.returns.list_for_purchase(purchase_id)
        return PurchaseReturnListResponse(
            items=[to_return_response(r) for r in rows], total=len(rows)
        )

    def get(
        self, purchase_id: uuid.UUID, return_id: uuid.UUID
    ) -> PurchaseReturnResponse:
        row = self.returns.get_for_purchase(purchase_id, return_id)
        if row is None:
            raise NotFoundError(
                message="Purchase return not found",
                details={
                    "purchase_id": str(purchase_id),
                    "return_id": str(return_id),
                },
            )
        return to_return_response(row)

    def create(
        self,
        purchase_id: uuid.UUID,
        request: PurchaseReturnCreateRequest,
        *,
        actor_id: uuid.UUID | None,
    ) -> PurchaseReturnResponse:
        crid = request.client_request_id.strip()
        existing = self.returns.find_by_client_request_id(crid)
        if existing is not None:
            if existing.purchase_id != purchase_id:
                raise ConflictError(
                    message="client_request_id belongs to another purchase",
                    code="IDEMPOTENCY_CONFLICT",
                )
            return to_return_response(existing, replay=True)

        quantities: dict[uuid.UUID, Decimal] = {}
        for item in request.lines:
            if item.purchase_line_id in quantities:
                raise ValidationError(
                    message="Duplicate purchase line in return request",
                    details={"purchase_line_id": str(item.purchase_line_id)},
                )
            quantities[item.purchase_line_id] = quantize_money(
                to_decimal(item.quantity)
            )

        try:
            with self.transaction():
                purchase = self.purchases.get_for_update(purchase_id)
                if purchase is None:
                    raise NotFoundError(
                        message="Purchase not found",
                        details={"purchase_id": str(purchase_id)},
                    )
                if purchase.status != PurchaseStatus.RECEIVED.value:
                    raise ConflictError(
                        message="Only received purchases can be returned",
                        code="INVALID_PURCHASE_STATE",
                        details={"status": purchase.status},
                    )
                by_id = {line.id: line for line in purchase.lines}
                unknown = set(quantities) - set(by_id)
                if unknown:
                    raise ValidationError(
                        message="Product is not part of this purchase",
                        details={"purchase_line_id": str(sorted(unknown)[0])},
                    )

                already = self.returns.returned_quantities(purchase_id)
                lines: list[PurchaseReturnLine] = []
                total = _ZERO
                for line_id, qty in quantities.items():
                    if qty <= 0:
                        raise ValidationError(
                            message="Return quantity must be greater than zero",
                            details={"purchase_line_id": str(line_id)},
                        )
                    line = by_id[line_id]
                    purchased = to_decimal(line.quantity)
                    returned_before = to_decimal(already.get(line_id, _ZERO))
                    remaining = (purchased - returned_before).quantize(
                        QTY_QUANTUM
                    )
                    if qty > remaining:
                        raise ValidationError(
                            message=(
                                "Return quantity exceeds the remaining "
                                "returnable quantity"
                            ),
                            details={
                                "purchase_line_id": str(line_id),
                                "purchased": str(purchased),
                                "returned": str(returned_before),
                                "remaining": str(remaining),
                                "requested": str(qty),
                            },
                        )
                    multiplier = to_decimal(line.unit_multiplier or 1)
                    base_qty = (qty * multiplier).quantize(QTY_QUANTUM)
                    line_total = quantize_money(
                        qty * quantize_money(to_decimal(line.unit_cost))
                    )
                    total += line_total
                    lines.append(
                        PurchaseReturnLine(
                            purchase_line_id=line.id,
                            product_id=line.product_id,
                            variant_id=line.variant_id,
                            product_name=line.product_name,
                            product_sku=line.product_sku,
                            product_barcode=line.product_barcode,
                            product_unit=line.product_unit,
                            purchase_unit_name=line.purchase_unit_name,
                            unit_multiplier=line.unit_multiplier,
                            quantity=float(qty),
                            quantity_base=float(base_qty),
                            unit_cost=float(
                                quantize_money(to_decimal(line.unit_cost))
                            ),
                            line_total=float(line_total),
                            affects_inventory=line.affects_inventory,
                        )
                    )

                total = quantize_money(total)
                if total <= 0:
                    raise ValidationError(
                        message="Return total must be greater than zero"
                    )
                ret = PurchaseReturn(
                    return_number=_generate_return_number(),
                    purchase_id=purchase.id,
                    supplier_id=purchase.supplier_id,
                    user_id=actor_id,
                    reason=request.reason,
                    subtotal=float(total),
                    total=float(total),
                    note=request.note,
                    device_id=request.device_id or purchase.device_id,
                    client_request_id=crid,
                    return_date=datetime.now(timezone.utc),
                    lines=lines,
                )
                self.db.add(ret)
                self.db.flush()

                self.inventory.return_purchase_lines(
                    purchase,
                    quantities,
                    return_document_id=ret.id,
                    return_number=ret.return_number,
                    user_id=actor_id,
                    device_id=ret.device_id,
                )

                # Reduce only the purchase's STILL-UNPAID amount. A fully
                # paid invoice therefore creates no supplier credit: the
                # existing accounting model never posts cash/advance credit
                # from a return. Any paid portion is stated in the note.
                reduction = _ZERO
                already_total = quantize_money(
                    self.returns.returned_total(purchase.id) - total
                )
                unpaid_before = quantize_money(
                    max(
                        to_decimal(purchase.total)
                        - to_decimal(purchase.paid)
                        - already_total,
                        _ZERO,
                    )
                )
                if purchase.supplier_id is not None and purchase.registers_payable:
                    reduction = quantize_money(min(total, unpaid_before))
                    if reduction > 0:
                        supplier = self.suppliers.get_for_update(
                            purchase.supplier_id
                        )
                        if supplier is None:  # pragma: no cover
                            raise NotFoundError(
                                message="Supplier not found",
                                details={"supplier_id": str(purchase.supplier_id)},
                            )
                        shortfall = quantize_money(total - reduction)
                        note = (
                            f"Purchase return {ret.return_number} on "
                            f"{purchase.invoice_number}"
                        )
                        if shortfall > 0:
                            note += (
                                f" (paid portion {shortfall} not credited — "
                                "no cash refund)"
                            )
                        self.db.add(
                            SupplierLedgerEntry(
                                supplier_id=supplier.id,
                                entry_type="purchase_return",
                                amount=float(reduction),
                                reference_purchase_id=purchase.id,
                                note=note,
                                user_id=actor_id,
                            )
                        )
                        supplier.balance = float(
                            quantize_money(
                                to_decimal(supplier.balance) - reduction
                            )
                        )
                        self.db.flush()
                        expected = quantize_money(
                            self.ledger.ledger_sum_for_supplier(supplier.id)
                        )
                        actual = quantize_money(to_decimal(supplier.balance))
                        if expected != actual:
                            raise ConflictError(
                                message=(
                                    "Supplier ledger/balance mismatch after "
                                    "return"
                                ),
                                details={
                                    "supplier_id": str(supplier.id),
                                    "ledger_sum": str(expected),
                                    "balance": str(actual),
                                },
                            )

                # The part that no payable can absorb (paid purchase, no
                # supplier, or no registered payable) stays explicit on the
                # return document. The current model has no supplier credit
                # or refund account, so no ledger row is invented for it.
                ret.payable_reduction = float(reduction)
                ret.unapplied_amount = float(
                    quantize_money(total - reduction)
                )
                self.db.add(
                    AuditLog(
                        action=AuditAction.RETURN.value,
                        entity_type="purchase",
                        entity_id=purchase.id,
                        user_id=actor_id,
                        module="purchases",
                        details=(
                            f"return {ret.return_number}: {len(lines)} lines, "
                            f"total {total}, payable -{reduction}, "
                            f"unapplied {ret.unapplied_amount}"
                        ),
                    )
                )
                self.db.flush()
                return_id = ret.id

            saved = self.returns.get_by_id(return_id)
            if saved is None:  # pragma: no cover
                raise ConflictError(message="Return committed but not readable")
            logger.info(
                "purchase_return_created",
                purchase_id=str(purchase_id),
                return_id=str(return_id),
                total=str(total),
            )
            return to_return_response(saved)
        except IntegrityError:
            winner = self.returns.find_by_client_request_id(crid)
            if winner is not None and winner.purchase_id == purchase_id:
                return to_return_response(winner, replay=True)
            raise

    # Exposed for the purchase detail response.
    def return_history(self, purchase_id: uuid.UUID) -> list[PurchaseReturn]:
        return self.returns.list_for_purchase(purchase_id)

    def returned_quantities(
        self, purchase_id: uuid.UUID
    ) -> dict[uuid.UUID, Decimal]:
        return self.returns.returned_quantities(purchase_id)

    def returned_total(self, purchase_id: uuid.UUID) -> Decimal:
        return self.returns.returned_total(purchase_id)
