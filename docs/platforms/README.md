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
