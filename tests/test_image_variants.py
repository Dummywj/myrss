import io
import json
import logging
from pathlib import Path

import pytest
from PIL import Image, UnidentifiedImageError, features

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


def make_animated_gif(size, colors=("red", "blue")):
    frames = [Image.new("RGB", size, color) for color in colors]
    out = io.BytesIO()
    frames[0].save(out, format="GIF", save_all=True, append_images=frames[1:], duration=100, loop=0)
    return out.getvalue()


def test_animated_gif_variant_returns_static_frame0_and_preserves_original(client, auth):
    raw = make_animated_gif((600, 400), ("red", "blue"))
    name, sha = put(raw, "image/gif")

    thumb = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert thumb.status_code == 200
    assert thumb.headers["content-type"] in {"image/jpeg", "image/png"}
    assert thumb.headers["etag"] != f'"{sha}"'
    with Image.open(io.BytesIO(thumb.content)) as img:
        assert getattr(img, "n_frames", 1) == 1
        assert img.size == (240, 160)
        r, g, b = img.convert("RGB").getpixel((10, 10))
        assert r > 200 and g < 50 and b < 50

    assert list((root() / sha[:2]).glob(f"{sha}.w240.*"))

    original = client.get(f"/api/v1/images/{name}", headers=auth)
    assert original.status_code == 200
    assert original.headers["content-type"] == "image/gif"
    assert original.content == raw
    with Image.open(io.BytesIO(original.content)) as img:
        assert img.n_frames == 2


def test_small_animated_gif_variant_still_emits_static_thumbnail(client, auth):
    raw = make_animated_gif((200, 100), ("green", "yellow"))
    name, _ = put(raw, "image/gif")

    thumb = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert thumb.status_code == 200
    assert thumb.headers["content-type"] in {"image/jpeg", "image/png"}
    with Image.open(io.BytesIO(thumb.content)) as img:
        assert getattr(img, "n_frames", 1) == 1
        assert img.size == (200, 100)

    original = client.get(f"/api/v1/images/{name}", headers=auth)
    assert original.headers["content-type"] == "image/gif"
    assert original.content == raw


def test_transparent_gif_variant_preserves_alpha_as_png(client, auth):
    frame0 = Image.new("P", (480, 240), 0)
    frame0.putpalette([0, 0, 0, 255, 0, 0] + [0] * (254 * 3))
    frame0.paste(1, (100, 50, 380, 190))
    frame1 = frame0.copy()
    out = io.BytesIO()
    frame0.save(
        out, format="GIF", save_all=True, append_images=[frame1],
        duration=100, loop=0, transparency=0, disposal=2,
    )
    name, _ = put(out.getvalue(), "image/gif")

    thumb = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
    assert thumb.status_code == 200
    assert thumb.headers["content-type"] == "image/png"
    with Image.open(io.BytesIO(thumb.content)) as img:
        assert getattr(img, "n_frames", 1) == 1
        assert img.mode == "RGBA"
        assert img.size == (240, 120)
        assert img.getpixel((5, 5))[3] == 0


def test_avif_variant_resizes_or_degrades_gracefully(client, auth, monkeypatch, caplog):
    if features.check("avif"):
        raw = make((600, 400), "AVIF", "RGB", "navy")
        name, _ = put(raw, "image/avif")
        thumb = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
        assert thumb.status_code == 200
        assert thumb.headers["content-type"] in {"image/jpeg", "image/png"}
        with Image.open(io.BytesIO(thumb.content)) as img:
            assert img.size == (240, 160)

        original = client.get(f"/api/v1/images/{name}", headers=auth)
        assert original.status_code == 200
        assert original.headers["content-type"] == "image/avif"
        assert original.content == raw

        alpha_raw = make((600, 400), "AVIF", "RGBA", (255, 0, 0, 128))
        alpha_name, _ = put(alpha_raw, "image/avif")
        alpha_thumb = client.get(f"/api/v1/images/{alpha_name}?w=240", headers=auth)
        assert alpha_thumb.status_code == 200
        assert alpha_thumb.headers["content-type"] == "image/png"
        with Image.open(io.BytesIO(alpha_thumb.content)) as img:
            assert img.mode == "RGBA"
            assert img.size == (240, 160)
    else:
        raw = b"fake-avif-without-codec"
        name, _ = put(raw, "image/avif")
        fallback = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
        assert fallback.status_code == 200
        assert fallback.headers["content-type"] == "image/avif"
        assert fallback.content == raw

    # Verify graceful degradation even when AVIF decoding fails at runtime.
    broken_avif, _ = put(b"corrupt-avif", "image/avif")

    def fail_open(*args, **kwargs):
        raise UnidentifiedImageError("codec unavailable")

    monkeypatch.setattr(Image, "open", fail_open)
    with caplog.at_level(logging.WARNING, logger="myrss.imagestore"):
        degraded = client.get(f"/api/v1/images/{broken_avif}?w=240", headers=auth)
    assert degraded.status_code == 200
    assert degraded.headers["content-type"] == "image/avif"
    assert degraded.content == b"corrupt-avif"
    assert any("image_variant_failed" in record.message for record in caplog.records)


def test_image_serve_logs_warnings_only_on_errors(client, auth, caplog):
    name, sha = put(make((600, 400), "JPEG"), "image/jpeg")
    with caplog.at_level(logging.WARNING, logger="myrss"):
        ok = client.get(f"/api/v1/images/{name}?w=240", headers=auth)
        assert ok.status_code == 200
        not_modified = client.get(
            f"/api/v1/images/{name}?w=240",
            headers=auth | {"If-None-Match": ok.headers["etag"]},
        )
        assert not_modified.status_code == 304
    assert not [r for r in caplog.records if r.name in {"myrss.images", "myrss.imagestore"}]

    with caplog.at_level(logging.WARNING, logger="myrss"):
        missing = client.get(f"/api/v1/images/{'f' * 64}.png", headers=auth)
        invalid = client.get("/api/v1/images/not-a-hash.png", headers=auth)
        assert missing.status_code == 404
        assert invalid.status_code == 404
    assert any("reason=not_found" in r.message for r in caplog.records)
    assert any("reason=invalid_name" in r.message for r in caplog.records)

    broken, _ = put(b"not-an-image", "image/jpeg")
    caplog.clear()
    with caplog.at_level(logging.WARNING, logger="myrss.imagestore"):
        resp = client.get(f"/api/v1/images/{broken}?w=240", headers=auth)
        assert resp.status_code == 200 and resp.content == b"not-an-image"
    assert any("image_variant_failed" in r.message for r in caplog.records)
