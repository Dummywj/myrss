"""Stateless Streamable HTTP subset. No sessions or server-initiated streams."""

import json

from fastapi import APIRouter, Depends, Request, Response
from fastapi.encoders import jsonable_encoder
from fastapi.responses import JSONResponse
from pydantic import ValidationError
from starlette.concurrency import run_in_threadpool

from myrss.auth import DB, Owner
from myrss.config import settings
from myrss.errors import Problem
from myrss.mcp_tools import TOOLS

VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")


def validate_transport(request: Request):
    for origin in request.headers.getlist("origin"):
        if origin not in settings().allowed_origins:
            raise Problem(403, "invalid_origin", "Origin not allowed")
    if request.headers.get("mcp-protocol-version", VERSIONS[1]) not in VERSIONS:
        raise Problem(400, "unsupported_version", "Unsupported MCP protocol version")


router = APIRouter(include_in_schema=False, dependencies=[Depends(validate_transport)])


@router.get("/mcp")
def get(owner: Owner):
    return Response(status_code=405, headers={"Allow": "POST, DELETE"})


@router.delete("/mcp")
def close(owner: Owner):
    return Response(status_code=204)


def error(code, message, ident=None):
    return JSONResponse(
        {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}
    )


def tool_result(value, failed=False):
    data = jsonable_encoder(value)
    return {
        "isError": failed,
        "content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False)}],
        "structuredContent": data,
    }


def dispatch(db, owner, message):
    ident = message["id"]
    method = message["method"]
    params = message.get("params", {})
    if not isinstance(params, dict):
        return error(-32602, "Invalid params", ident)
    if method == "initialize":
        version = params.get("protocolVersion")
        if not isinstance(version, str):
            return error(-32602, "Missing protocolVersion", ident)
        result = {
            "protocolVersion": version if version in VERSIONS else VERSIONS[0],
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": "myrss", "version": "0.1.0"},
        }
    elif method == "ping":
        result = {}
    elif method == "resources/list":
        result = {"resources": []}
    elif method == "prompts/list":
        result = {"prompts": []}
    elif method == "tools/list":
        result = {
            "tools": [
                {
                    "name": name,
                    "description": tool.__doc__,
                    "inputSchema": tool.model_json_schema(),
                    "annotations": {
                        "readOnlyHint": tool.read_only,
                        "destructiveHint": False,
                        "idempotentHint": True,
                        "openWorldHint": False,
                    },
                }
                for name, tool in TOOLS.items()
            ]
        }
    elif method == "tools/call":
        name = params.get("name")
        if not isinstance(name, str) or name not in TOOLS:
            return error(-32602, "Unknown tool", ident)
        try:
            tool = TOOLS[name].model_validate(params.get("arguments", {}))
        except ValidationError:
            return error(-32602, "Invalid tool arguments", ident)
        try:
            result = tool_result(tool.run(db, owner))
        except Problem as exc:
            result = tool_result({"error": exc.code, "message": exc.detail}, failed=True)
    else:
        return error(-32601, "Method not found", ident)
    return JSONResponse({"jsonrpc": "2.0", "id": ident, "result": result})


@router.post("/mcp")
async def post(request: Request, db: DB, owner: Owner):
    try:
        message = await request.json()
    except (ValueError, RecursionError):
        return error(-32700, "Parse error")
    # One message per POST, including for older clients. Batches cannot bypass quota.
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
        return error(-32600, "Invalid Request")
    if not isinstance(message.get("method"), str):
        return error(-32600, "Invalid Request")
    if "id" not in message:
        return Response(status_code=202)
    if type(message["id"]) not in (int, str):
        return error(-32600, "Invalid Request")
    try:
        return await run_in_threadpool(dispatch, db, owner, message)
    except Exception:
        # Exceptions may contain database or provider credentials.
        return error(-32603, "Internal error", message["id"])
