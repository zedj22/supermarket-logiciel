"""Store-timezone calendar-day helpers.

Calendar filters (``date_from`` / ``date_to``) arrive from the UI as local
calendar dates.  PostgreSQL stores business timestamps as ``timestamptz``
(UTC instants), so the local boundaries must be converted to UTC exactly
once, as a half-open interval:

    [date_from 00:00 local, (date_to + 1 day) 00:00 local)

The conversion uses the IANA zone via :mod:`zoneinfo`, never a hard-coded
offset, so DST and historical zone rules stay correct.
"""

from __future__ import annotations

from datetime import date, datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

#: Default store timezone (Algeria: UTC+1 all year, no DST).
DEFAULT_STORE_TIMEZONE = "Africa/Algiers"


class InvalidTimezoneError(ValueError):
    """Raised when a timezone name is not a valid IANA zone."""


def resolve_timezone(name: str | None = None) -> ZoneInfo:
    """Resolve an IANA timezone name, falling back to the store default."""
    key = (name or "").strip() or DEFAULT_STORE_TIMEZONE
    try:
        return ZoneInfo(key)
    except (ZoneInfoNotFoundError, ValueError) as exc:
        raise InvalidTimezoneError(key) from exc


def local_date_window_utc(
    date_from: date,
    date_to: date,
    tz_name: str | None = None,
) -> tuple[datetime, datetime]:
    """Return the UTC half-open interval for inclusive local calendar days.

    ``date_from`` starts at local midnight (inclusive).  ``date_to`` ends at
    the following local midnight (exclusive), so the whole selected end day
    is included and the next day is not.
    """
    tz = resolve_timezone(tz_name)
    start_local = datetime.combine(date_from, time.min, tzinfo=tz)
    end_local = datetime.combine(date_to + timedelta(days=1), time.min, tzinfo=tz)
    return start_local.astimezone(timezone.utc), end_local.astimezone(timezone.utc)
