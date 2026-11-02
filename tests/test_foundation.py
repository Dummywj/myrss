from sqlalchemy import select

from myrss.models import ApiToken, WorkerHeartbeat, now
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
