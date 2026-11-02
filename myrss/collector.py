"""Bounded HTTP collector with destination addresses pinned before connecting."""

import calendar
import hashlib
import http.client
import ipaddress
import socket
import ssl
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from html import unescape
from html.parser import HTMLParser
from urllib.parse import urljoin, urlsplit

import bleach
import feedparser
from defusedxml.ElementTree import fromstring

from myrss.errors import Problem
from myrss.service import normalize_url

DNS = ThreadPoolExecutor(max_workers=5, thread_name_prefix="dns")
MAX_BYTES = 10 * 1024 * 1024


class FetchError(Exception):
    def __init__(self, code, message, retryable=False, retry_after=0):
        super().__init__(message)
        self.code, self.message = code, message
        self.retryable, self.retry_after = retryable, retry_after

    def json(self):
        return {"code": self.code, "message": self.message}


def public_addresses(host, port, timeout):
    try:
        addresses = DNS.submit(socket.getaddrinfo, host, port, type=socket.SOCK_STREAM).result(
            timeout=timeout
        )
    except (OSError, TimeoutError):
        raise FetchError("dns_error", "域名解析失败", True) from None
    for _, _, _, _, address in addresses:
        ip = ipaddress.ip_address(address[0])
        mapped = getattr(ip, "ipv4_mapped", None)
        if (
            not ip.is_global
            or ip.is_multicast
            or (mapped and not mapped.is_global)
            or (
                ip.version == 6
                and (
                    ip.sixtofour
                    or ip.teredo
                    or ip in ipaddress.ip_network("64:ff9b::/96")
                    or ip in ipaddress.ip_network("64:ff9b:1::/48")
                )
            )
        ):
            raise FetchError("blocked_address", "订阅地址指向不允许访问的网络")
    if not addresses:
        raise FetchError("dns_error", "域名没有可用地址", True)
    return addresses


def retry_delay(value):
    try:
        return min(3600, max(0, int(value)))
    except (TypeError, ValueError):
        try:
            return min(
                3600, max(0, (parsedate_to_datetime(value) - datetime.now(UTC)).total_seconds())
            )
        except (TypeError, ValueError, OverflowError):
            return 0


def fetch(url, etag=None, last_modified=None):
    deadline = time.monotonic() + 30
    for _ in range(6):
        if time.monotonic() >= deadline:
            raise FetchError("fetch_timeout", "订阅源请求超时", True)
        connection = None
        try:
            url = normalize_url(url)
            target = urlsplit(url)
            port = target.port or (443 if target.scheme == "https" else 80)
            addresses = public_addresses(
                target.hostname, port, min(10, max(0.01, deadline - time.monotonic()))
            )
            sock = None
            for family, kind, proto, _, address in addresses:
                try:
                    sock = socket.socket(family, kind, proto)
                    sock.settimeout(min(10, max(0.01, deadline - time.monotonic())))
                    sock.connect(address)
                    if target.scheme == "https":
                        sock = ssl.create_default_context().wrap_socket(
                            sock, server_hostname=target.hostname
                        )
                    break
                except OSError:
                    if sock:
                        sock.close()
                    sock = None
            if sock is None:
                raise FetchError("connection_error", "无法连接订阅源", True)
            # The socket is connected to a vetted IP; HTTP Host and TLS SNI retain the domain.
            connection = http.client.HTTPConnection(target.hostname, port)
            connection.sock = sock
            headers = {
                "User-Agent": "myrss/0.1 RSS reader",
                "Accept-Encoding": "gzip",
                "Accept": "application/atom+xml, application/rss+xml, application/xml, text/xml",
            }
            if etag:
                headers["If-None-Match"] = etag
            if last_modified:
                headers["If-Modified-Since"] = last_modified
            connection.request(
                "GET", target.path + ("?" + target.query if target.query else ""), headers=headers
            )
            sock.settimeout(max(0.01, deadline - time.monotonic()))
            response = connection.getresponse()
            if response.status in {301, 302, 303, 307, 308}:
                location = response.getheader("Location")
                if not location:
                    raise FetchError("http_error", "重定向缺少目标地址")
                url = urljoin(url, location)
                continue
            if response.status == 304:
                return {"unchanged": True}
            if response.status != 200:
                raise FetchError(
                    "rate_limited" if response.status == 429 else "http_error",
                    f"订阅源返回 HTTP {response.status}",
                    response.status == 429 or response.status in {500, 502, 503, 504},
                    retry_delay(response.getheader("Retry-After")),
                )
            encoding = response.getheader("Content-Encoding", "identity").lower()
            if encoding not in {"identity", "gzip"}:
                raise FetchError("unsupported_encoding", "订阅源返回不支持的压缩编码")
            decoder = zlib.decompressobj(16 + zlib.MAX_WBITS) if encoding == "gzip" else None
            content, transferred = bytearray(), 0
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError()
                sock.settimeout(remaining)
                chunk = response.read1(65536)
                if not chunk:
                    break
                transferred += len(chunk)
                if transferred > MAX_BYTES:
                    raise FetchError("response_too_large", "订阅源响应过大")
                if decoder:
                    chunk = decoder.decompress(chunk, MAX_BYTES - len(content) + 1)
                content.extend(chunk)
                if len(content) > MAX_BYTES:
                    raise FetchError("response_too_large", "订阅源解压后内容过大")
            if decoder and (not decoder.eof or decoder.unused_data):
                raise FetchError("invalid_feed", "压缩内容不完整或包含额外数据")
            return {
                "unchanged": False,
                "content": bytes(content),
                "url": url,
                "etag": response.getheader("ETag"),
                "last_modified": response.getheader("Last-Modified"),
            }
        except Problem:
            raise FetchError("blocked_address", "订阅地址或重定向目标不被允许") from None
        except TimeoutError:
            raise FetchError("fetch_timeout", "订阅源请求超时", True) from None
        except (OSError, http.client.HTTPException, zlib.error):
            raise FetchError("network_error", "订阅源网络或响应异常", True) from None
        finally:
            if connection:
                connection.close()
    raise FetchError("too_many_redirects", "订阅源重定向次数超过上限")


class TextExtractor(HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_data(self, data):
        self.parts.append(data)


def plain(value):
    parser = TextExtractor()
    parser.feed(value or "")
    return unescape(" ".join(parser.parts)).strip()


def safe_url(value, base):
    if not value:
        return None
    value = urljoin(base, value)
    try:
        return normalize_url(value)
    except Problem:
        return None


def parse_feed(content, base):
    try:
        root = fromstring(content, forbid_dtd=True)
        if root.tag.split("}")[-1].lower() not in {"rss", "feed", "rdf"}:
            raise ValueError()
    except Exception:
        raise FetchError("invalid_feed", "响应不是有效的 RSS / Atom XML") from None
    parsed = feedparser.parse(content)
    if not parsed.version:
        raise FetchError("invalid_feed", "无法识别订阅格式")
    entries = []
    for entry in parsed.entries:
        content_value = next(
            (x.get("value") for x in entry.get("content", []) if x.get("value")), None
        )
        content_value = content_value or entry.get("summary")
        html = (
            bleach.clean(
                content_value,
                tags={
                    "p",
                    "br",
                    "div",
                    "span",
                    "a",
                    "strong",
                    "em",
                    "b",
                    "i",
                    "ul",
                    "ol",
                    "li",
                    "blockquote",
                    "pre",
                    "code",
                    "h1",
                    "h2",
                    "h3",
                    "h4",
                    "table",
                    "thead",
                    "tbody",
                    "tr",
                    "th",
                    "td",
                },
                attributes={"a": ["href", "title"]},
                protocols={"http", "https", "mailto"},
                strip=True,
            )
            if content_value
            else None
        )
        url = safe_url(entry.get("link"), base)
        identity = (
            entry.get("id")
            or url
            or "|".join(str(entry.get(k, "")) for k in ("title", "author", "published", "updated"))
        )
        published = entry.get("published_parsed") or entry.get("updated_parsed")
        try:
            published = (
                datetime.fromtimestamp(calendar.timegm(published), UTC) if published else None
            )
        except (OverflowError, ValueError):
            published = None
        entries.append(
            {
                "dedupe_key": hashlib.sha256(identity.encode()).hexdigest(),
                "title": plain(entry.get("title", "无标题")),
                "url": url,
                "author": plain(entry["author"]) if entry.get("author") else None,
                "published_at": published,
                "summary": plain(entry.get("summary") or html or "")[:2000],
                "content_html": html,
                "content_text": plain(html) if html else None,
                "content_source": "feed" if html else "none",
            }
        )
    return {"title": plain(parsed.feed.get("title", "")), "entries": entries}
