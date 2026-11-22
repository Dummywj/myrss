"""Fixed Beijing collection slots, independent of host and user timezones."""

from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo

BEIJING = ZoneInfo("Asia/Shanghai")
GITHUB_DIGEST_WEEKDAYS = frozenset({1, 4, 6})


def latest_slot(at: datetime) -> datetime:
    """Most recent slot, inclusive; older missed slots are intentionally coalesced."""
    if at.tzinfo is None or at.utcoffset() is None:
        raise ValueError("Schedule timestamps must include a timezone")
    local = at.astimezone(BEIJING)
    if local.hour < 3:
        local -= timedelta(days=1)
        hour = 15
    else:
        hour = 15 if local.hour >= 15 else 3
    return local.replace(hour=hour, minute=0, second=0, microsecond=0).astimezone(UTC)


def next_slot(at: datetime) -> datetime:
    """First slot strictly after the supplied instant."""
    return latest_slot(at) + timedelta(hours=12)


def latest_github_digest_slot(at: datetime) -> datetime | None:
    """Return the latest Sun/Tue/Fri 09:00 Beijing time slot at or before ``at``."""
    if at.tzinfo is None or at.utcoffset() is None:
        raise ValueError("Schedule timestamps must include a timezone")
    local = at.astimezone(BEIJING)
    for days_back in range(8):
        candidate = local - timedelta(days=days_back)
        if candidate.weekday() in GITHUB_DIGEST_WEEKDAYS:
            slot = candidate.replace(hour=9, minute=0, second=0, microsecond=0)
            if slot <= local:
                return slot.astimezone(UTC)
    return None


def next_github_digest_slot(at: datetime) -> datetime:
    """Return the first Sun/Tue/Fri 09:00 Beijing time slot strictly after ``at``."""
    if at.tzinfo is None or at.utcoffset() is None:
        raise ValueError("Schedule timestamps must include a timezone")
    local = at.astimezone(BEIJING)
    for days_ahead in range(0, 9):
        candidate = local + timedelta(days=days_ahead)
        if candidate.weekday() in GITHUB_DIGEST_WEEKDAYS:
            slot = candidate.replace(hour=9, minute=0, second=0, microsecond=0)
            if slot > local:
                return slot.astimezone(UTC)
    raise RuntimeError("Unable to find next GitHub digest slot")
