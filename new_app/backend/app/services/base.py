"""Service base class and transaction management.

Services handle application/business orchestration:
- Transaction boundaries (commit/rollback)
- Coordinating multiple repositories
- Enforcing business rules
- Mapping domain errors

Services do NOT:
- Return FastAPI Response objects
- Depend on HTTP Request
- Directly manipulate response headers

Transaction policy:
- Services own the transaction boundary.
- The service creates a session, performs operations, and commits.
- On failure, the service rolls back and raises an appropriate AppError.
"""

from __future__ import annotations

from collections.abc import Callable, Generator
from contextlib import contextmanager
from typing import Any

import structlog
from sqlalchemy.orm import Session

from sqlalchemy.exc import SQLAlchemyError

from app.core.exceptions import AppError, DatabaseError, translate_db_error

logger = structlog.get_logger(__name__)

#: Session marker used by :meth:`BaseService.atomic` to make nested
#: ``transaction()`` calls join one outer transaction instead of committing.
ATOMIC_KEY = "_service_atomic_depth"


def _rollback_all(db: Session) -> None:
    """Roll back every open savepoint, then the outer transaction.

    ``Session.rollback()`` alone stops at the innermost nested
    transaction, so a discarded savepoint could otherwise leave the
    outer transaction open — and a later commit would persist exactly the
    rows the caller meant to throw away.
    """
    for _ in range(16):
        if not db.in_nested_transaction():
            break
        db.rollback()
    db.rollback()


class BaseService:
    """Base class for application services.

    Provides transaction management and common patterns.
    Domain services should extend this class.
    """

    def __init__(self, db: Session):
        self.db = db

    @contextmanager
    def atomic(self) -> Generator[Session, None, None]:
        """Run every nested ``transaction()`` as ONE transaction.

        A multi-row operation (a product import) must commit all rows or
        none: a failure in the middle may never leave a half-applied
        file behind. While this context is active, every service sharing
        the same session participates in it — ``transaction()`` then
        neither commits nor rolls back, it simply joins the work — and
        this context commits once at the end (or rolls everything back on
        any error).

        Row isolation inside the block is still possible with
        ``session.begin_nested()`` savepoints, which release/roll back
        without ending the outer transaction.

        The marker lives on ``session.info`` because the participating
        services are separate objects (ProductService inside
        ProductTransferService) that only share the session.
        """
        depth = self.db.info.get(ATOMIC_KEY, 0)
        self.db.info[ATOMIC_KEY] = depth + 1
        try:
            yield self.db
            if depth == 0:
                self.db.commit()
        except AppError:
            if depth == 0:
                _rollback_all(self.db)
            raise
        except SQLAlchemyError as exc:
            if depth == 0:
                _rollback_all(self.db)
                logger.error(
                    "atomic_transaction_failed",
                    exc_type=type(exc).__name__,
                    exc_message=str(exc),
                )
                raise translate_db_error(exc) from exc
            raise
        except Exception:
            if depth == 0:
                _rollback_all(self.db)
            raise
        finally:
            if depth == 0:
                self.db.info.pop(ATOMIC_KEY, None)
            else:
                self.db.info[ATOMIC_KEY] = depth

    @contextmanager
    def transaction(self) -> Generator[Session, None, None]:
        """Context manager that provides transactional behavior.

        Yields the session. On success, commits. On failure, rolls back
        and translates the database exception into an AppError.

        Usage:
            with self.transaction() as tx:
                repo.create(entity)
                # auto-commits on exit, auto-rolls-back on exception
        """
        try:
            yield self.db
            if self.db.info.get(ATOMIC_KEY):
                # An outer atomic() owns the boundary: joining its
                # transaction must not commit a half-finished batch.
                return
            self.db.commit()
        except AppError:
            if not self.db.info.get(ATOMIC_KEY):
                self.db.rollback()
            raise
        except SQLAlchemyError as exc:
            if self.db.info.get(ATOMIC_KEY):
                # Joining an outer atomic() transaction: the owner decides
                # whether to roll back, and translation happens there — a
                # row-level catch must never mistake a broken session for
                # a validation error.
                raise
            self.db.rollback()
            logger.error(
                "transaction_failed",
                exc_type=type(exc).__name__,
                exc_message=str(exc),
            )
            raise translate_db_error(exc) from exc
        except Exception:
            if not self.db.info.get(ATOMIC_KEY):
                self.db.rollback()
            raise

    def run_in_transaction(self, fn: Callable[[Session], Any]) -> Any:
        """Execute a callable within a transaction boundary.

        Commits on success, rolls back on failure.

        Args:
            fn: A callable that takes a Session and returns a result.

        Returns:
            The return value of fn.

        Raises:
            AppError: Translated from any database error.
        """
        try:
            result = fn(self.db)
            self.db.commit()
            return result
        except AppError:
            self.db.rollback()
            raise
        except SQLAlchemyError as exc:
            self.db.rollback()
            logger.error(
                "transaction_failed",
                exc_type=type(exc).__name__,
                exc_message=str(exc),
            )
            raise translate_db_error(exc) from exc
        except Exception:
            self.db.rollback()
            raise
        return result
