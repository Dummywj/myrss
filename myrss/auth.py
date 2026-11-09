import hashlib
import time
from typing import Annotated

from fastapi import Depends, Request
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import session
from myrss.errors import Problem
from myrss.models import ApiToken, RateLimit, uid

DB = Annotated[Session, Depends(session)]
bearer = HTTPBearer(auto_error=False)


def digest(token: str):
    return hashlib.sha256(token.encode()).hexdigest()


def owner(
    request: Request,
    db: DB,
    credential: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)],
):
    token = db.scalar(
        select(ApiToken).where(
            ApiToken.digest == digest(credential.credentials if credential else ""),
            ApiToken.revoked_at.is_(None),
        )
    )
    if not token:
        raise Problem(401, "invalid_token", "需要有效的访问令牌")
    owner_id = token.owner_id
    # Separate transaction: a rejected or rolled-back business request still consumes quota.
    from myrss.db import engine

    with Session(engine()) as quota:
        # Immutable local images get their own, larger quota so a long article's images
        # cannot starve (or be starved by) ordinary API calls.
        if request.url.path.startswith("/api/v1/images/"):
            buckets = [("image", settings().image_request_limit)]
        else:
            buckets = [("all", settings().request_limit)]
        if request.method == "POST" and request.url.path in {
            "/api/v1/imports/opml",
            "/api/v1/refresh-jobs",
        }:
            buckets.append(("create", settings().create_limit))
        rejected = False
        for bucket, limit in buckets:
            stmt = insert(RateLimit).values(
                id=uid(), owner_id=owner_id, bucket=bucket, window=int(time.time() // 60), count=1
            )
            count = quota.scalar(
                stmt.on_conflict_do_update(
                    constraint="rate_limits_owner_id_bucket_window_key",
                    set_={"count": RateLimit.count + 1},
                ).returning(RateLimit.count)
            )
            rejected |= count > limit
        quota.commit()
    if rejected:
        raise Problem(
            429, "rate_limited", "请求过于频繁", retry_after_seconds=60 - int(time.time()) % 60
        )
    return owner_id


Owner = Annotated[str, Depends(owner)]


def admin(
    db: DB,
    owner_id: Annotated[str, Depends(owner)],
    credential: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)],
):
    token = db.scalar(
        select(ApiToken).where(
            ApiToken.digest == digest(credential.credentials if credential else ""),
            ApiToken.revoked_at.is_(None),
        )
    )
    if not token or not token.is_admin:
        raise Problem(403, "admin_required", "手动采集仅限管理员；客户端请读取已保存的文章")
    return owner_id


Admin = Annotated[str, Depends(admin)]
