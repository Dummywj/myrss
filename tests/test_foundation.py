from sqlalchemy import select

from myrss.models import Annotation, ApiToken, User, WorkerHeartbeat, now
from myrss.worker import heartbeat


def test_health_and_schema(client):
    assert client.get("/health/live").json() == {"status": "ok"}
    assert client.get("/health/ready").status_code == 200
    assert client.get("/docs").status_code == 200
    spec = client.get("/openapi.json").json()
    assert "HTTPBearer" in spec["components"]["securitySchemes"]


def test_auth_and_revocation(client, auth, db):
    result = client.get("/api/v1/me")
    assert result.status_code == 401
    assert result.headers["www-authenticate"] == "Bearer"
    assert result.headers["content-type"].startswith("application/problem+json")
    assert result.headers["cache-control"] == "no-store"
    assert result.json()["request_id"] == result.headers["x-request-id"]
    assert client.get("/api/v1/me", headers=auth).status_code == 200
    token = db.scalar(select(ApiToken))
    token.revoked_at = now()
    db.commit()
    assert client.get("/api/v1/me", headers=auth).status_code == 401


def test_worker_heartbeat(db):
    heartbeat("worker-test")
    heartbeat("worker-test")
    assert len(list(db.scalars(select(WorkerHeartbeat)))) == 1


def test_openapi_exposes_response_contracts(client):
    spec = client.get("/openapi.json").json()
    article = spec["paths"]["/api/v1/articles/{article_id}"]["get"]["responses"]["200"]
    assert article["content"]["application/json"]["schema"]["$ref"].endswith("/ArticleDetail")
    invalid = spec["paths"]["/api/v1/refresh-jobs"]["post"]["responses"]["422"]
    assert "code" in invalid["content"]["application/problem+json"]["schema"]["properties"]
    assert spec["components"]["schemas"]["SubscriptionPatch"]["additionalProperties"] is False


def test_committed_openapi_matches_runtime(client):
    import json
    from pathlib import Path

    schema = Path(__file__).resolve().parents[1] / "contracts/http-api.openapi.json"
    assert json.loads(schema.read_text()) == client.get("/openapi.json").json()


def test_removed_annotation_api_preserves_archived_data(client, db, auth, translated_article):
    owner = db.scalar(select(User).where(User.name == "test"))
    anchor = {"quote": "中文正文", "prefix": "", "suffix": "", "start": 0, "end": 4}
    archived = Annotation(owner_id=owner.id, article_id=translated_article.id,
                          style="underline", note="保留笔记", anchor=anchor)
    db.add(archived)
    db.commit()
    for method, path in (
        ("get", "/api/v1/annotations"),
        ("post", f"/api/v1/articles/{translated_article.id}/annotations"),
        ("patch", f"/api/v1/annotations/{archived.id}"),
        ("delete", f"/api/v1/annotations/{archived.id}"),
    ):
        assert client.request(method, path, headers=auth, json={}).status_code == 404
    db.refresh(archived)
    assert archived.note == "保留笔记"
    assert archived.anchor == anchor
    spec = client.get("/openapi.json").json()
    assert not any("annotation" in path.lower() for path in spec["paths"])
    assert not any("annotation" in name.lower() for name in spec["components"]["schemas"])
