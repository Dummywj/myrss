"""Authenticated, bounded CDN image proxy using the collector's pinned public DNS."""

from fastapi import APIRouter, Query, Response

from myrss.auth import Owner
from myrss.collector import FetchError, fetch
from myrss.display import image_referer
from myrss.errors import Problem

router = APIRouter(prefix="/api/v1")


@router.get(
    "/images/proxy",
    response_class=Response,
    responses={
        200: {
            "description": "CDN image bytes (JPEG, PNG, GIF, WebP or AVIF)",
            "content": {
                "image/jpeg": {"schema": {"type": "string", "format": "binary"}},
                "image/png": {"schema": {"type": "string", "format": "binary"}},
                "image/gif": {"schema": {"type": "string", "format": "binary"}},
                "image/webp": {"schema": {"type": "string", "format": "binary"}},
                "image/avif": {"schema": {"type": "string", "format": "binary"}},
            },
        },
        502: {"description": "Upstream image unavailable"},
    },
)
def image_proxy(owner: Owner, url: str = Query(max_length=8192)):
    image_referer(url)
    try:
        result = fetch(url, image=True)
    except FetchError:
        raise Problem(502, "image_fetch_failed", "原站图片暂时无法加载") from None
    return Response(
        result["content"],
        media_type=result["content_type"],
        headers={
            "X-Content-Type-Options": "nosniff",
        },
    )
