"""Explicit publication evidence; partial month/day and relative times are unknown."""

import re
from datetime import UTC, datetime
from zoneinfo import ZoneInfo


def publication_date(value):
    value = (value or "").strip()
    try:
        if re.fullmatch(r"\d{10}|\d{13}", value):
            return datetime.fromtimestamp(int(value) / (1000 if len(value) == 13 else 1), UTC)
        if re.fullmatch(r"\d{4}-\d\d-\d\dT.*(?:Z|[+-]\d\d:\d\d)", value):
            return datetime.fromisoformat(value.replace("Z", "+00:00"))
        match = re.search(
            r"(?<!\d)(20\d\d)[年/-](\d{1,2})[月/-](\d{1,2})日?(?:[ T]+(\d{1,2}):(\d\d)(?::(\d\d))?)?(?!\d)",
            value,
        )
        if match:
            year, month, day, hour, minute, second = match.groups()
            return datetime(
                int(year),
                int(month),
                int(day),
                int(hour or 0),
                int(minute or 0),
                int(second or 0),
                tzinfo=ZoneInfo("Asia/Shanghai"),
            )
    except (ValueError, OverflowError, OSError):
        pass
    return None


def valid_publication(value, stamp):
    return value is not None and datetime(2000, 1, 1, tzinfo=UTC) <= value <= stamp
