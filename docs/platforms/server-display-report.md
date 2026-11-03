# 平台展示服务端交付报告

## API 精确变更

HTTP 快照：`contracts/http-api.openapi.json`。

`GET /api/v1/articles` 的 `items[]` 与 `GET /api/v1/articles/{article_id}` 均新增以下非必填、可空字段（缺省 null，保留旧字段）：

| 字段 | 类型 | 语义 |
| --- | --- | --- |
| cover_image_url | string/null | 视频封面；文字正文首图；无图 null；原图绝对 URL |
| media_kind | video/text/null | 中间列使用的视频/文字展示规则 |
| platform | string/null | bilibili/zhihu/rss，可扩展 |
| content_type | string/null | 原始内容类别，知乎含 activity/pin/answer/article/video/column |
| content_type_label | string/null | 中文标签：动态/想法/回答/文章/视频/专栏；未知值原样返回 |
| content_extent | full/summary/none/unknown/null | 原文完整度；摘要源 summary，旧记录 null |

详情原有 `content_html`、`content_text`、`content_source` 位置与类型不变。`content_html` 现在保留清洗后的 img、figure/figcaption 和绝对图片地址；浏览器入库保留原文块与公开图片的顺序，summary 单独保存简介，不再用简介覆盖正文。列表不额外发送完整 HTML。

新增 `GET /api/v1/images/proxy?url=<原图URL>`，需要与其他 API 相同的 Bearer 认证。成功 200，响应为 image/jpeg、image/png、image/gif、image/webp 或 image/avif 二进制；未认证 401，初始 CDN 域名不允许 400，参数过长 422，上游/网络/跳转/类型失败 502。域名、Referer、边界和客户端 WebView 接入要求见 README。

## Browser 契约

`ContentItem` 新增可选 `cover_image_url` 与 `content_type`；封面必须匹配该条目的详情观察图片。浏览器指令要求全文与行内图片，完整度 full 时校验连续原文块完整覆盖；预算不足保留 summary/partial，不能声称完整。

通用 `FeedItem` 原有必填 content_type 保留，枚举扩展 activity/pin/answer/column；新增可选 cover_image_url、content_html、content_extent。`FeedTask.content_types` 同步扩展枚举；未请求的类别仍会被严格拒绝。旧消息仍可解析；该通用契约当前供离线/后续采集使用，不能把它误认作已经启用的独立入库通道。快照在 `contracts/browser-agent-result.schema.json`、`contracts/browser-feed-result.schema.json`、`contracts/browser-feed-task.schema.json`，导出脚本已统一覆盖这四类契约。

## 数据库和限制

迁移 `e31d8a2b74c0`（接在调度迁移 `d90e27503a11` 后）仅向 articles 增加五个 nullable 列；中文标签由服务端映射，不重复存储。旧文章不会自动重抓，须后续刷新或现有浏览器回填后补齐；旧内容完整度保持 null。

普通 RSS 不抓取网页补全文，content:encoded/Atom content 的 full 依赖来源声明，只有摘要时明确 summary。浏览器生成的是原文文本与图片块的安全 HTML，不复制网页 CSS/交互。私有或签名媒体不会作为公开图片落入 HTML；长文受现有采集预算限制。没有实施部署，也没有执行生产库迁移或真实站点采集验收。

## 验证

测试使用独立 `myrss_platform_test` / `myrss_platform_fast_test` 数据库，避免与调度任务争用；专项测试 114 项通过，新增正文替换/保留与完整度测试在后续验证中覆盖。`ruff check myrss tests migrations` 通过，`alembic check` 报告无额外迁移操作，OpenAPI 快照与运行时 schema 完全一致。全量运行 303 项，302 项通过，一项仍断言旧行为“正文为空”；该断言已改为检查独立简介为空、原文存在，随后对浏览器 Worker、原文证据与平台展示测试统一复验，65 项全部通过。另一次最新正文与平台专项验证 49 项全部通过（包含私有/签名图片不作为公开图片展示且标记 summary）。
