from fastapi import Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException


class Problem(HTTPException):
    def __init__(self, status: int, code: str, detail: str, **extra):
        super().__init__(status, detail)
        self.code = code
        self.extra = extra


def response(request, status, detail, code, headers=None, **extra):
    from http import HTTPStatus

    return JSONResponse(
        {
            "type": "about:blank",
            "title": HTTPStatus(status).phrase,
            "status": status,
            "detail": detail,
            "instance": request.url.path,
            "code": code,
            "request_id": request.state.request_id,
            **extra,
        },
        status_code=status,
        media_type="application/problem+json",
        headers=headers,
    )


async def http_error(request: Request, exc: HTTPException):
    headers = dict(exc.headers or {})
    if exc.status_code == 401:
        headers["WWW-Authenticate"] = "Bearer"
    return response(
        request,
        exc.status_code,
        str(exc.detail),
        getattr(exc, "code", "http_error"),
        headers,
        **getattr(exc, "extra", {}),
    )


async def validation_error(request: Request, exc: RequestValidationError):
    errors = [
        {"field": ".".join(map(str, x["loc"])), "code": x["type"], "message": x["msg"]}
        for x in exc.errors()
    ]
    status = 400 if any(x["type"] == "json_invalid" for x in exc.errors()) else 422
    return response(request, status, "请求参数无效", "validation_error", errors=errors)
