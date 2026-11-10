# Server AI notes implementation evidence

Historical implementation report: the annotation feature described below has since been
removed from the server API and OpenAPI contract. Existing annotation rows and the original
migration chain remain as archival data; article summaries and chat remain supported.

Branch: `feat/server-ai-notes`, based on `origin/main` at `2704d7140c6f8910177ca1b1505f4d8100ab8897`.
No production checkout, container, data, or configuration was changed.

## Changes

- `9b8f1bc`: Haiku summary generation, strict HTML/JSON validation, typography, publication
  gate, serve-time append, explicit `myrss ai-summary --article ID [--force]` command.
- `15cec49`: owner-scoped annotations, CRUD, cursor pagination, validation and orphan detection
  against the exact served Chinese HTML's textContent, including the summary section.
- Third commit: persistent Haiku article chat, message history, per-conversation locking,
  session recovery, daily budget, API overlay mounts/volume, docs/OpenAPI and integrated tests.
- Migrations, in order: `d132e9a10001`, `d132e9a10002`, `d132e9a10003`.

## Live Haiku smoke

One explicit live summary/chat smoke run used a separate database `myrss_ai_smoke_test`, a synthetic
library article, and a dedicated development session directory; no production article was used.
Article ID: `1ef91db40de34f16b5f993e4f6954985`.

Summary generation returned `done`:

```html
<p>市图书馆开设了一间面向本地居民的安静阅览室，设有 20 个座位并提供免费无线网络。阅览室每日上午 9 点至下午 6 点开放，读者可在线预约座位或向图书馆员咨询。图书馆希望借此为学生和远程工作者提供一个舒适的阅读与学习空间。</p>
```

Chat returned HTTP 200, with both user and assistant messages present in database history:

> 根据文章内容，阅览室每天上午9点至下午6点开放，共有20张书桌。

The installed Claude Code 2.1.316 CLI help confirms `--resume`, `--session-id`, `--settings`,
`--setting-sources`, tools disabling and persistent sessions. Its executable includes the
`autoCompactWindow` setting and explicitly states that `CLAUDE_CODE_AUTO_COMPACT_WINDOW`
takes precedence over settings; chat sets that variable to `100000` only in its subprocess.
The user's private Claude settings were not modified or printed.

## Limits

- Earlier validation runs exposed an isolation gap: older pipeline success tests mocked the
  existing translator but reached the new always-Haiku summary sender. Those test-only
  articles also caused live summary calls before the shared offline summary fixture was
  added; live usage was therefore not limited to the one explicit smoke run. The final suite
  mocks that sender globally and does not spend provider credentials.

- The smoke tests a short successful exchange; reaching 100k tokens and restarting an actual
  Docker container were not live-tested. Resume and missing-session recovery have mocked tests,
  and the Compose overlay has a persistent named volume and passes configuration validation.
- CLI per-call budget checking can overshoot on a single model call; accounting uses returned
  `total_cost_usd` and keeps reservations for unknown timeout/failure spend.
- No automatic summary backfill runs. Explicit generation for the newest two production articles,
  branch review/merge and deployment remain with the coordinator.

## Final checks

- `.venv/bin/pytest -q`: **572 passed**, one existing Starlette/TestClient deprecation warning,
  114.19 seconds; the final suite uses the shared mock for Haiku article summaries.
- `.venv/bin/ruff check myrss tests migrations`: passed.
- `.venv/bin/alembic check` with explicitly selected `myrss_test`: no new upgrade operations.
- Compose base + Claude overlay configuration validation with dummy environment values: passed.
- `git diff --check`: passed.
- The temporary live-smoke API token record was removed after verification; the synthetic
  test article/messages remain in the isolated smoke database for review.
