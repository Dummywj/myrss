# HTTP API v1 设计

这是第一版接口基线。标准 RSS / Atom 路径已实现；运行后由 FastAPI 在 /docs 和 /openapi.json 提供请求与响应模型，使用方式见 running.md。

本地客户端开发可直接读取 [OpenAPI 快照](../contracts/http-api.openapi.json)，无需连接服务器。服务端接口变更后运行 `.venv/bin/python scripts/export_openapi.py` 同步快照；联调时以部署实例的 /openapi.json 为准。

## 1. 通信约定

- 基础路径 `/api/v1`，公网使用 HTTPS。不要求客户端依赖特定 HTTP 版本。
- 认证：`Authorization: Bearer <token>`。第一版令牌由管理员配置到各客户端，不提供注册或密码登录流程。
- 普通请求和响应使用 `application/json`，OPML 上传使用 `multipart/form-data`；UTF-8 编码。
- ID 是不透明字符串；字段采用 `snake_case`；时间使用 RFC 3339 UTC，例如 `2026-11-02T08:00:00Z`。源发布时间未知时为 `null`，不伪造发布时间。
- `POST` 创建资源，`GET` 只查询，`PATCH` 部分修改，`DELETE` 删除。创建成功 201，后台受理 202，读取和修改 200，删除成功 204 且无正文。
- 用户数据响应默认 `Cache-Control: no-store`。成功响应直接返回资源对象，不使用所有结果都返回 200 的外层封装。
- PATCH 中缺失字段表示不修改；仅明确可空的字段允许 `null`。未知写入字段返回 422；客户端容忍响应新增字段。

客户端与服务端只需约定 HTTP API；不另造一套传输协议。

## 2. 接口清单

| 方法 | 路径 | 行为 / 成功码 |
| --- | --- | --- |
| POST | `/api/v1/imports/opml` | 导入 OPML，202 + 导入任务 |
| GET | `/api/v1/groups` | 当前用户的分组平铺列表，200 |
| POST | `/api/v1/groups` | 新建分组，201 |
| PATCH | `/api/v1/groups/{group_id}` | 修改名称或父分组，200 |
| DELETE | `/api/v1/groups/{group_id}` | 删除空分组，204；非空返回 409 |
| GET | `/api/v1/subscriptions` | 查询订阅及状态，200 |
| POST | `/api/v1/subscriptions` | 新增订阅，等待统一采集时段，201 |
| PATCH | `/api/v1/subscriptions/{subscription_id}` | 名称、所属分组、暂停状态，200 |
| DELETE | `/api/v1/subscriptions/{subscription_id}` | 退订，204 |
| POST | `/api/v1/refresh-jobs` | 仅管理员创建全部或指定订阅的刷新任务，202 |
| GET | `/api/v1/jobs/{job_id}` | 查询进度、统计、结果，200 |
| GET | `/api/v1/jobs/{job_id}/items` | 分页查询逐项结果，200 |
| GET | `/api/v1/articles` | 文章分页与筛选，200 |
| GET | `/api/v1/articles/{article_id}` | 文章详情及净化正文，200 |
| PATCH | `/api/v1/articles/{article_id}/state` | 更新阅读 / 收藏状态，200 |
| GET | `/api/v1/settings` | 每日刷新配置，200 |
| PATCH | `/api/v1/settings` | 修改每日刷新配置，200 |
| GET | `/health/live` | 进程存活，200，无需认证 |
| GET | `/health/ready` | 数据库与迁移就绪，200 / 503，无需认证，不暴露内部详情 |
| GET | `/api/v1/me` | 查询当前令牌所属用户 ID，200 |

普通订阅列表与任务子项列表使用 `limit` 和 `cursor`，默认 50、最多 200；分组最多 1,000 个，一次返回完整平铺树。列表统一为 `{ "items": [], "next_cursor": null }`。

## 3. OPML 导入

```http
POST /api/v1/imports/opml HTTP/1.1
Authorization: Bearer <token>
Content-Type: multipart/form-data; boundary=example-boundary
Idempotency-Key: <client-generated-key>

--example-boundary
Content-Disposition: form-data; name="file"; filename="subscriptions.opml"
Content-Type: application/xml

<opml version="2.0"><head/><body><outline text="Example" type="rss" xmlUrl="https://example.com/feed.xml"/></body></opml>
--example-boundary--
```

`file` 为必填字段，只支持合并模式，不删除原有订阅。文件限制、重复项与分组处理见架构文档。

```http
HTTP/1.1 202 Accepted
Location: /api/v1/jobs/job_import_01
Content-Type: application/json
Cache-Control: no-store

{"id":"job_import_01","type":"opml_import","status":"queued","poll_after_seconds":2}
```

任务成功结果示例：`result = {"created":12,"existing":3,"duplicates":1,"invalid":2,"refresh_job_id":null}`。各计数互斥，之和等于源条目数；分组 outline 不计入源条目数。无效条目的原因在 items 中返回。存在无效条目时最终状态为 `partial_failed`，全部无效则为 `failed`。

## 4. 分组和订阅

新建分组请求：`{"name":"技术","parent_id":null}`；响应包括 `id`、`name`、`parent_id`。修改父分组不得形成环，同父级重名返回 409。

新建订阅请求：

```json
{
  "feed_url": "https://example.com/feed.xml",
  "display_title": "示例博客",
  "group_id": null
}
```

仅校验地址与用户权限，不阻塞等待远端网站。仅保存订阅，等待下一个统一采集时段；201 返回完整订阅及 `initial_refresh_job_id: null`，客户端必须接受空值。相同用户重复添加同一规范化 URL 返回 409，携带已有 `subscription_id`。

订阅列表支持 `group_id`、`paused` 筛选。返回示例：

```json
{
  "items": [{
    "id": "sub_01",
    "feed_id": "feed_01",
    "feed_url": "https://example.com/feed.xml",
    "display_title": "示例博客",
    "group_id": null,
    "paused": false,
    "unread_count": 8,
    "refresh_status": "ok",
    "last_attempt_at": "2026-11-02T08:00:00Z",
    "last_success_at": "2026-11-02T08:00:00Z",
    "next_refresh_at": "2026-11-03T07:00:00Z",
    "last_error": null
  }],
  "next_cursor": null
}
```

`refresh_status` 为 `never_fetched|ok|error|requires_login|requires_attention`；表示最近结果，是否正在刷新通过任务接口判断。`last_error` 为 `null` 或 `{ "code":"fetch_timeout", "message":"源请求超时" }`。未读计数属于响应时刻的数据，不保证与随后文章查询构成同一快照。

订阅 PATCH 接受 `display_title`（非空字符串）、`group_id`（可空）、`paused`（布尔值），至少一个字段。第一版不支持修改既有订阅的 feed_url；通过新增与退订完成。

## 5. 手动刷新与任务

此接口仅供管理员/CLI 使用，需要通过服务器 `myrss token-create --admin --name operations` 创建的专用管理员令牌。所有已有令牌和默认新令牌都没有该权限，调用返回 403 `admin_required`；不要把管理员令牌交给 Apple 客户端。Apple 客户端不再调用此接口，界面刷新、启动和登录只查询服务器已保存的数据。服务器无密码登录接口，`GET /me` 仅验证令牌；所有 GET 均不排队采集。

```http
POST /api/v1/refresh-jobs HTTP/1.1
Authorization: Bearer <token>
Content-Type: application/json
Idempotency-Key: <client-generated-key>

{"subscription_ids":["sub_01","sub_02"]}
```

- 请求体 `{}` 表示所有未暂停订阅；显式传 ID 允许刷新暂停订阅。
- `subscription_ids` 去重后最多 1,000 个，空数组返回 422；不存在或无权限的 ID 返回 404，整个请求不产生任务。
- 没有可刷新的订阅返回 409，错误码 `no_subscriptions`。
- 202 返回与导入一致的任务引用，`type` 为 `refresh`，`Location` 指向任务资源。
- 相同源正在刷新时关联已有采集任务。每个父任务仍有独立 ID 和进度，避免一次重复点击触发重复采集。

任务详情：

```json
{
  "id": "job_refresh_01",
  "type": "refresh",
  "trigger": "manual",
  "status": "running",
  "progress": {
    "total": 3,
    "completed": 2,
    "succeeded": 1,
    "failed": 1
  },
  "result": {"new_articles": 5},
  "error": null,
  "created_at": "2026-11-02T08:00:00Z",
  "started_at": "2026-11-02T08:00:01Z",
  "finished_at": null,
  "poll_after_seconds": 2
}
```

`type`：`opml_import|refresh`。`trigger`：`manual|scheduled|import`。

状态流转：`queued → running → succeeded|partial_failed|failed`。终态不可变；全部成功为 succeeded、部分失败为 partial_failed、全部失败或任务级异常为 failed。`completed = succeeded + failed`，统计只计入已结束子项，正常终止时等于 total；任务级异常可在子项未完成时终止，并提供 error。

子项接口返回 `id`、`subscription_id`（导入项可空）、`source_index`（导入项使用从 0 起的源条目序号）、`status`、`new_articles`、`error`。子项状态为 `queued|running|succeeded|failed`，复用任务时映射其状态。跳过重复项作为成功并在导入子项 `outcome` 标明 `created|existing|duplicate|invalid`，invalid 是失败；刷新子项 outcome 为 null。错误码包括 `fetch_timeout`、`rate_limited`、`invalid_feed`、`http_error`、`requires_login`、`requires_attention`。

客户端按 `poll_after_seconds` 轮询，网络故障时指数退避，任务终止后停止。已进入队列的任务不因客户端断线而取消。第一版不实现取消或 WebSocket。

导入任务和刷新任务创建接口支持可选 `Idempotency-Key`：按用户、方法和路径隔离，键长 1–128，保留 24 小时；同键同请求重放原状态码、响应和 Location，同键不同内容返回 409。正文以规范化 JSON 或上传文件内容摘要比较，multipart boundary 不参与比较；并发同键只能创建一个任务。无键请求可能创建多个父任务，但仍共享源采集任务。

## 6. 文章查询、分页与状态

```http
GET /api/v1/articles?subscription_id=sub_01&is_read=false&limit=50 HTTP/1.1
Authorization: Bearer <token>
```

可选过滤：`subscription_id`、`group_id`、`is_read`、`is_starred`。subscription_id 与 group_id 不能同时传，违反返回 422；分组筛选包含后代分组。收藏查询可包含已退订源中的收藏文章，其余仅返回当前订阅范围；无权访问单篇文章时返回 404。

```json
{
  "items": [{
    "id": "article_01",
    "feed_id": "feed_01",
    "subscription_id": "sub_01",
    "title": "一篇文章",
    "title_zh": null,
    "summary_zh": null,
    "url": "https://example.com/posts/1",
    "author": "作者",
    "published_at": "2026-11-01T10:00:00Z",
    "first_seen_at": "2026-11-02T08:00:00Z",
    "summary": "纯文本摘要",
    "is_read": false,
    "is_starred": false
  }],
  "next_cursor": "opaque-cursor"
}
```

列表和详情均包含可选、可空的 `summary_zh`（简体中文列表摘要）。客户端优先显示 `summary_zh`，为空时回退到 `summary`。翻译源与列表返回的 `summary` 一致（网页存根可能替换为正文），去除 HTML、折叠空白后仅取约 400 字符，在句子或词边界截断；文章是否为英文由正文、无正文时由摘要判断，不使用标题。英文文章发布前补齐摘要，空摘要不阻塞；非英文文章不生成此字段。管理员使用 `myrss summary-backfill --limit 100` 补齐历史记录，省略 `--limit` 或设为 0 处理全部缺失候选，每批最多 20 条，复用配置的翻译后端及每日预算，批次验证失败后逐条重试。命令幂等，不改变发布或流水线状态，输出 `selected`、`done`、`failed`、`pending` 计数。

列表和详情均包含可选、可空的 `title_zh`（简体中文标题）。`title` 始终保留原文；客户端优先显示 `title_zh`，为空时回退到 `title`。英文标题在发布前完成翻译；中文等非英文标题不生成 `title_zh`。已发布的历史文章可暂为空，管理员使用 `myrss title-backfill --limit 100` 补齐；该命令每批最多 40 条，复用 `MYRSS_TRANSLATION_BACKEND=deepseek|haiku` 与每日预算熔断，重复执行只处理缺失标题，不改变发布状态。省略 `--limit`（或设为 0）表示处理全部候选；JSON 输出 `selected`、`done`、`failed`、`pending` 计数，后两者分别表示批次验证失败与预算耗尽后未处理的数量。

文章默认按 `(coalesce(is_read,false) ASC, published_at DESC NULLS LAST, id ASC)` 排序；未知发表时间保留 null，first_seen_at 仅用于游标窗口上界，不代替发表时间。limit 默认 50、最多 200。版本 2 游标绑定用户、全部筛选、初始查询上界、状态版本和排序位置；旧格式/非法游标和状态写后沿用的游标统一返回 400 invalid_cursor。客户端状态写成功后应丢弃分页游标、重新加载首屏。后续新文章不会插入当前窗口，但 metadata 时间回填、退订仍可能改变集合，不承诺完整快照。无更多数据返回 next_cursor=null。

详情接口在列表字段上增加 `content_html`、`content_text`、`content_source`。正文可为 null；`content_source` 为 `feed|web|none`，默认 RSS 路径产生 feed 或 none；可选宿主 Codex 浏览器 Worker 产生 web 简介：知乎从实际正文理解生成文章简介，B站复制真实视频简介；summary 仅简介本身，content_text 可带“文章简介”或“视频简介”开头，无视频简介时 summary/content_text 均为空字符串。content_html 必须经过服务端净化，原文链接供用户跳转；列表不传完整 HTML。退订后的收藏文章 subscription_id 可为 null。

```http
PATCH /api/v1/articles/article_01/state HTTP/1.1
Authorization: Bearer <token>
Content-Type: application/json

{"is_read":true,"is_starred":true}
```

至少传一个布尔字段。返回 `{"article_id":"article_01","is_read":true,"is_starred":true,"updated_at":"2026-11-02T08:05:00Z"}`。重复设为同值不会产生附加业务效果；并发操作按数据库提交顺序，对实际提交字段采用最后写入结果。客户端用绝对值更新，不发送 toggle，减少重试歧义。

## 7. 调度设置

```json
{
  "refresh_enabled": true,
  "daily_refresh_time": "03:00",
  "timezone": "UTC"
}
```

GET/PATCH 保留以上三个兼容字段（仍验证类型、时间和 IANA 时区），但其值不再控制调度。自动采集统一固定为 Asia/Shanghai 每日 03:00、15:00（UTC 前一天 19:00、当天 07:00），与服务器 TZ 和用户设置无关。`next_refresh_at` 为下一全局时段的 UTC 时间，仅用于展示；没有按订阅间隔轮询。暂停订阅不参与定时采集，停用的 browser Worker 对应源继续跳过。新增订阅和 OPML 导入均不触发采集，导入结果 `refresh_job_id` 固定为空。

调度游标与任务在同一数据库事务提交；重启或多 Worker 不重复创建同一时段的调度。首次启动及停机恢复均只补最近一个时段，遗漏多天不会逐时段回放。已有排队/运行任务继续执行并复用；网络重试和源冷却可能使实际请求晚于时段，Worker 的短轮询仅检查队列/时段，不产生间隔采集。

## 8. 统一错误和限流

采用 RFC 9457 的 `application/problem+json`：

```http
HTTP/1.1 422 Unprocessable Content
Content-Type: application/problem+json
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Unprocessable Content",
  "status": 422,
  "detail": "subscription_ids 不能是空数组",
  "instance": "/api/v1/refresh-jobs",
  "code": "invalid_subscription_ids",
  "request_id": "req_01"
}
```

`code` 是客户端分支判断依据，不能依赖中文 detail。校验错误可增加 `errors` 数组，元素为 `{ "field":"subscription_ids", "code":"empty", "message":"不能为空" }`。

| 状态码 | 适用情况 |
| --- | --- |
| 400 | 非法 JSON、非法游标 |
| 401 | 缺少 / 无效 / 已撤销 Token；返回 WWW-Authenticate: Bearer |
| 403 | 已认证，但操作被权限或策略禁止 |
| 404 | 资源不存在或不属于当前用户；包括任务过期 |
| 409 | 重复订阅、分组非空、幂等键冲突、无订阅可刷新 |
| 413 | 文件或请求体超限 |
| 415 | 不支持的 Content-Type |
| 422 | 参数、OPML 结构或字段语义错误 |
| 429 | 当前用户接口限流；返回 Retry-After 秒数 |
| 500 / 503 | 内部错误 / 暂时不可用，不泄露堆栈或凭据 |

刷新 / 导入创建默认按用户合计每分钟 10 次，其他认证接口每分钟 300 次；初始值可配置。被采集网站返回的 429 属于任务子项错误，不把查询任务接口改为 429。任务已接受后发生的抓取失败也不改变此前的 202。

## 9. 兼容性与参考

v1 可新增可选字段、可选参数；删除字段、修改字段类型和改变已有业务语义需新版本。客户端对于未知任务状态应显示处理中或未知状态，并保留手动查询入口，不把未知值当作成功。

- [HTTP 语义 RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html)
- [错误详情 RFC 9457](https://www.rfc-editor.org/rfc/rfc9457.html)
- [OpenAPI 规范](https://spec.openapis.org/oas/latest.html)

文章详情增加可空 `ai_summary_html`。有中文译文时，详情的 `content_html_zh` 在返回时追加
`<section data-ai-summary="1"><h2>Haiku 总结</h2>…</section>`；原译文存储不变。
新英文文章在正文翻译成功后生成 Haiku 总结，失败沿用翻译重试与放弃策略；不自动补历史文章。
管理员可用 `myrss ai-summary --article ID [--article ID ...] [--force]` 显式生成。

标注按用户隔离：`GET /api/v1/annotations?article_id=ID&limit=100&cursor=...`（1–200，
最新优先）；`POST /api/v1/articles/{id}/annotations` 返回 201；
`PATCH /api/v1/annotations/{id}` 修改 style/note；`DELETE` 返回 204。
style 仅 underline/highlight，note 可空且最多 2000 字符；anchor 含 quote（1–1000）、
prefix/suffix（各最多 32）、非负 start 与大于 start 的 end，创建时 quote 必须等于
当前返回中文 HTML（含总结）的 textContent[start:end]。不合并块间空白、不额外插入换行。
无中文译文返回 409 translation_unavailable；读取时 quote 已不在正文中则 orphaned=true。

文章对话：`GET /api/v1/articles/{id}/chat` 返回按时间升序的 `{messages:[...]}`；
`POST` 接受 `{question:"..."}`（1–2000 字符，至少一个非空白字符），返回 `{question,answer}`。
消息含 id、role（user/assistant）、content、created_at；回答支持 Markdown，默认中文。
`DELETE` 清空当前用户与文章的全部消息并重置 CLI 会话，返回 204。
同一用户/文章仅允许一个生成或清空操作；同时请求返回 409 chat_busy。
超时 120 秒返回 504 chat_timeout，CLI 不可用返回 503 chat_unavailable；5xx 时问题仍保留。
今日独立预算用尽返回 429 chat_budget_exceeded；`MYRSS_CHAT_DAILY_USD` 默认 5 美元。
每次先预留最多 1 美元，以 CLI total_cost_usd 结算；不确定费用（如超时）保留预留金额，
并向 CLI 传入剩余请求预算。CLI 的预算检查发生在模型调用之间，单次调用可能超过余额。

可选 compose.claude.yaml 为 API 挂载同一 pinned CLI 与 managed settings，并用 named volume
claude-chat 保存会话；默认 compose.yaml 不变，没有 CLI 的 API 返回 503。
每个 owner/article 保存一个 session_id，后续使用 --resume；会话文件丢失时用最近 20 条
消息（每条最多 6000 字符）和文章参考重建。文章中英文各最多 45000 字符，视为不可信参考。
CLI 内置工具、MCP、斜杠命令均禁用，项目与用户设置不自动加载；managed settings 仍加载。
chat 子进程设置 CLAUDE_CODE_AUTO_COMPACT_WINDOW=100000（已在本机 Claude 2.1.316 二进制确认
该环境变量及 autoCompactWindow 设置的支持），不修改用户 ~/.claude/settings.json。
宿主开发可设置 MYRSS_CHAT_SESSION_DIR 与 MYRSS_CHAT_CLAUDE_SETTINGS 指向专用会话目录及
已有私有设置文件；不要将凭据或会话卷纳入 Git。
