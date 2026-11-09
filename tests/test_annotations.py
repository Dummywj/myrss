import pytest

from myrss.models import Article, Feed, Subscription, User, now
from myrss.translation_dom import fingerprint


@pytest.fixture
def article(db, auth):
    owner = db.query(User).filter_by(name="test").one()
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    row = Article(feed_id=feed.id, dedupe_key="one", title="标题", summary="摘要",
                  content_html="<p>Original</p>", content_html_zh="<p>中文正文</p>",
                  ai_summary_html="<p>中文总结。</p>",
                  translation={"fingerprint": fingerprint("<p>Original</p>"),
                               "status": "done", "lang": "zh-CN"})
    db.add(row)
    db.add(Subscription(owner_id=owner.id, feed_id=feed.id, display_title="feed", next_refresh_at=now()))
    db.commit()
    return row


def test_annotations_crud(client, db, auth, article):
    path = f"/api/v1/articles/{article.id}/annotations"
    body = {"style": "underline", "note": "笔记", "anchor": {
        "quote": "中文正文", "prefix": "", "suffix": "", "start": 0, "end": 4}}
    response = client.post(path, headers=auth, json=body)
    assert response.status_code == 201, response.text
    item = response.json()
    assert item["orphaned"] is False
    ident = item["id"]
    assert client.patch(f"/api/v1/annotations/{ident}", headers=auth,
                        json={"style": "highlight", "note": None}).json()["note"] is None
    page = client.get("/api/v1/annotations?limit=1", headers=auth).json()
    assert len(page["items"]) == 1
    article.content_html_zh = "<p>译文改变</p>"
    db.commit()
    assert client.get("/api/v1/annotations", headers=auth).json()["items"][0]["orphaned"]
    assert client.delete(f"/api/v1/annotations/{ident}", headers=auth).status_code == 204


def test_summary_anchor_and_validation(client, auth, article):
    from myrss.annotations import text_content
    detail = client.get(f"/api/v1/articles/{article.id}", headers=auth).json()
    text = text_content(detail["content_html_zh"])
    start = text.index("中文总结")
    body = {"style": "highlight", "anchor": {"quote": "中文总结", "prefix": "", "suffix": "",
                                             "start": start, "end": start + 4}}
    path = f"/api/v1/articles/{article.id}/annotations"
    assert client.post(path, headers=auth, json=body).status_code == 201
    body["anchor"]["start"] = True
    assert client.post(path, headers=auth, json=body).status_code == 422
    body["anchor"]["start"] = 0
    assert client.post(path, headers=auth, json=body).status_code == 422
    body["note"] = "x" * 2001
    assert client.post(path, headers=auth, json=body).status_code == 422


def test_no_translation(client, db, auth, article):
    article.content_html_zh = None
    db.commit()
    body = {"style": "underline", "anchor": {"quote": "中", "prefix": "", "suffix": "", "start": 0, "end": 1}}
    response = client.post(f"/api/v1/articles/{article.id}/annotations", headers=auth, json=body)
    assert response.status_code == 409
    assert response.json()["code"] == "translation_unavailable"


def test_annotation_owner_isolation_and_cursor(client, db, auth, article):
    from myrss.auth import digest
    from myrss.models import ApiToken
    body = {"style": "underline", "anchor": {"quote": "中文正文", "prefix": "", "suffix": "", "start": 0, "end": 4}}
    path = f"/api/v1/articles/{article.id}/annotations"
    for _ in range(2):
        assert client.post(path, headers=auth, json=body).status_code == 201
    page = client.get("/api/v1/annotations?limit=1", headers=auth).json()
    assert page["next_cursor"]
    second = client.get("/api/v1/annotations", headers=auth,
                        params={"limit": 1, "cursor": page["next_cursor"]}).json()
    assert second["items"][0]["id"] != page["items"][0]["id"]
    user = User(name="other")
    db.add(user)
    db.flush()
    db.add(ApiToken(owner_id=user.id, digest=digest("other-token"), name="other"))
    db.commit()
    other = {"Authorization": "Bearer other-token"}
    ident = page["items"][0]["id"]
    assert client.get("/api/v1/annotations", headers=other).json()["items"] == []
    assert client.patch(f"/api/v1/annotations/{ident}", headers=other, json={"note": "x"}).status_code == 404
    assert client.delete(f"/api/v1/annotations/{ident}", headers=other).status_code == 404
