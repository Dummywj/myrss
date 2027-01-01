"""Display metadata and image-preserving HTML sanitization."""

import re
from html import escape
from html.parser import HTMLParser
from urllib.parse import unquote, urljoin, urlsplit

import bleach

from myrss.content_syntax import CALLOUT_TYPES
from myrss.related_links import strip_related_links

CONTENT_LABELS = {
    "activity": "动态",
    "upvote": "赞同",
    "pin": "想法",
    "answer": "回答",
    "article": "文章",
    "video": "视频",
    "column": "专栏",
    "post": "动态",
    "audio": "音频",
    "other": "其他",
}


ENCODED_ORIGIN = re.compile(r"/(https?%3A%2F%2F[^/?#]+)", re.I)
LOCAL_IMAGE_PREFIX = "/api/v1/images/"


def is_local_image_url(value: str) -> bool:
    if not value.startswith(LOCAL_IMAGE_PREFIX):
        return False
    # imagestore imports image_referer from this module.
    from myrss.imagestore import NAME

    return NAME.fullmatch(value.removeprefix(LOCAL_IMAGE_PREFIX)) is not None


def image_url(value, base=""):
    if not value:
        return None
    try:
        original = urlsplit(value)
        if original.scheme not in {"", "http", "https"} or original.username is not None:
            return None
        if not original.scheme and not original.netloc and original.path.startswith(LOCAL_IMAGE_PREFIX):
            return value if is_local_image_url(value) else None
        # Image CDNs such as Substack's wrap the real origin URL, percent-encoded, in the path.
        # An older srcset split cut these URLs at their commas and left only the tail fragment.
        if (wrapped := ENCODED_ORIGIN.search(value)) and not value.lower().startswith("http%3a"):
            value = unquote(value[wrapped.start(1):])
        value = urljoin(base, value)
        parts = urlsplit(value)
        if (
            parts.scheme in {"http", "https"}
            and parts.hostname
            and parts.username is None
            and not any(ord(c) < 33 for c in value)
        ):
            return value
    except ValueError:
        pass
    return None


class HTMLImages(HTMLParser):
    SKIP_CONTENT_TAGS = {"style", "script"}

    def __init__(self, base=""):
        super().__init__(convert_charrefs=True)
        self.base, self.parts, self.images = base, [], []
        self.picture_sources = []
        self.skip_tags = []

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP_CONTENT_TAGS:
            self.skip_tags.append(tag)
            return
        if self.skip_tags:
            return
        attrs = dict(attrs)
        if tag == "picture":
            self.picture_sources.append(None)
        elif tag == "source" and self.picture_sources:
            self.picture_sources[-1] = self.srcset(attrs) or self.picture_sources[-1]
        if tag == "img":
            src = next(
                (
                    image_url(attrs.get(k), self.base)
                    for k in ("data-original", "data-actualsrc", "data-src")
                    if image_url(attrs.get(k), self.base)
                ),
                None,
            )
            src = src or self.srcset(attrs) or image_url(attrs.get("src"), self.base) or (
                self.picture_sources[-1] if self.picture_sources else None
            )
            if not src:
                return
            image_attrs = {"src": src, "alt": attrs.get("alt", "")}
            for name in ("title", "width", "height"):
                if name in attrs:
                    image_attrs[name] = attrs[name]
            attrs = image_attrs
            self.images.append(src)
        elif tag == "a" and attrs.get("href"):
            attrs["href"] = urljoin(self.base, attrs["href"])
        self.parts.append(
            "<"
            + tag
            + "".join(" " + k + '="' + escape(v or "", quote=True) + '"' for k, v in attrs.items())
            + ">"
        )

    def srcset(self, attrs):
        # Emit one ordinary absolute img URL for clients without picture support.
        for key in ("data-srcset", "srcset"):
            # Commas inside CDN URLs (w_1456,c_limit) are not candidate separators.
            for candidate in reversed(re.split(r"(?<=\d[wx]),|,\s+", attrs.get(key) or "")):
                parts = candidate.split()
                if parts and (value := image_url(parts[0], self.base)):
                    return value
        return None

    def handle_startendtag(self, tag, attrs):
        if tag in self.SKIP_CONTENT_TAGS or self.skip_tags:
            return
        self.handle_starttag(tag, attrs)

    def handle_endtag(self, tag):
        if self.skip_tags:
            if tag == self.skip_tags[-1]:
                self.skip_tags.pop()
            return
        if tag == "picture" and self.picture_sources:
            self.picture_sources.pop()
        self.parts.append("</" + tag + ">")

    def handle_data(self, data):
        if self.skip_tags:
            return
        self.parts.append(escape(data))


def list_number(value):
    if value is None or not re.fullmatch(r"[+-]?[0-9]+", value.strip()):
        return None
    try:
        return int(value)
    except ValueError:  # Python limits conversion of excessively long digit strings.
        return None


def valid_dimension(value):
    return bool(re.fullmatch(r"[1-9][0-9]*", value or ""))


def keep_attribute(tag, name, value):
    if tag == "a":
        return name in {"href", "title"}
    if tag == "img":
        if name in {"width", "height"}:
            return valid_dimension(value)
        return name in {"src", "alt", "title"}
    if tag in {"figure", "figcaption"}:
        return name == "data-layout" and value in {"image-pair", "image-pair-item", "image-pair-caption"}
    if tag == "blockquote":
        return name == "data-callout" and value in CALLOUT_TYPES
    return (tag, name) in {("ol", "start"), ("li", "value")} and list_number(value) is not None


def sanitize_html(value, base, *, strip_promotional_links=True):
    if not value:
        return None
    parser = HTMLImages(base)
    parser.feed(value)
    cleaned = bleach.clean(
        "".join(parser.parts),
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
            "h5",
            "h6",
            "table",
            "thead",
            "tbody",
            "tr",
            "th",
            "td",
            "img",
            "figure",
            "figcaption",
            "aside",
            "details",
            "summary",
            "section",
            "hr",
        },
        attributes=keep_attribute,
        protocols={"http", "https", "mailto"},
        strip=True,
    )
    return strip_related_links(cleaned).content_html if strip_promotional_links else cleaned


def first_image(html):
    parser = HTMLImages()
    parser.feed(html or "")
    return next(
        (src for src in parser.images if not urlsplit(src).path.lower().endswith(".svg")),
        None,
    )


def display_metadata(url, source="", *, video=False, content_type=None, activity_title=None):
    parts = urlsplit(url)
    hosts = {parts.hostname or "", urlsplit(source).hostname or ""}
    platform = "rss"
    if any(h == "bilibili.com" or h.endswith(".bilibili.com") for h in hosts) or (
        "/bilibili/" in urlsplit(source).path
    ):
        platform, video = "bilibili", True
    elif any(h == "zhihu.com" or h.endswith(".zhihu.com") for h in hosts) or (
        "/zhihu/" in urlsplit(source).path
    ):
        platform = "zhihu"
    if platform == "zhihu" and re.search(
        r"^(?:.*?\s)?赞同了?(?:回答|文章)|赞同了[^\n]{1,100}的(?:回答|文章)",
        activity_title or "",
    ):
        content_type = "upvote"
    if content_type is None and platform == "zhihu":
        path = parts.path
        if "/answer/" in path:
            content_type = "answer"
        elif "/pin/" in path:
            content_type = "pin"
        elif parts.hostname == "zhuanlan.zhihu.com":
            content_type = "article" if path.startswith("/p/") else "column"
        elif "/zvideo/" in path:
            content_type = "video"
        else:
            content_type = "activity"
    video = video or content_type == "video"
    return {
        "platform": platform,
        "media_kind": "video" if video else "text",
        "content_type": content_type or ("video" if video else "article"),
    }


def image_referer(url):
    # Exact suffix matching, HTTPS and standard port only; rechecked on every redirect.
    from myrss.errors import Problem

    try:
        parts = urlsplit(url)
        if (
            parts.scheme == "https"
            and parts.port in {None, 443}
            and not (parts.username or parts.password)
        ):
            host = parts.hostname or ""
            for domain, referer in (
                ("hdslb.com", "https://www.bilibili.com/"),
                ("zhimg.com", "https://www.zhihu.com/"),
            ):
                if host == domain or host.endswith("." + domain):
                    return referer
    except ValueError:
        pass
    raise Problem(400, "image_host_not_allowed", "图片代理仅支持 B 站和知乎的 HTTPS 图片域名")
