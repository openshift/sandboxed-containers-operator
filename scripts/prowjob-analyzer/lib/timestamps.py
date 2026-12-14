"""Normalize source timestamps without changing unrecognized values."""

from datetime import datetime, timezone
from email.utils import parsedate_to_datetime


def utc_timestamp(value: str) -> str:
    """Return an ISO UTC timestamp; assume UTC when no offset is present."""
    if not value or not isinstance(value, str):
        return value
    try:
        text = value.strip()
        if text.endswith(' UTC'):
            text = text[:-4] + '+00:00'
        try:
            dt = datetime.fromisoformat(text.replace('Z', '+00:00'))
        except ValueError:
            dt = parsedate_to_datetime(text)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')
    except (ValueError, TypeError, OverflowError):
        return value
