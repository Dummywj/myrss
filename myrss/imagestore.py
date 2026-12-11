"""Content-addressed local image storage and the worker-side downloader."""

import hashlib
import io
import os
import re
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

from PIL import Image, ImageOps

from myrss.collector import FetchError, fetch
from myrss.config import settings
from myrss.display import LOCAL_IMAGE_PREFIX, image_referer
from myrss.errors import Problem

EXTENSIONS = {
    "image/jpeg": "jpg",
    "image/png": "png",
    "image/gif": "gif",
    "image/webp": "webp",
    "image/avif": "avif",
    "image/svg+xml": "svg",
    "image/heic": "heic",
    "image/heif": "heic",
}
MEDIA_TYPES = {ext: media for media, ext in reversed(EXTENSIONS.items())}
NAME = re.compile(r"^([0-9a-f]{64})\.(jpg|png|gif|webp|avif|svg|heic)$")
PERMANENT_CODES = {
    "invalid_image", "response_too_large", "blocked_address", "unsupported_encoding",
}
PERMANENT_STATUSES = {404, 410}
# Requested widths snap up to one of these so the on-disk variant cache stays bounded.
WIDTHS = (240, 480, 960, 1600)
# Cached variant extensions per stored format (an opaque PNG resizes to JPEG).
VARIANT_EXTENSIONS = {"jpg": ("jpg",), "webp": ("webp",), "png": ("png", "jpg")}


def root():
    return Path(settings().image_dir)


def path_for(name):
    """Resolve a stored file name; anything not matching <sha256>.<ext> is rejected."""
    if not NAME.fullmatch(name):
        return None
    return root() / name[:2] / name


def local_url(sha, ext):
    return f"{LOCAL_IMAGE_PREFIX}{sha}.{ext}"


def store(data, content_type):
    """Write bytes once under their SHA-256; returns (sha256, ext). Atomic and idempotent."""
    ext = EXTENSIONS[content_type]
    sha = hashlib.sha256(data).hexdigest()
    target = path_for(f"{sha}.{ext}")
    if target.exists() and target.stat().st_size == len(data):
        return sha, ext
    write_atomic(target, data)
    return sha, ext


def write_atomic(target, data):
    target.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(dir=target.parent, prefix=".tmp-")
    try:
        with os.fdopen(handle, "wb") as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temporary, target)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def snap_width(width):
    """Smallest allowed width that is at least the requested one (the largest if above all)."""
    return next((value for value in WIDTHS if value >= width), WIDTHS[-1])


def encode(image, ext):
    """Encode a resized image; returns (bytes, extension actually used)."""
    out = io.BytesIO()
    alpha = image.mode in {"RGBA", "LA", "PA"} or "transparency" in image.info
    if ext == "webp":
        image.convert("RGBA" if alpha else "RGB").save(out, "WEBP", quality=80, method=4)
        return out.getvalue(), "webp"
    if ext == "png" and alpha:
        image.convert("RGBA").save(out, "PNG", optimize=True)
        return out.getvalue(), "png"
    image.convert("RGB").save(out, "JPEG", quality=82, optimize=True, progressive=True)
    return out.getvalue(), "jpg"


def variant(name, width) -> tuple[Path, bytes | None] | None:
    """Return (variant path, newly encoded bytes), with no byte reads on a cache hit.

    The caller checks that the original exists. On a cache miss, the encoded bytes
    are available even if writing them to disk fails.
    Returns None when the original should be served: formats we do not resize, animated
    images, images already no wider than the target (never upscale), and undecodable files.
    """
    match = NAME.fullmatch(name)
    if match is None or match[2] not in VARIANT_EXTENSIONS:
        return None
    sha, ext = match.groups()
    source = path_for(name)
    for candidate in VARIANT_EXTENSIONS[ext]:
        cached = source.with_name(f"{sha}.w{width}.{candidate}")
        if cached.is_file():
            return cached, None
    try:
        with Image.open(source) as opened:
            if getattr(opened, "n_frames", 1) > 1:
                return None
            image = ImageOps.exif_transpose(opened)
            if image.width <= width:
                return None
            image.thumbnail((width, 1 << 20), Image.Resampling.LANCZOS)
            data, used = encode(image, ext)
    except (OSError, ValueError, Image.DecompressionBombError):
        return None
    target = source.with_name(f"{sha}.w{width}.{used}")
    try:
        write_atomic(target, data)
    except OSError:
        pass  # a read-only or full volume only costs the cache, not the response
    return target, data


def read(name):
    target = path_for(name)
    if target is None or not target.is_file():
        return None
    return target.read_bytes()


def cdn_referer(url):
    try:
        return image_referer(url)
    except Problem:
        return None


def page_referer(image_url, article_url):
    """Hotlink-protected hosts expect the article's origin as the referer."""
    for candidate in (article_url, image_url):
        parts = urlsplit(candidate or "")
        if parts.scheme in {"http", "https"} and parts.hostname:
            return f"{parts.scheme}://{parts.netloc}/"
    return None


class ImageFailure(Exception):
    def __init__(self, permanent, error):
        super().__init__(error["code"])
        self.permanent, self.error = permanent, error


def download(url, article_url=None):
    """Fetch one image. CDN hosts go direct; others use the configured proxy and SSRF checks."""
    referer = None if cdn_referer(url) else page_referer(url, article_url)
    try:
        result = fetch(url, image=True, referer=referer)
    except FetchError as exc:
        permanent = exc.http_status in PERMANENT_STATUSES or exc.code in PERMANENT_CODES
        raise ImageFailure(permanent, exc.json() | {"http_status": exc.http_status}) from None
    content = result["content"]
    if not content or len(content) > settings().image_max_bytes:
        raise ImageFailure(True, {"code": "invalid_image", "message": "图片内容为空或过大"})
    return content, result["content_type"]
