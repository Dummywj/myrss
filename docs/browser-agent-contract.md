# 浏览器列表采集 Agent 契约

本契约定义列表/动态流的增量采集消息，版本为 `1.0`。它与现有详情页浏览器协议并行；不改变 `BrowserTask`、`BrowserResult` 或 `CandidateReview` 的既有字段和审批语义。Agent 只能处理一个平台上的一个 creator。多 creator 输入必须由服务端调用 `build_feed_tasks` 拆成独立任务，每个任务使用独立 task_id。

任务包含唯一目标 `target`（platform、creator_id、该 creator 的 URL）、`since`（该来源最新已收集发布时间，带时区；首次采集可为 null）、已知 `known_urls`/`known_item_ids`、所需 `content_types`，以及 `max_items`、`max_pages`、`timeout_seconds` 限制。Agent 应按发布时间倒序扫描，遇到 `published_at <= since` 即停止向旧内容继续；遇到已知 URL 或 item ID 不输出该条。服务端仍会独立拒绝旧条目和重复条目，不能信任 Agent 的停止声明。时间未知的条目不符合此契约，不得猜测时间。

响应是单个 JSON 对象，必须通过 `contracts/browser-feed-result.schema.json`。每条 item 必须包含 title、带时区 ISO8601 `published_at`、author、summary、canonical `url`、`platform_item_id` 和 `content_type`。任务级字段包括 `status`（ok/partial/blocked_login/blocked_captcha/failed）、reason、stop_reason（since_boundary/limit/end_of_list）、pages_visited。不得输出 Schema 之外字段。服务端绑定 task_id，验证页数/条数、内容类型、时间边界和已知/本响应内重复的 URL 与平台 ID；任一无效条目导致整份响应拒绝，不做静默过滤。

`ok` 表示正常结束；`partial` 表示有可用条目但因限制或提取问题未完成；登录与验证码分别使用 blocked_login、blocked_captcha，并在 reason 说明阻断。`stop_reason` 记录边界、限制或列表耗尽的实际停止原因。超时由 runner 的硬期限执行，不能由模型自行延长；`pages_visited` 不能超过任务上限。此契约规定消息校验和任务拆分，不代表页面真实性、网络安全或内容质量已由 Schema 证明。

现有 Pi/DeepSeek `CandidateReview` 继续对原 browser 结果执行最多三次校验、绑定已批准原始 bytes 并复验提交。Feed contract 的 `validate_feed_result` 是离线结构/任务/边界校验入口；接入执行器时应复用相同的 runner-owned review gate，不能接受模型提供的校验收据。
