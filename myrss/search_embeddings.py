"""OpenAI-compatible embeddings and the process-local vector caches."""

import json
import logging
import math
import struct
import time
from collections import OrderedDict
from http.client import HTTPException
from threading import Lock
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

from sqlalchemy import any_, extract, func, select

from myrss.models import ArticleSearchChunk

log = logging.getLogger("myrss.search")
QUERY_CACHE_SIZE = 128
QUERY_CACHE_TTL = 300
EMBEDDING_BATCH_SIZE = 10


class EmbeddingError(Exception):
    """Contain only a safe reason, never a provider response or request URL."""


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


opener = build_opener(ProxyHandler({}), NoRedirect())


def embedding_profile(config):
    return config.embedding_model, config.embedding_dimensions


def compatible_embeddings(config):
    model, dimensions = embedding_profile(config)
    return (
        ArticleSearchChunk.embedding_model == model,
        ArticleSearchChunk.embedding_dim == dimensions,
        func.octet_length(ArticleSearchChunk.embedding) == dimensions * 4,
    )


def embedding_url(base):
    url = urlsplit(base)
    if url.scheme not in {"https", "http"} or not url.hostname or url.query or url.fragment:
        raise ValueError("invalid embedding base URL")
    path = url.path.rstrip("/") or "/v1"
    if not path.endswith("/embeddings"):
        path += "/embeddings"
    return url._replace(path=path).geturl()


def request_embeddings(config, inputs, *, timeout):
    try:
        request = Request(
            embedding_url(config.embedding_base_url.strip()),
            data=json.dumps({
                "model": config.embedding_model,
                "input": inputs,
                "encoding_format": "float",
            }).encode(),
            headers={"Content-Type": "application/json"},
        )
        if key := config.embedding_api_key.get_secret_value():
            request.add_header("Authorization", f"Bearer {key}")
        with opener.open(request, timeout=timeout) as response:
            data = json.load(response)["data"]
        ordered = sorted(data, key=lambda item: item["index"])
        if [item["index"] for item in ordered] != list(range(len(inputs))):
            raise ValueError("invalid embedding indices")
        dimensions = config.embedding_dimensions
        result = []
        for item in ordered:
            values = item["embedding"][:dimensions]
            norm = math.hypot(*values)
            if len(values) != dimensions or not math.isfinite(norm) or not norm:
                raise ValueError("invalid embedding vector")
            result.append(tuple(value / norm for value in values))
        return result
    except HTTPError as exc:
        exc.close()
        raise EmbeddingError(f"HTTP {exc.code}") from None
    except (OSError, HTTPException, ValueError, TypeError, KeyError, OverflowError) as exc:
        reason = "timeout" if isinstance(getattr(exc, "reason", exc), TimeoutError) else type(
            exc
        ).__name__
        raise EmbeddingError(reason) from None


class QueryVectors:
    def __init__(self):
        self.lock = Lock()
        self.entries = OrderedDict()

    def get(self, config, query):
        key = (config.embedding_base_url, *embedding_profile(config), query)
        with self.lock:
            if entry := self.entries.pop(key, None):
                expires, vector = entry
                if expires > time.monotonic():
                    self.entries[key] = entry
                    return vector
        (vector,) = request_embeddings(config, [query], timeout=config.embedding_query_timeout)
        with self.lock:
            self.entries[key] = (time.monotonic() + QUERY_CACHE_TTL, vector)
            self.entries.move_to_end(key)
            while len(self.entries) > QUERY_CACHE_SIZE:
                self.entries.popitem(last=False)
        return vector


class ChunkVectors:
    def __init__(self):
        self.lock = Lock()
        self.profile = None
        self.version = None
        self.entries = {}

    def get(self, db, config, eligible_chunks):
        chunk = ArticleSearchChunk
        profile = (db.get_bind(), *embedding_profile(config))
        filters = (chunk.embedding.is_not(None), *compatible_embeddings(config))
        with self.lock:
            # The sum also detects commits whose timestamp precedes the current maximum.
            version = tuple(db.execute(select(
                func.count(), func.max(chunk.updated_at), func.sum(extract("epoch", chunk.updated_at)),
            ).where(*filters)).one())
            if self.profile != profile:
                self.entries = {}
                self.profile, self.version = profile, None
            if self.version != version:
                self.refresh(db, filters, config.embedding_dimensions)
                self.version = version
            return {
                ident: entry[1]
                for ident, stamp in eligible_chunks.items()
                if (entry := self.entries.get(ident)) and entry[0] == stamp
            }

    def refresh(self, db, filters, dimensions):
        chunk = ArticleSearchChunk
        stamps = {ident: stamp for ident, stamp in db.execute(
            select(chunk.id, chunk.updated_at).where(*filters)
        )}
        entries = {
            ident: entry for ident, entry in self.entries.items() if stamps.get(ident) == entry[0]
        }
        changed = list(stamps.keys() - entries.keys())
        if changed:
            decoder = struct.Struct(f"<{dimensions}f")
            rows = db.execute(select(chunk.id, chunk.updated_at, chunk.embedding).where(
                *filters, chunk.id == any_(changed),
            ))
            for ident, stamp, payload in rows:
                vector = decoder.unpack(payload)
                if all(map(math.isfinite, vector)) and any(vector):
                    entries[ident] = (stamp, vector)
        self.entries = entries


query_vectors = QueryVectors()
chunk_vectors = ChunkVectors()
