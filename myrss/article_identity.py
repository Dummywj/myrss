"""Stable identity for articles observed by more than one feed."""

from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

# These parameters are added by link trackers and do not identify a document.
_TRACKING_PREFIXES = ("utm_",)
_TRACKING_KEYS = {
    "fbclid",
    "gclid",
    "dclid",
    "mc_cid",
    "mc_eid",
    "ref",
    "ref_src",
    "spm_id_from",
}


def canonical_url(value):
    """Return a conservative URL identity, or ``None`` for a non HTTP URL.

    The original ``Article.url`` is intentionally left untouched for display and
    provenance; this value is only used for matching.  Query parameters are kept
    unless they are widely known tracking parameters, so two real documents are
    never silently collapsed merely because they share a path.
    """

    if not value or not isinstance(value, str):
        return None
    try:
        parsed = urlsplit(value.strip())
        if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
            return None
        host = parsed.hostname.encode("idna").decode().lower()
        port = parsed.port
    except (ValueError, UnicodeError):
        return None
    if port and (parsed.scheme.lower(), port) not in {("http", 80), ("https", 443)}:
        host = f"{host}:{port}"
    path = parsed.path or "/"
    if path != "/":
        path = path.rstrip("/") or "/"
    query = [
        (key, val)
        for key, val in parse_qsl(parsed.query, keep_blank_values=True)
        if key.lower() not in _TRACKING_KEYS
        and not any(key.lower().startswith(prefix) for prefix in _TRACKING_PREFIXES)
    ]
    query.sort()
    return urlunsplit((parsed.scheme.lower(), host, path, urlencode(query), ""))
