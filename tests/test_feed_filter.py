from sqlalchemy import select

from myrss import feed_filter, pipeline
from myrss.models import Article, Feed, FeedTask, Job, JobItem, Subscription, User, now
from myrss.worker import extract_scheduled_articles, store_entries


def test_filter_prompt_is_exposed_and_editable(client, auth):
    created = client.post(
        "/api/v1/subscriptions",
        headers=auth,
        json={"feed_url": "https://example.com/filter.xml"},
    )
    assert created.status_code == 201
    sub = created.json()
    assert sub["filter_prompt"] is None
    changed = client.patch(
        f"/api/v1/subscriptions/{sub['id']}",
        headers=auth,
        json={"filter_prompt": "保留科技文章"},
    )
    assert changed.status_code == 200
    assert changed.json()["filter_prompt"] == "保留科技文章"
    cleared = client.patch(
        f"/api/v1/subscriptions/{sub['id']}",
        headers=auth,
        json={"filter_prompt": None},
    )
    assert cleared.status_code == 200
    assert cleared.json()["filter_prompt"] is None


def test_filtered_articles_are_hidden_from_list_and_unread(client, auth, db):
    owner = db.query(User).filter_by(name="test").one()
    feed = Feed(feed_url="https://example.com/hidden-filter.xml")
    db.add(feed)
    db.flush()
    db.add(Subscription(owner_id=owner.id, feed_id=feed.id, display_title="Hidden", next_refresh_at=now()))
    db.add(Article(feed_id=feed.id, dedupe_key="filtered", title="Hidden", summary="Hidden",
                   stage="filtered", filter_reason="州级政治"))
    db.commit()
    assert client.get("/api/v1/articles", headers=auth).json()["items"] == []
    subscription = client.get("/api/v1/subscriptions", headers=auth).json()["items"]
    assert subscription[0]["unread_count"] == 0


def test_empty_prompt_does_not_call_provider(monkeypatch):
    calls = []
    monkeypatch.setattr("myrss.translation.request_batch_openai", lambda *args: calls.append(args))
    assert feed_filter.decide("", {"title": "Title"})["decision"] == "keep"
    assert calls == []


def test_keep_decision_preserves_entry(monkeypatch):
    monkeypatch.setattr(feed_filter, "openai_credentials", lambda: "key")
    monkeypatch.setattr(
        "myrss.translation.request_batch_openai",
        lambda batch, key: {"decision": "keep", "reason": "科技主题"},
    )
    entry = {"title": "New AI", "summary": "Summary", "content_text": "Body"}
    assert feed_filter.apply("Keep technology", entry) is entry


def test_skip_marks_entry_filtered_and_keeps_reason(monkeypatch):
    monkeypatch.setattr(feed_filter, "openai_credentials", lambda: "key")
    monkeypatch.setattr(
        "myrss.translation.request_batch_openai",
        lambda batch, key: {"decision": "skip", "reason": "州级地方政治"},
    )
    result = feed_filter.apply("Skip local politics", {"title": "State bill"})
    assert result["stage"] == "filtered"
    assert result["filter_reason"] == "州级地方政治"


def test_provider_failure_and_malformed_response_fail_open(monkeypatch):
    monkeypatch.setattr(feed_filter, "openai_credentials", lambda: "key")
    monkeypatch.setattr("myrss.translation.request_batch_openai", lambda *args: {"bad": True})
    assert feed_filter.decide("Rules", {"title": "Title"})["decision"] == "keep"
    monkeypatch.setattr(
        "myrss.translation.request_batch_openai",
        lambda *args: (_ for _ in ()).throw(TimeoutError()),
    )
    assert feed_filter.decide("Rules", {"title": "Title"})["decision"] == "keep"


def test_filtered_article_is_durable_and_not_reclassified(db, monkeypatch):
    owner = User(name="filter-owner")
    feed = Feed(feed_url="https://example.com/filter-feed", filter_prompt="Skip local politics")
    db.add_all([owner, feed])
    db.flush()
    task = FeedTask(feed_id=feed.id, status="running", generation=1)
    job = Job(owner_id=owner.id, type="refresh", trigger="scheduled")
    db.add_all([task, job])
    db.flush()
    db.add(JobItem(job_id=job.id, task_id=task.id))
    db.commit()
    entry = {
        "dedupe_key": "filtered-key", "url": "https://example.com/post",
        "title": "State election", "summary": "A local race", "published_at": now(),
        "content_extent": "summary", "content_source": "feed", "content_html": "<p>Body</p>",
        "content_text": "Body",
    }
    monkeypatch.setattr("myrss.fulltext.summary_candidate", lambda value: True)
    monkeypatch.setattr("myrss.fulltext.extractor.enrich", lambda value: value)
    calls = []

    def skip(prompt, value):
        calls.append(value["dedupe_key"])
        return {**value, "stage": "filtered", "filter_reason": "州级政治"}

    monkeypatch.setattr(feed_filter, "apply", skip)
    parsed = {"title": "Feed", "entries": [entry]}
    result = extract_scheduled_articles((task.id, 1, feed.feed_url, None, None), parsed)
    assert result["entries"][0]["stage"] == "filtered"
    store_entries(db, feed.id, result["entries"])
    db.commit()
    db.expire_all()
    article = db.scalar(select(Article))
    assert article.stage == "filtered" and article.filter_reason == "州级政治"
    pipeline.advance(article.id)
    db.expire_all()
    assert db.get(Article, article.id).stage == "filtered"
    result = extract_scheduled_articles((task.id, 1, feed.feed_url, None, None), parsed)
    assert result["entries"][0]["dedupe_key"] == "filtered-key" and calls == ["filtered-key"]
