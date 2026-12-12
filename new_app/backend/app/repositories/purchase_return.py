"""Persistence for purchase-return documents."""

from __future__ import annotations

import uuid
from decimal import Decimal

from sqlalchemy import func, select

from app.domain.unit_conversions import to_decimal
from app.models.purchase_return import PurchaseReturn, PurchaseReturnLine
from app.repositories.base import BaseRepository


class PurchaseReturnRepository(BaseRepository[PurchaseReturn]):
    model = PurchaseReturn

    def find_by_client_request_id(
        self, client_request_id: str
    ) -> PurchaseReturn | None:
        return self.db.execute(
            select(PurchaseReturn).where(
                PurchaseReturn.client_request_id == client_request_id
            )
        ).scalar_one_or_none()

    def list_for_purchase(
        self, purchase_id: uuid.UUID
    ) -> list[PurchaseReturn]:
        return list(
            self.db.execute(
                select(PurchaseReturn)
                .where(PurchaseReturn.purchase_id == purchase_id)
                .order_by(
                    PurchaseReturn.return_date.desc(),
                    PurchaseReturn.id.desc(),
                )
            )
            .scalars()
            .all()
        )

    def get_for_purchase(
        self, purchase_id: uuid.UUID, return_id: uuid.UUID
    ) -> PurchaseReturn | None:
        return self.db.execute(
            select(PurchaseReturn).where(
                PurchaseReturn.id == return_id,
                PurchaseReturn.purchase_id == purchase_id,
            )
        ).scalar_one_or_none()

    def returned_quantities(
        self, purchase_id: uuid.UUID
    ) -> dict[uuid.UUID, Decimal]:
        """Sum returned document quantities per original purchase line."""
        rows = self.db.execute(
            select(
                PurchaseReturnLine.purchase_line_id,
                func.sum(PurchaseReturnLine.quantity),
            )
            .join(
                PurchaseReturn,
                PurchaseReturn.id == PurchaseReturnLine.purchase_return_id,
            )
            .where(PurchaseReturn.purchase_id == purchase_id)
            .group_by(PurchaseReturnLine.purchase_line_id)
        ).all()
        return {
            line_id: to_decimal(total or 0) for line_id, total in rows
        }

    def returned_total(self, purchase_id: uuid.UUID) -> Decimal:
        value = self.db.scalar(
            select(func.coalesce(func.sum(PurchaseReturn.total), 0)).where(
                PurchaseReturn.purchase_id == purchase_id
            )
        )
        return to_decimal(value or 0)
