import io
import json
from pathlib import Path

import pytest
from PIL import Image

from myrss import imagestore
from myrss.cli import main
from myrss.imagestore import root, snap_width, store
from myrss.models import Article, Feed


def make(size, fmt, mode="RGB", color="red"):
    out = io.BytesIO()
    Image.new(mode, size, color).save(out, fmt)
    return out.getvalue()


def put(data, content_type):
    sha, ext = store(data, content_type)
    return f"{sha}.{ext}", sha


@pytest.mark.parametrize(
    ("asked", "snapped"),
    [(1, 240), (240, 240), (241, 480), (480, 480), (700, 960), (1600, 1600), (5000, 1600)],
)
def test_snap_width(asked, snapped):
    assert snap_width(asked) == snapped


def test_resize_snaps_and_caches(client, auth):
    name, sha = put(make((2000, 1000), "JPEG"), "image/jpeg")
    first = client.get(f"/api/v1/images/{name}?w=400", headers=auth)
    assert first.status_code == 200 and first.headers["content-type"] == "image/jpeg"
    assert Image.open(io.BytesIO(first.content)).size == (480, 240)
    cached = root() / sha[:2] / f"{sha}.w480.jpg"
    assert cached.is_file()
    stamp = cached.stat().st_mtime_ns
    # Another width in the same bucket reuses the cached file without rewriting it.
    second = client.get(f"/api/v1/images/{name}?w=450", headers=auth)
    assert second.content == first.content and cached.stat().st_mtime_ns == stamp
    assert len(list(cached.parent.glob(f"{sha}.w*"))) == 1


def test_cached_variant_serves_without_opening_original(client, auth, monkeypatch):
    name, _ = put(make((1000, 500), "JPEG"), "image/jpeg")
    thumbnail = make((240, 120), "JPEG")
    original = imagestore.path_for(name)
    original.with_suffix(".w240.jpg").write_bytes(thumbnail)
    read_bytes = Path.read_bytes

    def reject_original(path):
        assert path != original, "read the original image"
        return read_bytes(path)

    def unexpected_read(*args):
        pytest.fail("opened the original image")

    monkeypatch.setattr(Path, "read_bytes", reject_original)
    monkeypatch.setattr(imagestore, "read", unexpected_read)
    monkeypatch.setattr(Image, "open", unexpected_read)
    response = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert response.status_code == 200
    assert response.content == thumbnail


@pytest.mark.parametrize("width", [None, 240])
def test_conditional_request_skips_reads_and_requires_original(client, auth, monkeypatch, width):
    name, sha = put(make((1000, 500), "PNG"), "image/png")
    original = imagestore.path_for(name)
    cached = original.with_suffix(".w240.jpg")
    cached.write_bytes(make((240, 120), "JPEG"))
    etag = f'"{sha}-w240.jpg"' if width else f'"{sha}"'
    url = f"/api/v1/images/{name}" + (f"?w={width}" if width else "")
    read_bytes = Path.read_bytes

    def reject_image_reads(path):
        assert path not in {original, cached}, "read image bytes for a conditional request"
        return read_bytes(path)

    def unexpected_open(*args):
        pytest.fail("opened an image for a conditional request")

    monkeypatch.setattr(Path, "read_bytes", reject_image_reads)
    monkeypatch.setattr(imagestore, "read", unexpected_open)
    monkeypatch.setattr(Image, "open", unexpected_open)
    response = client.get(url, headers=auth | {"If-None-Match": f'"old", W/{etag}'})
    assert response.status_code == 304 and not response.content
    assert response.headers["etag"] == etag

    original.unlink()
    assert cached.is_file()
    assert client.get(url, headers=auth | {"If-None-Match": etag}).status_code == 404
    assert client.get(url, headers=auth | {"If-None-Match": "*"}).status_code == 404


def test_no_upscale_serves_original(client, auth):
    data = make((300, 200), "JPEG")
    name, sha = put(data, "image/jpeg")
    response = client.get(f"/api/v1/images/{name}?w=960", headers=auth)
    assert response.content == data
    assert not list((root() / sha[:2]).glob(f"{sha}.w*"))


def test_png_alpha_kept_and_opaque_becomes_jpeg(client, auth):
    alpha, _ = put(make((1000, 500), "PNG", "RGBA", (255, 0, 0, 90)), "image/png")
    response = client.get(f"/api/v1/images/{alpha}?w=240", headers=auth)
    assert response.headers["content-type"] == "image/png"
    assert Image.open(io.BytesIO(response.content)).mode == "RGBA"
    opaque, _ = put(make((1000, 500), "PNG"), "image/png")
    response = client.get(f"/api/v1/images/{opaque}?w=240", headers=auth)
    assert response.headers["content-type"] == "image/jpeg"
    assert Image.open(io.BytesIO(response.content)).size == (240, 120)


def test_webp_stays_webp(client, auth):
    name, _ = put(make((1000, 500), "WEBP"), "image/webp")
    response = client.get(f"/api/v1/images/{name}?w=480", headers=auth)
    assert response.headers["content-type"] == "image/webp"
    assert Image.open(io.BytesIO(response.content)).width == 480


def test_svg_and_undecodable_pass_through(client, auth):
    svg = b"<svg xmlns='http://www.w3.org/2000/svg' width='2000' height='1000'/>"
    name, _ = put(svg, "image/svg+xml")
    response = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert response.content == svg and response.headers["content-type"] == "image/svg+xml"
    assert "sandbox" in response.headers["content-security-policy"]
    broken, _ = put(b"not really a jpeg", "image/jpeg")
    assert client.get(f"/api/v1/images/{broken}?w=240", headers=auth).content == b"not really a jpeg"


def test_headers_etag_and_conditional(client, auth):
    data = make((2000, 1000), "JPEG")
    name, sha = put(data, "image/jpeg")
    original = client.get(f"/api/v1/images/{name}", headers=auth)
    assert original.content == data
    assert original.headers["cache-control"] == "private, max-age=31536000, immutable"
    assert original.headers["etag"] == f'"{sha}"'
    small = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert small.headers["cache-control"] == original.headers["cache-control"]
    assert small.headers["etag"] not in {original.headers["etag"], ""}
    assert len(small.content) < len(original.content)
    again = client.get(
        f"/api/v1/images/{name}?w=240", headers=auth | {"If-None-Match": small.headers["etag"]}
    )
    assert again.status_code == 304 and not again.content
    assert again.headers["etag"] == small.headers["etag"]
    stale = client.get(
        f"/api/v1/images/{name}?w=480", headers=auth | {"If-None-Match": small.headers["etag"]}
    )
    assert stale.status_code == 200


def test_variant_requires_auth_and_valid_width(client, auth):
    name, _ = put(make((1000, 500), "JPEG"), "image/jpeg")
    assert client.get(f"/api/v1/images/{name}?w=240").status_code == 401
    assert client.get(f"/api/v1/images/{name}?w=0", headers=auth).status_code == 422
    assert client.get(f"/api/v1/images/{name}?w=abc", headers=auth).status_code == 422


def test_unwritable_cache_still_serves_resized(client, auth, monkeypatch):
    name, _ = put(make((1000, 500), "JPEG"), "image/jpeg")

    def deny(*args):
        raise PermissionError

    monkeypatch.setattr("myrss.imagestore.write_atomic", deny)
    response = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert response.status_code == 200
    assert Image.open(io.BytesIO(response.content)).width == 240


def test_prewarm_covers_cli_is_idempotent(db, monkeypatch, capsys):
    standard, _ = put(make((1000, 500), "JPEG"), "image/jpeg")
    video, _ = put(make((1200, 600), "JPEG"), "image/jpeg")
    small, _ = put(make((100, 50), "JPEG"), "image/jpeg")
    missing = f"{'a' * 64}.jpg"
    base = "/api/v1/images/"
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    for index, (cover, url) in enumerate([
        (base + standard, None),
        (base + video, None),
        (base + video, "https://www.youtube.com/watch?v=example"),
        (base + small, None),
        (base + missing, None),
        (base + "invalid.jpg", None),
        ("https://example.com/external.jpg", None),
        (None, None),
    ]):
        db.add(Article(feed_id=feed.id, dedupe_key=str(index), title="Title", summary="",
                       cover_image_url=cover, url=url))
    db.commit()
    cached = imagestore.path_for(standard).with_suffix(".w240.jpg")
    cached.write_bytes(make((240, 120), "JPEG"))
    monkeypatch.setattr("sys.argv", ["myrss", "prewarm-covers"])

    main()
    summary = {"total": 5, "already_cached": 1, "generated": 2,
               "skipped_no_resize": 1, "missing": 1, "failed": 0}
    assert json.loads(capsys.readouterr().out) == summary
    generated = [imagestore.path_for(video).with_suffix(f".w{width}.jpg") for width in (240, 480)]
    for path, width in zip(generated, (240, 480), strict=True):
        with Image.open(path) as thumbnail:
            assert thumbnail.width == width
    mtimes = {path: path.stat().st_mtime_ns for path in [cached, *generated]}

    main()
    assert json.loads(capsys.readouterr().out) == summary | {"already_cached": 3, "generated": 0}
    assert all(path.stat().st_mtime_ns == stamp for path, stamp in mtimes.items())
