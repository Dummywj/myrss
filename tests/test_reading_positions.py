from myrss.auth import digest
from myrss.models import ApiToken, Article, Feed, User


def payload(saved_at="2026-11-22T10:30:00Z", **changes):
    value = {
        "fraction": 0.45,
        "block_index": 18,
        "block_offset": 12.5,
        "block_count": 64,
        "content_length": 8240,
        "saved_at": saved_at,
    }
    value.update(changes)
    return value


def test_reading_position_is_returned_by_list_and_detail(client, auth, translated_article):
    path = f"/api/v1/articles/{translated_article.id}/reading-position"
    response = client.put(path, headers=auth, json=payload())
    assert response.status_code == 200
    assert response.json() == payload()

    listed = client.get("/api/v1/articles", headers=auth).json()["items"]
    assert listed[0]["reading_position"] == payload()
    detail = client.get(f"/api/v1/articles/{translated_article.id}", headers=auth).json()
    assert detail["reading_position"] == payload()


def test_reading_position_uses_last_write_wins(client, auth, translated_article):
    path = f"/api/v1/articles/{translated_article.id}/reading-position"
    newer = payload(saved_at="2026-11-22T10:31:00Z", fraction=0.8)
    older = payload(saved_at="2026-11-22T10:30:00Z", fraction=0.1)
    equal = payload(saved_at="2026-11-22T10:31:00Z", fraction=0.9)

    assert client.put(path, headers=auth, json=newer).json() == newer
    assert client.put(path, headers=auth, json=older).json() == newer
    assert client.put(path, headers=auth, json=equal).json() == equal


def test_reading_position_does_not_invalidate_article_cursor(
    client, auth, db, translated_article
):
    db.add(
        Article(
            feed_id=translated_article.feed_id,
            dedupe_key="two",
            title="第二篇",
            summary="摘要",
        )
    )
    db.commit()
    first = client.get("/api/v1/articles", headers=auth, params={"limit": 1}).json()
    assert first["next_cursor"]

    path = f"/api/v1/articles/{translated_article.id}/reading-position"
    assert client.put(path, headers=auth, json=payload()).status_code == 200
    continued = client.get(
        "/api/v1/articles",
        headers=auth,
        params={"limit": 1, "cursor": first["next_cursor"]},
    )
    assert continued.status_code == 200


def test_reading_position_owner_isolation(client, auth, db, translated_article):
    owner_b = User(name="other")
    db.add(owner_b)
    db.flush()
    db.add(ApiToken(owner_id=owner_b.id, digest=digest("other-token"), name="other"))
    db.commit()
    other = {"Authorization": "Bearer other-token"}
    path = f"/api/v1/articles/{translated_article.id}/reading-position"

    first = payload()
    assert client.put(path, headers=auth, json=first).status_code == 200
    assert client.get(f"/api/v1/articles/{translated_article.id}", headers=other).status_code == 404
    assert client.put(path, headers=other, json=payload(fraction=0.9)).status_code == 404


def test_reading_position_validation_and_visibility(client, auth, db, translated_article):
    path = f"/api/v1/articles/{translated_article.id}/reading-position"
    invalid = (
        {"fraction": -0.1},
        {"fraction": 1.1},
        {"fraction": "NaN"},
        {"fraction": "Infinity"},
        {"block_index": -1},
        {"block_count": -1},
        {"content_length": -1},
        {"saved_at": "2026-11-22T10:30:00"},
    )
    for changes in invalid:
        assert client.put(path, headers=auth, json=payload(**changes)).status_code == 422

    hidden_feed = Feed(feed_url="https://example.com/hidden-feed")
    db.add(hidden_feed)
    db.flush()
    hidden = Article(feed_id=hidden_feed.id, dedupe_key="hidden", title="隐藏", summary="摘要")
    db.add(hidden)
    db.commit()
    assert client.put(
        f"/api/v1/articles/{hidden.id}/reading-position", headers=auth, json=payload()
    ).status_code == 404
    assert client.put(
        "/api/v1/articles/missing/reading-position", headers=auth, json=payload()
    ).status_code == 404
