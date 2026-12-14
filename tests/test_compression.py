import asyncio
import gzip
import io
import json

import pytest
from PIL import Image
from starlette.responses import HTMLResponse, Response, StreamingResponse
from starlette.testclient import TestClient

from myrss.compression import GZipMiddleware
from myrss.imagestore import store


@pytest.mark.parametrize("detail", [False, True])
def test_article_gzip(client, auth, db, translated_article, detail):
    translated_article.summary = "A reader-visible summary. " * 60
    db.commit()
    url = "/api/v1/articles"
    if detail:
        url += "/" + translated_article.id

    original = client.get(url, headers=auth | {"Accept-Encoding": "identity"})
    assert original.status_code == 200
    assert "content-encoding" not in original.headers
    assert "Accept-Encoding" in original.headers["vary"].split(", ")
    with client.stream("GET", url, headers=auth | {"Accept-Encoding": "gzip"}) as response:
        encoded = b"".join(response.iter_raw())
        assert response.status_code == 200
        assert response.headers["content-encoding"] == "gzip"
        assert response.headers["vary"] == original.headers["vary"]
        assert int(response.headers["content-length"]) == len(encoded) < len(original.content)
        assert response.headers["cache-control"] == original.headers["cache-control"] == "no-store"
        assert json.loads(gzip.decompress(encoded)) == original.json()


@pytest.mark.parametrize(
    ("accept_encoding", "encoded"),
    [
        ([], False),
        ([""], False),
        (["br, x-gzip-data"], False),
        (["br, GZip; Q=0.500"], True),
        (["gzip;q=0"], False),
        (["*", "GZIP;q=0"], False),
        (["br, *;q=0.5"], True),
        (["gzip;q=0.1, identity;q=0.9"], False),
        (["*;q=0, gzip;q=1"], True),
        (["gzip;q=bad, *"], False),
    ],
)
def test_html_negotiation(accept_encoding, encoded):
    client = TestClient(GZipMiddleware(HTMLResponse("a" * 500, headers={"Vary": "Origin"})))
    del client.headers["accept-encoding"]
    response = client.get("/", headers=[("Accept-Encoding", line) for line in accept_encoding])
    assert response.content == b"a" * 500
    assert response.headers["vary"] == "Origin, Accept-Encoding"
    assert response.headers.get("content-encoding") == ("gzip" if encoded else None)


@pytest.mark.parametrize(
    ("body", "headers", "status"),
    [
        (b"a" * 499, {}, 200),
        (gzip.compress(b"a" * 800, compresslevel=0), {"Content-Encoding": "gzip"}, 200),
        (b"a" * 800, {"Cache-Control": "private, No-Transform"}, 200),
        (b"a" * 800, {"ETag": '"representation"'}, 200),
        (b"a" * 800, {"Content-Range": "bytes 0-799/1000"}, 206),
    ],
)
def test_gzip_skips_responses_that_should_keep_their_representation(body, headers, status):
    app = GZipMiddleware(Response(body, status_code=status, media_type="text/html", headers=headers))
    client = TestClient(app)
    with client.stream("GET", "/", headers={"Accept-Encoding": "gzip"}) as response:
        assert b"".join(response.iter_raw()) == body
        assert "vary" not in response.headers
        assert response.headers.get("content-encoding") == headers.get("Content-Encoding")


def test_image_keeps_bytes_and_private_conditional_cache(client, auth):
    buffer = io.BytesIO()
    Image.new("RGB", (260, 260)).save(buffer, format="JPEG")
    body = buffer.getvalue()
    sha, ext = store(body, "image/jpeg")
    url = f"/api/v1/images/{sha}.{ext}"
    headers = auth | {"Accept-Encoding": "gzip"}
    response = client.get(url, headers=headers)
    assert response.status_code == 200
    assert response.content == body
    assert "content-encoding" not in response.headers
    assert "Accept-Encoding" not in response.headers.get("vary", "").split(", ")
    assert response.headers["cache-control"] == "private, max-age=31536000, immutable"
    assert client.get(url, headers=headers | {"If-None-Match": response.headers["etag"]}).status_code == 304
    assert client.get(url, headers={"If-None-Match": response.headers["etag"]}).status_code == 401


def test_sse_flushes_first_event_before_the_second_is_generated():
    async def stream():
        first_seen = asyncio.Event()
        first = b"data: first\n\n"
        second = b"data: second\n\n"

        async def events():
            yield first
            await asyncio.wait_for(first_seen.wait(), timeout=1)
            yield second

        async def send(message):
            sent.append(message)
            if message.get("body") == first:
                first_seen.set()

        async def receive():
            raise AssertionError("SSE read the request")

        sent = []
        app = GZipMiddleware(StreamingResponse(events(), media_type="text/event-stream"))
        await app(
            {
                "type": "http",
                "method": "GET",
                "headers": [(b"accept-encoding", b"gzip")],
                "asgi": {"spec_version": "2.4"},
            },
            receive,
            send,
        )
        assert sent[0]["headers"] == [(b"content-type", b"text/event-stream; charset=utf-8")]
        assert [message["body"] for message in sent[1:]] == [first, second, b""]

    asyncio.run(stream())
