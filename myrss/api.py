import logging
import time
import uuid

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from sqlalchemy import text
from sqlalchemy.exc import IntegrityError
from starlette.exceptions import HTTPException

from myrss.auth import DB, Owner
from myrss.compression import GZipMiddleware
from myrss.config import settings
from myrss.errors import Problem, http_error, response, validation_error
from myrss.schemas import ProblemOut

app = FastAPI(
    title="myrss",
    version="0.1.0",
    responses={
        code: {
            "description": "API error",
            "content": {"application/problem+json": {"schema": ProblemOut.model_json_schema()}},
        }
        for code in (400, 401, 403, 404, 409, 413, 415, 422, 429, 500, 503, 504)
    },
)
app.add_exception_handler(HTTPException, http_error)
app.add_exception_handler(RequestValidationError, validation_error)


@app.exception_handler(IntegrityError)
async def integrity_error(request, exc):
    return response(request, 409, "资源重复或关联状态发生变化", "resource_conflict")


# Compress finite responses before request_context wraps their ASGI body in a stream.
app.add_middleware(GZipMiddleware)
app.add_middleware(
    CORSMiddleware,
    allow_origins=settings().allowed_origins,
    allow_methods=["GET", "POST", "PUT", "PATCH", "DELETE"],
    allow_headers=["Authorization", "Content-Type", "Idempotency-Key", "Accept",
                   "MCP-Protocol-Version", "Mcp-Session-Id"],
)
log = logging.getLogger("myrss.api")


@app.middleware("http")
async def request_context(request: Request, call_next):
    request.state.request_id = uuid.uuid4().hex
    started = time.monotonic()
    if request.method in {"POST", "PUT", "PATCH"}:
        upload = request.url.path == "/api/v1/imports/opml"
        expected = "multipart/form-data" if upload else "application/json"
        if request.headers.get("content-type", "").split(";")[0].strip().lower() != expected:
            result = response(request, 415, "不支持的 Content-Type", "unsupported_media_type")
            result.headers["Cache-Control"] = "no-store"
            result.headers["X-Request-ID"] = request.state.request_id
            return result
        size, chunks = 0, []
        async for chunk in request.stream():
            size += len(chunk)
            if size > (5 * 1024 * 1024 + 65536 if upload else 65536):
                result = response(request, 413, "请求体过大", "request_too_large")
                result.headers["Cache-Control"] = "no-store"
                result.headers["X-Request-ID"] = request.state.request_id
                return result
            chunks.append(chunk)
        request._body = b"".join(chunks)
    try:
        result = await call_next(request)
    except Exception:
        # Do not log exception values: database / fetch exceptions can contain credentials.
        log.error("request_failed request_id=%s", request.state.request_id)
        result = response(request, 500, "服务暂时无法处理请求", "internal_error")
    result.headers["X-Request-ID"] = request.state.request_id
    # Routes that opt into caching (immutable images) keep their own value.
    result.headers.setdefault("Cache-Control", "no-store")
    if result.status_code == 429:
        result.headers["Retry-After"] = "60"
    log.info(
        "request request_id=%s method=%s status=%s elapsed_ms=%.1f",
        request.state.request_id,
        request.method,
        result.status_code,
        (time.monotonic() - started) * 1000,
    )
    return result


@app.get("/health/live")
def live():
    return {"status": "ok"}


@app.get("/health/ready")
def ready(db: DB):
    from alembic.config import Config
    from alembic.script import ScriptDirectory

    try:
        revision = db.scalar(text("SELECT version_num FROM alembic_version"))
        if revision != ScriptDirectory.from_config(Config("alembic.ini")).get_current_head():
            raise ValueError("schema mismatch")
    except Exception:
        raise Problem(503, "not_ready", "数据库或迁移尚未就绪") from None
    return {"status": "ok"}


@app.get("/api/v1/me")
def me(owner: Owner):
    return {"id": owner}


# Import sub-routers after creating app to avoid circular dependencies.
from myrss.routes import router  # noqa: E402

app.include_router(router)

from myrss.articles import router as article_router  # noqa: E402

app.include_router(article_router)

from myrss.images import router as image_router  # noqa: E402

app.include_router(image_router)

from myrss.chat import router as chat_router  # noqa: E402

app.include_router(chat_router)

from myrss.mcp import router as mcp_router  # noqa: E402

app.include_router(mcp_router)
