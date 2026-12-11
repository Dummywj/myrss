"""Warm the image variants used for article covers."""

import logging
from urllib.parse import urlsplit

from sqlalchemy import select

from myrss import imagestore
from myrss.display import LOCAL_IMAGE_PREFIX, is_local_image_url
from myrss.models import Article

log = logging.getLogger(__name__)
VIDEO_PLATFORMS = {"bilibili", "youtube", "tiktok", "douyin"}


def cover_variants(cover_url, media_kind=None, platform=None, content_type=None, article_url=None):
    if not cover_url or not is_local_image_url(cover_url):
        return
    name = cover_url.removeprefix(LOCAL_IMAGE_PREFIX)
    yield name, 240
    if media_kind == "video" or content_type == "video" or platform in VIDEO_PLATFORMS:
        yield name, 480
    elif article_url:
        # YouTube entries can arrive as generic RSS articles without video metadata.
        try:
            host = urlsplit(article_url).hostname or ""
        except ValueError:
            return
        if host in {"youtube.com", "youtu.be"} or host.endswith(".youtube.com"):
            yield name, 480


def prewarm_variant(name, width):
    try:
        source = imagestore.path_for(name)
        if source is None or not source.is_file():
            return "missing"
        resized = imagestore.variant(name, width)
        if resized is None:
            return "skipped_no_resize"
        path, data = resized
        if data is None:
            return "already_cached"
        if path.is_file():
            return "generated"
        log.warning("Could not save cover thumbnail %s at width %d", name, width)
    except Exception:
        log.warning("Could not prewarm cover thumbnail %s at width %d", name, width, exc_info=True)
    return "failed"


def prewarm_cover(cover_url, media_kind=None, platform=None, content_type=None, article_url=None):
    for name, width in cover_variants(cover_url, media_kind, platform, content_type, article_url):
        prewarm_variant(name, width)


def prewarm_covers(db):
    """Count outcomes per unique image and width across all local article covers."""
    summary = dict.fromkeys(("total", "already_cached", "generated", "skipped_no_resize",
                             "missing", "failed"), 0)
    articles = select(
        Article.cover_image_url, Article.media_kind, Article.platform, Article.content_type,
        Article.url,
    ).where(Article.cover_image_url.startswith(LOCAL_IMAGE_PREFIX)).execution_options(yield_per=500)
    seen = set()
    for article in db.execute(articles):
        for target in cover_variants(*article):
            if target in seen:
                continue
            seen.add(target)
            summary[prewarm_variant(*target)] += 1
    summary["total"] = len(seen)
    return summary
