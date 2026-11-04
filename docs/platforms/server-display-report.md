# 平台展示服务端交付报告

## API 精确变更

HTTP 快照：`contracts/http-api.openapi.json`。

`GET /api/v1/articles` 的 `items[]` 与 `GET /api/v1/articles/{article_id}` 均新增以下非必填、可空字段（缺省 null，保留旧字段）：

| 字段 | 类型 | 语义 |
| --- | --- | --- |
| cover_image_url | string/null | 视频封面；文字正文首图；无图 null；原图绝对 URL |
| media_kind | video/text/null | 中间列使用的视频/文字展示规则 |
| platform | string/null | bilibili/zhihu/rss，可扩展 |
| content_type | string/null | 原始内容类别，知乎含 upvote/activity/pin/answer/article/video/column |
| content_type_label | string/null | 中文标签：赞同/动态/想法/回答/文章/视频/专栏；未知值原样返回 |
| content_extent | full/summary/none/unknown/null | 原文完整度；摘要源 summary，旧记录 null |

详情原有 `content_html`、`content_text`、`content_source` 位置与类型不变。`content_html` 现在保留清洗后的 img、figure/figcaption 和绝对图片地址；浏览器入库保留原文块与公开图片的顺序，summary 单独保存简介，不再用简介覆盖正文。列表不额外发送完整 HTML。

新增 `GET /api/v1/images/proxy?url=<原图URL>`，需要与其他 API 相同的 Bearer 认证。成功 200，响应为 image/jpeg、image/png、image/gif、image/webp 或 image/avif 二进制；未认证 401，初始 CDN 域名不允许 400，参数过长 422，上游/网络/跳转/类型失败 502。域名、Referer、边界和客户端 WebView 接入要求见 README。

## Browser 契约

`ContentItem` 新增可选 `cover_image_url` 与 `content_type`；封面必须匹配该条目的详情观察图片。浏览器指令要求全文与行内图片，完整度 full 时校验连续原文块完整覆盖；预算不足保留 summary/partial，不能声称完整。

通用 `FeedItem` 原有必填 content_type 保留，枚举扩展 activity/pin/answer/column；新增可选 cover_image_url、content_html、content_extent。`FeedTask.content_types` 同步扩展枚举；未请求的类别仍会被严格拒绝。旧消息仍可解析；该通用契约当前供离线/后续采集使用，不能把它误认作已经启用的独立入库通道。快照在 `contracts/browser-agent-result.schema.json`、`contracts/browser-feed-result.schema.json`、`contracts/browser-feed-task.schema.json`，导出脚本已统一覆盖这四类契约。

## 数据库和限制

迁移 `e31d8a2b74c0`（接在调度迁移 `d90e27503a11` 后）仅向 articles 增加五个 nullable 列；中文标签由服务端映射，不重复存储。旧文章不会自动重抓，须后续刷新或现有浏览器回填后补齐；旧内容完整度保持 null。

普通 RSS / RSSHub 的摘要文字条目仅在 03:00/15:00（Asia/Shanghai）定时任务内尝试抓取网页补全文，content:encoded/Atom content 的 full 仍依赖来源声明。浏览器生成的是原文文本与图片块的安全 HTML，不复制网页 CSS/交互。私有或签名媒体不会作为公开图片落入 HTML；长文受现有采集预算限制。没有实施部署，也没有执行生产库迁移或真实站点采集验收。

## 验证

测试使用独立 `myrss_platform_test` / `myrss_platform_fast_test` 数据库，避免与调度任务争用；专项测试 114 项通过，新增正文替换/保留与完整度测试在后续验证中覆盖。`ruff check myrss tests migrations` 通过，`alembic check` 报告无额外迁移操作，OpenAPI 快照与运行时 schema 完全一致。全量运行 303 项，302 项通过，一项仍断言旧行为“正文为空”；该断言已改为检查独立简介为空、原文存在，随后对浏览器 Worker、原文证据与平台展示测试统一复验，65 项全部通过。另一次最新正文与平台专项验证 49 项全部通过（包含私有/签名图片不作为公开图片展示且标记 summary）。


## 摘要源补全文与赞同类型（本次增量）

`GET /api/v1/articles` 的 `items[]` 和 `GET /api/v1/articles/{article_id}` 均新增非必填、可空 `fulltext_error`，类型为 `{code: string, message: string} | null`（缺省 null）。`summary: string` 两处原来已有，仍独立返回完整源简介文本（移除 RSS 入库的 2000 字符截断）。`content_type` 可返回 `upvote`，对应 `content_type_label=赞同`；字段仍为可扩展的 string/null。没有新增 HTTP 路由或修改请求参数。详情原有 `content_html/content_text/content_source` 类型不变，提取成功使用 `content_source=web`、`content_extent=full`、正文首图作为封面；列表仍不返回完整 HTML。

迁移 `f1842a907cde`（接在 `e31d8a2b74c0` 后）只增加 articles.fulltext_error nullable JSON。readability-lxml 提取保留全部正文图片，再统一清洗 HTML 并解析链接/图片为绝对地址。正文少于 80 字符或没有比原摘要更长时保守拒绝，不声称 full。已有 web/full 正文不会被后续摘要刷新降级；定时遇到 HTTP 304 仍可重试数据库中 summary 条目。只有摘要文字条目才触发，视频跳过。

网页与 robots 请求使用公共 DNS 校验、连接固定、逐跳校验、30 秒/10 MiB/6 请求上限，禁用 RSSHub 内网信任通道。进程内跨线程每主机至少间隔 2 秒，遵守 Crawl-delay / Request-rate，等待要求超过 30 秒跳过；429/503 按 Retry-After 或至少 60 秒冷却。robots 404/410 允许，401/403 禁止，其他故障保守跳过并缓存 5 分钟；成功规则缓存 1 小时。常见失败码包括 robots_denied、robots_unavailable、robots_delay、host_cooldown、fetch_timeout、rate_limited、invalid_article_type、extraction_failed、extraction_incomplete、missing_article_url，以及原 HTTP 传输错误码。失败不会让整个 feed 失败，摘要继续可读；规则、主机延迟/冷却缓存当前为进程级，多个独立 Worker 进程不共享该缓存。

可选显式运维命令：`myrss fulltext-backfill --feed-id <feed_id> --limit 100`（省略 feed-id 为全部源，limit 范围 1–10000），仅处理已有 summary/text 条目，使用同一 robots/网络限制，输出 succeeded/failed 计数。此命令具备数据库写权限，按管理员 CLI 使用；未在生产执行。不会由 API、启动或迁移自动调用。

Browser `ContentItem` 新增可空、非必填 `activity_label`，必须匹配引用列表观察中相同 URL 的 activity 字段；通用 FeedTask.content_types / FeedItem.content_type 枚举增加 upvote。三个 Agent 快照与 HTTP OpenAPI 快照已更新。

本次验证全部使用专用 `myrss_fulltext_test`：全量基线与初版新增测试 318 项通过；最终采集/调度/展示/浏览器证据/契约专项 101 项通过；最后传输与 RSSHub 专项 64 项通过（包含 22 项补全文/赞同测试）。`ruff check myrss tests migrations`、`alembic check`、契约快照一致性和 `git diff --check` 均通过。验收使用确定性离线页面与真实测试库，未进行真实站点采集或部署，未运行生产回填。
