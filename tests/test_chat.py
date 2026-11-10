import json
import subprocess
from pathlib import Path
from types import SimpleNamespace

import pytest

from myrss.models import ChatBudget, ChatConversation, now


@pytest.fixture
def provider(monkeypatch, tmp_path):
    monkeypatch.setenv("MYRSS_CHAT_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr("myrss.chat.shutil.which", lambda _: "/mock/claude")
    calls = []

    def run(args, **kwargs):
        calls.append((args, kwargs))
        ident = args[args.index("--session-id") + 1] if "--session-id" in args else args[args.index("--resume") + 1]
        path = Path(kwargs["env"]["CLAUDE_CONFIG_DIR"]) / "projects" / "test" / f"{ident}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{}\n")
        return SimpleNamespace(returncode=0, stdout=json.dumps({"result": "文章讨论了中文阅读。", "total_cost_usd": 0.01}))
    monkeypatch.setattr("myrss.chat.subprocess.run", run)
    return calls


def test_chat_resume_recovery_clear(client, db, auth, translated_article, provider):
    path = f"/api/v1/articles/{translated_article.id}/chat"
    assert client.get(path, headers=auth).json() == {"messages": []}
    first = client.post(path, headers=auth, json={"question": "总结文章"})
    assert first.status_code == 200, first.text
    assert "--session-id" in provider[0][0]
    assert provider[0][1]["env"]["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] == "100000"
    assert provider[0][1]["timeout"] == 120
    args = provider[0][0]
    prompt = args[args.index("--system-prompt") + 1]
    assert '"chinese": "中文正文Haiku 总结中文总结。"' in prompt
    assert '"original": "Original"' in prompt
    assert client.post(path, headers=auth, json={"question": "再解释"}).status_code == 200
    assert "--resume" in provider[1][0]
    chat = db.query(ChatConversation).one()
    for item in Path(provider[0][1]["env"]["CLAUDE_CONFIG_DIR"]).glob("projects/**/*.jsonl"):
        item.unlink()
    assert client.post(path, headers=auth, json={"question": "恢复上下文"}).status_code == 200
    assert "--session-id" in provider[2][0]
    assert "recent_messages" in provider[2][1]["input"]
    db.refresh(chat)
    assert len(client.get(path, headers=auth).json()["messages"]) == 6
    assert client.delete(path, headers=auth).status_code == 204
    assert client.get(path, headers=auth).json()["messages"] == []


def test_chat_budget(client, db, auth, translated_article, provider):
    db.add(ChatBudget(day=now().date().isoformat(), spent_usd=5))
    db.commit()
    response = client.post(f"/api/v1/articles/{translated_article.id}/chat", headers=auth, json={"question": "问题"})
    assert response.status_code == 429
    assert response.json()["code"] == "chat_budget_exceeded"
    assert provider == []


def test_chat_timeout_and_unavailable_keep_question(client, db, auth, translated_article, provider, monkeypatch):
    path = f"/api/v1/articles/{translated_article.id}/chat"
    def timeout(*args, **kwargs):
        raise subprocess.TimeoutExpired("claude", 120)
    monkeypatch.setattr("myrss.chat.subprocess.run", timeout)
    response = client.post(path, headers=auth, json={"question": "等待"})
    assert response.status_code == 504, response.text
    assert response.json()["code"] == "chat_timeout"
    assert len(client.get(path, headers=auth).json()["messages"]) == 1
    monkeypatch.setattr("myrss.chat.shutil.which", lambda _: None)
    assert client.post(path, headers=auth, json={"question": "重试"}).status_code == 503
    assert len(client.get(path, headers=auth).json()["messages"]) == 2


def test_chat_busy(client, auth, translated_article, provider):
    from sqlalchemy.orm import Session

    from myrss.chat import conversation_lock
    from myrss.db import engine
    from myrss.models import User
    with Session(engine()) as db:
        owner = db.query(User).filter_by(name="test").one().id
    with conversation_lock(owner, translated_article.id):
        response = client.post(f"/api/v1/articles/{translated_article.id}/chat", headers=auth, json={"question": "问题"})
        assert response.status_code == 409
        assert response.json()["code"] == "chat_busy"
