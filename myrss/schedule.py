"""Fixed Beijing collection slots, independent of host and user timezones."""

from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo

BEIJING = ZoneInfo("Asia/Shanghai")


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
