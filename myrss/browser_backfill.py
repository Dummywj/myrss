"""Bounded metadata repair; explicit IDs, preserved article identities and user states."""

from sqlalchemy import or_, select, update

from myrss.agent_contract import Policy
from myrss.browser_content import article_entries, content_identity
from myrss.browser_runner import make_task, run_browser
from myrss.models import Article, ArticleFeed, Feed, Subscription
from myrss.worker import store_entries


def backfill_batch(
    db, feed_id, article_ids, *, expected_titles=None, runner=run_browser, hosts=None
):
    if not 1 <= len(article_ids) <= 8 or len(set(article_ids)) != len(article_ids):
        raise ValueError("Backfill requires 1..8 explicit unique article IDs")
    feed = db.get(Feed, feed_id)
    if not feed or feed.collection_mode != "browser":
        raise ValueError("Expected browser feed")
    articles = list(
        db.scalars(
            select(Article)
            .where(
                Article.id.in_(article_ids),
                or_(
                    Article.feed_id == feed.id,
                    Article.id.in_(
                        select(ArticleFeed.article_id).where(ArticleFeed.feed_id == feed.id)
                    ),
                ),
            )
        )
    )
    if len(articles) != len(article_ids) or any(not article.url for article in articles):
        raise ValueError("Every requested ID must belong to the feed and have a URL")
    urls = [article.url for article in articles]
    task = make_task(
        feed.browser_target_url,
        Policy(max_items=8, max_actions=100, max_scrolls=2, max_duration_seconds=600),
        backfill_urls=urls,
    )
    report = runner(
        task, create_blank_group=True, verify_content=True, **({"hosts": hosts} if hosts else {})
    )
    if (
        report.execution_error
        or report.result.status not in {"succeeded", "partial"}
        or not (report.content_audit or {}).get("matched")
    ):
        return {"applied": False, "report": report.summary()}
    parsed = article_entries(report.result)
    allowed = {content_identity(url) for url in urls}
    entries = [entry for entry in parsed["entries"] if content_identity(entry["url"]) in allowed]
    # Resolve canonical/tracking variants to the stored URL so identity is preserved.
    for entry in entries:
        original = next(
            a for a in articles if content_identity(a.url) == content_identity(entry["url"])
        )
        entry["url"] = original.url
        entry["browser_metadata"]["watermark_eligible"] = (
            len(entries) == len(articles) and report.result.status == "succeeded"
        )
    inserted = store_entries(db, feed.id, entries, match_url=True)
    if inserted:
        raise ValueError("Backfill must not insert articles")
    if report.result.source_author:
        feed.title = report.result.source_author
        for ident, expected in (expected_titles or {}).items():
            db.execute(
                update(Subscription)
                .where(
                    Subscription.id == ident,
                    Subscription.feed_id == feed.id,
                    Subscription.display_title == expected,
                )
                .values(display_title=feed.title)
                .execution_options(synchronize_session=False)
            )
    return {
        "applied": True,
        "updated_ids": [
            a.id
            for a in articles
            if any(content_identity(a.url) == content_identity(e["url"]) for e in entries)
        ],
        "missing_ids": [
            a.id
            for a in articles
            if not any(content_identity(a.url) == content_identity(e["url"]) for e in entries)
        ],
        "source_author": report.result.source_author,
        "report": report.summary(),
    }
