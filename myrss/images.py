"""Authenticated image endpoints that serve only from local content-addressed storage."""

import logging
from typing import Annotated

from fastapi import APIRouter, Header, Query, Response
from sqlalchemy import select

from myrss import imagestore
from myrss.auth import DB, Owner
from myrss.errors import Problem
from myrss.models import ArticleImage

log = logging.getLogger(__name__)
router = APIRouter(prefix="/api/v1")
HEADERS = {"X-Content-Type-Options": "nosniff", "Cache-Control": "private, max-age=31536000, immutable"}
IMAGE_RESPONSES = {
    200: {
        "description": "Stored image bytes (JPEG, PNG, GIF, WebP or AVIF)",
        "content": {
            media: {"schema": {"type": "string", "format": "binary"}}
            for media in imagestore.MEDIA_TYPES.values()
        },
    },
    404: {"description": "Image not stored"},
}


def serve(name, width=None, if_none_match=None):
    source = imagestore.path_for(name)
    if source is None:
        log.warning("image_serve_error status=404 reason=invalid_name width=%s", width)
        raise Problem(404, "image_not_found", "图片不存在")
    if not source.is_file():
        log.warning("image_serve_error status=404 reason=not_found name=%s width=%s", name, width)
        raise Problem(404, "image_not_found", "图片不存在")
    sha, ext = name.rsplit(".", 1)
    etag = f'"{sha}"'
    variant_path = data = None
    if width is not None:
        snapped = imagestore.snap_width(width)
        resized = imagestore.variant(name, snapped)
        if resized is not None:
            variant_path, data = resized
            ext = variant_path.suffix[1:]
            etag = f'"{sha}-w{snapped}.{ext}"'
    headers = {**HEADERS, "ETag": etag}
    candidates = {value.strip().removeprefix("W/") for value in (if_none_match or "").split(",")}
    if etag in candidates or "*" in candidates:
        return Response(status_code=304, headers=headers)
    if data is None:
        data = variant_path.read_bytes() if variant_path else imagestore.read(name)
        if data is None:
            log.warning("image_serve_error status=404 reason=read_failed name=%s width=%s", name, width)
            raise Problem(404, "image_not_found", "图片不存在")
    kind = imagestore.MEDIA_TYPES[ext]
    if kind == "image/svg+xml":
        # SVG may embed script; the sandbox CSP keeps it inert even if opened directly.
        headers["Content-Security-Policy"] = "sandbox; default-src 'none'; style-src 'unsafe-inline'"
    return Response(data, media_type=kind, headers=headers)


# Registered first so "proxy" is never taken for an image name.
@router.get("/images/proxy", response_class=Response, responses=IMAGE_RESPONSES)
def image_proxy(
    owner: Owner, db: DB, url: str = Query(max_length=8192),
    if_none_match: Annotated[str | None, Header()] = None,
):
    """Compatibility for older clients: look the original URL up in local storage."""
    row = db.scalar(
        select(ArticleImage).where(ArticleImage.source_url == url, ArticleImage.status == "stored")
        .limit(1)
    )
    if row is None:
        log.warning("image_proxy_error status=404 reason=not_localized")
        raise Problem(404, "image_not_found", "图片尚未本地化")
    return serve(f"{row.sha256}.{row.ext}", if_none_match=if_none_match)


@router.get("/images/{name}", response_class=Response, responses=IMAGE_RESPONSES)
def image(
    name: str,
    owner: Owner,
    w: Annotated[int | None, Query(ge=1, le=10000, description="Target width, snapped up to 240/480/960/1600; never upscales")] = None,
    if_none_match: Annotated[str | None, Header()] = None,
):
    return serve(name, w, if_none_match)
