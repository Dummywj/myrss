# 平台展示总规则

本目录是服务端与 Apple 客户端共用的展示规范。新平台必须先归入文字或视频规则，再记录平台差异。

- 中间列：所有视频平台的每条内容左半部分放视频封面，右半部分放标题、作者和发布时间；见 [video.md](video.md)。
- 博客、普通 RSS、知乎等文字来源：右侧文章栏显示完整原文和原位置的行内图片；中间列用正文第一张图片作为封面，无图不留封面占位；见 [text.md](text.md)。
- `summary` 是简介，不能作为文章正文。正文使用详情接口 `content_html`；未知日期不以采集时间替代。
- 列表与详情均提供可空的 `cover_image_url`、`media_kind`、`platform`、`content_type`、`content_type_label`、`content_extent`。旧数据为 null，刷新或回填后补齐；客户端应兼容缺字段和 null。
- `content_extent`：`full` 为来源明确提供的完整内容；`summary` 为摘要或不完整正文；`none` 无正文；`unknown` 或 null 为无法确认。RSS `content:encoded` / Atom `content` 按来源的完整内容声明处理，只有 description/summary 时保守标记 summary，不能保证来源声明真实，定时 03:00/15:00（Asia/Shanghai）采集会为只有摘要的文字条目尝试读取原文页面，以 readability-lxml 提取正文；成功改为 full，失败保留 summary 和 fulltext_error。手动刷新与 API 读取不触发网页补全。
- 平台目前为 `bilibili`、`zhihu`、`rss`，允许未来扩展；媒体类别为 `video` / `text`，不能仅靠平台名称决定知乎条目布局。

## 图片加载

API 与正文保存原始绝对图片 URL，不内嵌凭据、不把 URL 永久改写成代理地址。普通来源图片直接加载；`hdslb.com` / 子域、`zhimg.com` / 子域的 HTTPS 图片使用认证的 `GET /api/v1/images/proxy?url=<编码后的原图URL>`，服务端分别设置 B 站/知乎 Referer。

客户端对封面和正文 img 使用同一图片加载器。代理与其他 API 一样携带 Bearer Authorization；WebView 需通过客户端资源加载器取回图片后提供给页面，不能把 token 放进查询参数。其他图片请求不携带 API token。正文中的链接仍指向原站。

代理仅允许上述 CDN 的 HTTPS 443，逐次校验重定向和公共 DNS、连接固定到校验 IP，最多 6 次请求、30 秒、10 MiB 压缩前后上限；不会使用受信 RSSHub 内网通道。仅返回 JPEG/PNG/GIF/WebP/AVIF，拒绝 SVG/HTML，不转发用户 Cookie 或 Authorization，认证失败 401，初始域名不允许 400，上游失败 502。图片失败保留正文和 alt，客户端不应隐藏文章。

浏览器采集保存有观察证据的原始文本和公开图片块，按原顺序生成安全 HTML；登录态或签名图片不作为可公开展示图片。采集预算不足必须标记 summary，不能用简介冒充全文。原始网页样式、脚本及交互组件不会复制。

## 英文正文逐块中文翻译

`GET /api/v1/articles/{id}` 新增可空的 `translation`（列表无此字段）。无缓存、非英文、视频、无正文、未配置凭据时可为 null；客户端须兼容缺字段。非空示例：

```json
{"lang":"zh-CN","status":"partial","blocks":[
  {"index":0,"source_text":"Original heading","translated_text":"原文标题"},
  {"index":1,"source_text":"Original paragraph","translated_text":null}
]}
```

`status` 是 `pending`（已排队/预算耗尽或处理中）、`done`（全部成功）、`partial`（部分成功）、`failed`（全部请求失败或本次限制无法处理）。`blocks` 始终按原文顺序排列，`index` 从 0 开始；`source_text` 是折叠空白后的原文纯文本，`translated_text` 为中文纯文本或 null。客户端在对应原文块下插入成功译文，使用文本渲染，不当作 HTML；失败块继续显示原文。非空 translation 对应的 `content_html` 中每块都有 `data-block-index="0"` 等属性；索引只对当前正文有效，正文变化后旧译文立即隐藏，等待下一次定时翻译或管理员回填。

可翻译块为最外层 `p`、`li`、`h1`–`h6`、`blockquote`、`figcaption`；嵌套块合并到外层，避免重复翻译，`pre`/`code` 内容排除。纯文本/行内 HTML 正文包装为段落。原始链接、强调、图片和代码仍保留在 `content_html`，翻译使用链接标签与强调文字的纯文本。语言识别使用正文块的 langdetect 英文概率 ≥ 0.8；CJK 字符占字母 ≥ 20% 或不足 20 个字母时跳过。

仅固定北京时间 03:00/15:00 的 scheduled 采集在正文提取和入库后调用 DeepSeek（RSS 与浏览器均适用，包括 304 的已存正文）。手动刷新、导入和 API 读取不产生翻译请求。所有 Worker/管理员 CLI 通过数据库 advisory lock 串行翻译；同一时段全局共用持久化计数，进程重启不能重置预算。默认每时段最多尝试 20 篇，`MYRSS_TRANSLATION_MAX_ARTICLES=0` 可禁用；失败尝试和崩溃前预留也计数。正文块文本 SHA256 缓存保证完成的相同正文不再计费；部分成功仅重试缺失块。

每篇每次最多输入 `MYRSS_TRANSLATION_MAX_CHARS` 字符（默认 24000），最多处理前 200 块；单块超过剩余额度保留 null，长段落按 4000 字符分片后合并回原索引。每请求最多 4000 原文字符/40 片、8192 输出 tokens，严格校验 JSON 对象、完整唯一索引、非空中文纯文本（数字/短专名允许原样保留）；网络/格式失败最多尝试 3 次。超限制的文章可能长期保持 partial，需要管理员调整限制后回填。正文被修改时，网络调用完成后的 hash 比较会丢弃过期结果。

配置复用主机 `~/.pi/agent/auth.json` 中 DeepSeek 的 API key；优先级为 `MYRSS_DEEPSEEK_API_KEY`、`DEEPSEEK_API_KEY`、Pi 凭据。默认 `MYRSS_DEEPSEEK_BASE_URL=https://api.deepseek.com`、`MYRSS_DEEPSEEK_MODEL=deepseek-v4-pro`，使用 non-thinking JSON 模式；容器需注入同一凭据环境变量。密钥、上游响应体和异常文本不记入日志。显式管理员宿主 CLI：`myrss translation-backfill --feed-id <id> --limit 20`（省略 feed-id 遍历所有来源）；每次调用有独立持久化预算，不受定时开关影响，成功缓存仍跳过。

成本估计（2026-11-04，[DeepSeek 官方价格](https://api-docs.deepseek.com/quick_start/pricing/)）：V4 Pro 非高峰未缓存输入 $0.66/百万 tokens，输出 $1.98/百万 tokens；高峰翻倍。假设约 1000 英文单词的文章，含 JSON/提示词共 1600 输入 tokens、约 2200 中文输出 tokens，一次成功约 **$0.0054/篇**，高峰约 **$0.0108/篇**；重试最多约三倍，长文、分片和实际 tokenization 会改变成本。这是估计而非账单；03:00 北京时间通常为非高峰，15:00 工作日为高峰，实际调用时段决定计费。
