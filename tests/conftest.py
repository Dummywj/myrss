import os

import pytest
from alembic import command
from alembic.config import Config
from dotenv import dotenv_values
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url
from sqlalchemy.orm import Session

base_url = make_url(os.getenv("MYRSS_DATABASE_URL") or dotenv_values(".env")["MYRSS_DATABASE_URL"])
test_url = make_url(
    os.getenv("MYRSS_TEST_DATABASE_URL")
    or base_url.set(database="myrss_test").render_as_string(hide_password=False)
)
if not test_url.database.endswith("_test"):
    raise RuntimeError("Tests require a database name ending in _test")
os.environ["MYRSS_DATABASE_URL"] = test_url.render_as_string(hide_password=False)

from myrss.api import app  # noqa: E402
from myrss.auth import digest  # noqa: E402
from myrss.db import engine  # noqa: E402
from myrss.models import ApiToken, Article, Base, Feed, Subscription, User, now  # noqa: E402
from myrss.translation_dom import fingerprint  # noqa: E402


@pytest.fixture(autouse=True)
def isolated_browser_lock(tmp_path, monkeypatch):
    # Offline fixtures must neither block nor be blocked by a real host browser run.
    monkeypatch.setattr("myrss.browser_runner.LOCK_DIRECTORY", tmp_path / "browser-lock")


@pytest.fixture(scope="session", autouse=True)
def database():
    admin = create_engine(test_url.set(database="postgres"), isolation_level="AUTOCOMMIT")
    with admin.connect() as conn:
        exists = conn.scalar(
            text("SELECT 1 FROM pg_database WHERE datname=:name"), {"name": test_url.database}
        )
        if not exists:
            conn.exec_driver_sql('CREATE DATABASE "' + test_url.database.replace('"', '""') + '"')
    admin.dispose()
    command.upgrade(Config("alembic.ini"), "head")
    yield
    engine().dispose()


@pytest.fixture(autouse=True)
def clean_database(database):
    with engine().begin() as conn:
        names = ",".join('"' + t.name + '"' for t in Base.metadata.sorted_tables)
        conn.exec_driver_sql("TRUNCATE " + names + " CASCADE")


@pytest.fixture
def db():
    with Session(engine(), expire_on_commit=False) as value:
        yield value


@pytest.fixture
def client():
    with TestClient(app) as value:
        yield value


@pytest.fixture
def auth(db):
    user = User(name="test")
    db.add(user)
    db.flush()
    db.add(ApiToken(owner_id=user.id, digest=digest("test-token"), name="test", is_admin=True))
    db.commit()
    return {"Authorization": "Bearer test-token"}


@pytest.fixture
def translated_article(db, auth):
    """An owned, visible article with a completed translation and AI summary."""
    owner = db.query(User).filter_by(name="test").one()
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="one", title="标题", summary="摘要",
                      content_html="<p>Original</p>", content_html_zh="<p>中文正文</p>",
                      ai_summary_html="<p>中文总结。</p>",
                      translation={"fingerprint": fingerprint("<p>Original</p>"),
                                   "status": "done", "lang": "zh-CN"})
    db.add(article)
    db.add(Subscription(owner_id=owner.id, feed_id=feed.id, display_title="feed",
                        next_refresh_at=now()))
    db.commit()
    return article


@pytest.fixture(autouse=True)
def offline_translation(monkeypatch):
    # Never spend host provider credentials during database/API tests.
    monkeypatch.setattr("myrss.translation.credentials", lambda: None)


@pytest.fixture(autouse=True)
def offline_precheck(monkeypatch):
    # Browser protocol tests never use host session cookies or external HTTP.
    monkeypatch.setattr("myrss.precheck.precheck.check", lambda *args: ("unsupported", 0))


@pytest.fixture(autouse=True)
def legacy_articles_are_published(request, clean_database):
    """Pre-pipeline tests create ready articles; pipeline tests opt out with @pytest.mark.pipeline."""
    default = "discovered" if request.node.get_closest_marker("pipeline") else "published"
    with engine().begin() as conn:
        conn.exec_driver_sql(f"ALTER TABLE articles ALTER COLUMN stage SET DEFAULT '{default}'")
    yield
    with engine().begin() as conn:
        conn.exec_driver_sql("ALTER TABLE articles ALTER COLUMN stage SET DEFAULT 'discovered'")


@pytest.fixture(autouse=True)
def isolated_image_store(tmp_path, monkeypatch):
    monkeypatch.setenv("MYRSS_IMAGE_DIR", str(tmp_path / "images"))
    from myrss.config import settings

    settings.cache_clear()
    yield
    settings.cache_clear()


@pytest.fixture(autouse=True)
def unlock_stages(request, monkeypatch):
    if request.node.get_closest_marker("unlocked"):
        monkeypatch.setattr("myrss.worker.LOCKED_STAGES", ())


@pytest.fixture(autouse=True)
def offline_ai_summary(monkeypatch):
    # New summary calls always use Haiku regardless of the translation backend.
    def summary(*args, usage_callback=None, **kwargs):
        if usage_callback:
            usage_callback({"cost_usd": 0})
        return {"summary_html": "<p>本文介绍了文章的主要观点，并概述了相关背景。</p>"}
    monkeypatch.setattr("myrss.ai_summary.request_batch_haiku", summary)
