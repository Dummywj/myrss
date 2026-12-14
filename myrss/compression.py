"""Negotiated gzip for finite JSON and HTML responses."""

import gzip
import re

from starlette.datastructures import Headers, MutableHeaders
from starlette.types import ASGIApp, Message, Receive, Scope, Send

MINIMUM_SIZE = 500
QUALITY = re.compile(r"q\s*=\s*(0(?:\.[0-9]{0,3})?|1(?:\.0{0,3})?)", re.IGNORECASE)


def accepts_gzip(headers: Headers) -> bool:
    quality = {}
    for line in headers.getlist("accept-encoding"):
        for entry in line.split(","):
            coding, separator, weight = entry.strip().lower().partition(";")
            coding = coding.strip()
            if coding not in {"gzip", "identity", "*"}:
                continue
            match = QUALITY.fullmatch(weight.strip()) if separator else None
            value = float(match[1]) if match else (0 if separator else 1)
            # Treat conflicting duplicate entries conservatively.
            quality[coding] = min(quality.get(coding, 1), value)
    gzip_quality = quality.get("gzip", quality.get("*", 0))
    return gzip_quality > 0 and gzip_quality >= quality.get("identity", 0)


def compressible(message: Message) -> bool:
    headers = Headers(raw=message["headers"])
    media_type = headers.get("content-type", "").split(";", 1)[0].strip().lower()
    cache_directives = {
        directive.strip().lower()
        for value in headers.getlist("cache-control")
        for directive in value.split(",")
    }
    is_json = media_type.startswith("application/") and media_type.endswith(("/json", "+json"))
    return (
        (is_json or media_type == "text/html")
        and not any(name in headers for name in ("content-encoding", "content-range", "etag"))
        and message["status"] >= 200
        and message["status"] not in {204, 205, 206, 304}
        and "no-transform" not in cache_directives
    )


def vary_by_encoding(headers: MutableHeaders) -> None:
    vary = [
        field.strip()
        for line in headers.getlist("vary")
        for field in line.split(",")
        if field.strip()
    ]
    if not {"*", "accept-encoding"} & {field.lower() for field in vary}:
        headers["Vary"] = ", ".join([*vary, "Accept-Encoding"])


class GZipMiddleware:
    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http" or scope["method"] == "HEAD":
            await self.app(scope, receive, send)
            return

        start = None

        async def send_response(message: Message) -> None:
            nonlocal start
            if message["type"] == "http.response.start" and compressible(message):
                start = message
                return
            if start is not None:
                # A streamed body keeps its original encoding and is forwarded immediately.
                if message["type"] == "http.response.body" and not message.get("more_body"):
                    body = message.get("body", b"")
                    if len(body) >= MINIMUM_SIZE:
                        headers = MutableHeaders(scope=start)
                        vary_by_encoding(headers)
                        if accepts_gzip(Headers(scope=scope)):
                            body = gzip.compress(body, compresslevel=3, mtime=0)
                            message = {**message, "body": body}
                            headers["Content-Encoding"] = "gzip"
                            headers["Content-Length"] = str(len(body))
                await send(start)
                start = None
            await send(message)

        await self.app(scope, receive, send_response)
