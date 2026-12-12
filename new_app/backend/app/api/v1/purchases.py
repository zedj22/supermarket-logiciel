"""Purchases API (Phase 11).

Endpoints:
- GET    /api/v1/purchases                 — list (q / status / supplier filters)
- POST   /api/v1/purchases                 — create (receive=true posts atomically)
- GET    /api/v1/purchases/{id}            — header + lines
- PUT    /api/v1/purchases/{id}            — partial edit (draft only)
- POST   /api/v1/purchases/{id}/receive    — draft -> received (atomic posting)
- POST   /api/v1/purchases/{id}/cancel     — received -> cancelled (reversal)
- DELETE /api/v1/purchases/{id}            — hard delete (draft only, 204)

RBAC (decision record §19): list/detail PURCHASE_VIEW; create/edit/
receive PURCHASE_CREATE; cancel/delete PURCHASE_DELETE (no new scopes).
"""

from __future__ import annotations

import uuid

from fastapi import APIRouter, Depends, Query, Response
from sqlalchemy.orm import Session

from app.api.dependencies import require_permission
from app.core.constants import MAX_PAGE_SIZE
from app.db.session import get_db
from app.models.enums import PermissionScope
from app.models.user import User
from app.schemas.purchase import (
    PurchaseCreateRequest,
    PurchaseHistoryResponse,
    PurchaseListResponse,
    PurchaseResponse,
    PurchaseReturnCreateRequest,
    PurchaseReturnListResponse,
    PurchaseReturnResponse,
    PurchaseUpdateRequest,
)
from app.services.purchase_returns import PurchaseReturnService
from app.services.purchases import PurchaseService, to_response

router = APIRouter()

DEFAULT_PAGE_SIZE = 20


def _get_service(db: Session = Depends(get_db)) -> PurchaseService:
    return PurchaseService(db)


def _get_return_service(
    db: Session = Depends(get_db),
) -> PurchaseReturnService:
    return PurchaseReturnService(db)


# ── Reads ───────────────────────────────────────────────────────────────


@router.get(
    "",
    response_model=PurchaseListResponse,
    summary="List purchases",
    tags=["purchases"],
)
def list_purchases(
    page: int = Query(1, ge=1),
    page_size: int = Query(DEFAULT_PAGE_SIZE, ge=1, le=MAX_PAGE_SIZE),
    q: str | None = Query(None, max_length=200),
    status: str | None = Query(None, max_length=20),
    supplier_id: uuid.UUID | None = Query(None),
    user: User = Depends(require_permission(PermissionScope.PURCHASE_VIEW)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseListResponse:
    """Paginated purchase history; ``q`` matches invoice/supplier/note."""
    return service.list(
        page=page,
        page_size=page_size,
        q=q,
        status=status,
        supplier_id=supplier_id,
    )


@router.get(
    "/history",
    response_model=PurchaseHistoryResponse,
    summary="Product purchase history",
    tags=["purchases"],
)
def product_purchase_history(
    product_id: uuid.UUID = Query(..., description="Product to inspect"),
    variant_id: uuid.UUID | None = Query(
        None, description="Restrict history to one variant"
    ),
    base_only: bool = Query(
        False,
        description="Only lines recorded without a variant (base product)",
    ),
    page: int = Query(1, ge=1),
    page_size: int = Query(DEFAULT_PAGE_SIZE, ge=1, le=MAX_PAGE_SIZE),
    user: User = Depends(require_permission(PermissionScope.PURCHASE_VIEW)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseHistoryResponse:
    """READ-ONLY receipt history of ONE product, newest first.

    Drafts and cancelled documents are excluded (they posted nothing or
    were reversed), so the latest row is a valid cost suggestion. The
    response also carries the product's current base catalog price.

    ``variant_id`` scopes the history (and its ``latest`` suggestion) to a
    single variant; ``base_only`` restricts it to lines recorded without a
    variant. Without either, every line of the product is returned — the
    read-only history dialog uses that broader view.

    Declared BEFORE ``/{purchase_id}`` so the literal path is not
    consumed by the UUID route.
    """
    return service.product_history(
        product_id,
        page=page,
        page_size=page_size,
        variant_id=variant_id,
        base_only=base_only,
    )


@router.get(
    "/{purchase_id}",
    response_model=PurchaseResponse,
    summary="Get purchase",
    tags=["purchases"],
)
def get_purchase(
    purchase_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_VIEW)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseResponse:
    """Purchase detail: header + snapshot lines + return tracking."""
    return service.detail(purchase_id)


@router.get(
    "/{purchase_id}/returns",
    response_model=PurchaseReturnListResponse,
    summary="List purchase returns",
    tags=["purchases"],
)
def list_purchase_returns(
    purchase_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_VIEW)),
    service: PurchaseReturnService = Depends(_get_return_service),
) -> PurchaseReturnListResponse:
    """Return history of one purchase, newest first."""
    return service.list_for_purchase(purchase_id)


@router.get(
    "/{purchase_id}/returns/{return_id}",
    response_model=PurchaseReturnResponse,
    summary="Get purchase return",
    tags=["purchases"],
)
def get_purchase_return(
    purchase_id: uuid.UUID,
    return_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_VIEW)),
    service: PurchaseReturnService = Depends(_get_return_service),
) -> PurchaseReturnResponse:
    """One return document, scoped to its original purchase."""
    return service.get(purchase_id, return_id)


@router.post(
    "/{purchase_id}/returns",
    response_model=PurchaseReturnResponse,
    status_code=201,
    summary="Create partial purchase return",
    tags=["purchases"],
)
def create_purchase_return(
    purchase_id: uuid.UUID,
    request: PurchaseReturnCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_CREATE)),
    service: PurchaseReturnService = Depends(_get_return_service),
) -> PurchaseReturnResponse:
    """Post one partial return atomically (stock + payable + audit)."""
    return service.create(purchase_id, request, actor_id=user.id)


# ── Writes ──────────────────────────────────────────────────────────────


@router.post(
    "",
    response_model=PurchaseResponse,
    status_code=201,
    summary="Create purchase",
    tags=["purchases"],
)
def create_purchase(
    request: PurchaseCreateRequest,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_CREATE)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseResponse:
    """Create a purchase.

    ``receive=true`` (default) creates AND receives the document in ONE
    atomic transaction (stock + PMP + movements + payable + audit);
    ``receive=false`` saves an editable draft with no side effects.
    A repeated ``client_request_id`` returns the original document.
    """
    purchase, replay = service.create(request, actor_id=user.id)
    return to_response(purchase, idempotent_replay=replay)


@router.put(
    "/{purchase_id}",
    response_model=PurchaseResponse,
    summary="Update purchase draft",
    tags=["purchases"],
)
def update_purchase(
    purchase_id: uuid.UUID,
    request: PurchaseUpdateRequest,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_CREATE)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseResponse:
    """Partial update of a DRAFT purchase; received/cancelled are immutable."""
    return to_response(
        service.update(purchase_id, request, actor_id=user.id)
    )


@router.post(
    "/{purchase_id}/receive",
    response_model=PurchaseResponse,
    summary="Receive purchase",
    tags=["purchases"],
)
def receive_purchase(
    purchase_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_CREATE)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseResponse:
    """draft -> received: stock, PMP, movements and payable post atomically.

    Idempotency is the FOR UPDATE state guard: a duplicate request
    returns 409 PURCHASE_ALREADY_RECEIVED (stock never doubles).
    """
    return to_response(service.receive(purchase_id, actor_id=user.id))


@router.post(
    "/{purchase_id}/cancel",
    response_model=PurchaseResponse,
    summary="Cancel purchase",
    tags=["purchases"],
)
def cancel_purchase(
    purchase_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_DELETE)),
    service: PurchaseService = Depends(_get_service),
) -> PurchaseResponse:
    """received -> cancelled: symmetric reversal (stock, packaging,
    payable capped at current balance). PMP is never recomputed."""
    return to_response(service.cancel(purchase_id, actor_id=user.id))


@router.delete(
    "/{purchase_id}",
    status_code=204,
    response_class=Response,
    summary="Delete purchase draft",
    tags=["purchases"],
)
def delete_purchase(
    purchase_id: uuid.UUID,
    user: User = Depends(require_permission(PermissionScope.PURCHASE_DELETE)),
    service: PurchaseService = Depends(_get_service),
) -> Response:
    """Hard-delete a DRAFT (audited). Received documents are cancelled
    instead — append-only document rule (Phase 0 rule 4)."""
    service.delete(purchase_id, actor_id=user.id)
    return Response(status_code=204)
