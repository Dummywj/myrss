"""Authenticated image endpoints that serve only from local content-addressed storage."""

from fastapi import APIRouter, Query, Response
from sqlalchemy import select

from myrss.auth import DB, Owner
from myrss.errors import Problem
from myrss.imagestore import MEDIA_TYPES, NAME, read
from myrss.models import ArticleImage

router = APIRouter(prefix="/api/v1")
HEADERS = {"X-Content-Type-Options": "nosniff", "Cache-Control": "private, max-age=31536000, immutable"}
IMAGE_RESPONSES = {
    200: {
        "description": "Stored image bytes (JPEG, PNG, GIF, WebP or AVIF)",
        "content": {m: {"schema": {"type": "string", "format": "binary"}} for m in MEDIA_TYPES.values()},
    },
    404: {"description": "Image not stored"},
}


def serve(name):
    data = read(name)
    if data is None:
        raise Problem(404, "image_not_found", "图片不存在")
    kind = MEDIA_TYPES[NAME.match(name)[2]]
    headers = HEADERS
    if kind == "image/svg+xml":
        # SVG may embed script; the sandbox CSP keeps it inert even if opened directly.
        headers = {**HEADERS, "Content-Security-Policy": "sandbox; default-src 'none'; style-src 'unsafe-inline'"}
    return Response(data, media_type=kind, headers=headers)


# Registered first so "proxy" is never taken for an image name.
@router.get("/images/proxy", response_class=Response, responses=IMAGE_RESPONSES)
def image_proxy(owner: Owner, db: DB, url: str = Query(max_length=8192)):
    """Compatibility for older clients: look the original URL up in local storage."""
    row = db.scalar(
        select(ArticleImage).where(ArticleImage.source_url == url, ArticleImage.status == "stored")
        .limit(1)
    )
    if row is None:
        raise Problem(404, "image_not_found", "图片尚未本地化")
    return serve(f"{row.sha256}.{row.ext}")


@router.get("/images/{name}", response_class=Response, responses=IMAGE_RESPONSES)
def image(name: str, owner: Owner):
    return serve(name)
