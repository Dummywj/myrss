# 服务端功能与架构

本文是第一版设计基线。标准 RSS / Atom 路径已实现，实际运行与验证方式见 running.md。个人使用、多端同步是当前工作假设；公开注册、多租户运营不属于第一版。

## 1. 基本功能

| 功能 | 第一版行为 |
| --- | --- |
| OPML 导入 | 上传文件，解析 xmlUrl、名称与嵌套分组；合并订阅，返回导入统计和逐项错误 |
| 订阅管理 | 手动新增、查询、重命名、分组、暂停、退订；查看最近成功和失败状态 |
| 标准采集 | 读取 RSS / Atom，保存标题、原文链接、作者、时间、摘要与源提供的正文 |
| 定时刷新 | 默认每天一次，时间和 IANA 时区可配置；客户端离线时继续执行 |
| 手动刷新 | 全部或指定订阅刷新；立即返回任务 ID，通过查询接口获取进度 |
| 文章阅读 | 按订阅、分组、未读、收藏筛选，游标分页；单篇获取正文 |
| 阅读状态 | 已读、未读、收藏、取消收藏，服务端持久化并供多端共享 |
| 运维 | 存活和就绪检查、结构化日志、数据库备份、失败任务诊断 |

OPML 是订阅清单，不是文章内容。导入完成后，定时采集读取数据库中的订阅地址，不重复读取原始上传文件。

第一阶段在共享 Feed 上保存 `collection_mode`（`rss` / `browser`）和可空的 `browser_target_url`。标准 HTTP 采集只处理 `rss` 源；`browser` 源的手动刷新逐项报告尚未接入的错误，定时刷新跳过。浏览器 Worker、全文提取、全文搜索、推送通知、OPML 导出和公开注册后续再做。

## 2. 进程与部署

采用模块化单体：一个代码仓库，两个应用进程，一套 PostgreSQL 数据库。初期不引入 Redis 或独立消息队列。

```mermaid
flowchart TD
    C[网页或移动客户端] -->|HTTPS| P[反向代理 / TLS]
    P --> A[API 进程]
    A --> D[(PostgreSQL)]
    W[Worker 进程：调度与任务执行] --> D
    W --> H[HTTP 采集适配器]
    H --> F[RSS / Atom 网站]
    H --> R[私有 RSSHub：仅 Worker 网络可达]
    W -. 第二阶段 .-> B[Chrome + OpenCLI 适配器]
    B -.-> S[站点页面]
```

- API：认证、参数校验、用户权限、读写业务数据、持久化任务；不等待网站采集。
- Worker：周期检查到期订阅、领取任务、采集解析、保存文章、更新任务进度。
- PostgreSQL：业务数据、定时计划、任务队列及执行记录的唯一持久化来源。
- RSSHub：独立轻量容器、内存缓存、资源限额和项目专用桥接网络，不发布端口；从该网络向外获取公开内容。
- Chrome：独立受限的采集能力，由 Worker 调用；不由客户端直接操作。

API 与 Worker 可以在同一台服务器分别启动。优先使用 Docker Compose 部署 API、Worker、数据库与反向代理；现有桌面 Chrome 的接入方式待验证后确定。

## 3. 建议技术栈

| 层次 | 建议 | 原因 |
| --- | --- | --- |
| API | Python + FastAPI + Pydantic | 参数校验、类型描述、生成 OpenAPI，便于客户端对接 |
| 数据库 | PostgreSQL | 事务、唯一约束和并发任务领取，兼顾 API 与 Worker |
| 数据访问 | SQLAlchemy + Alembic | 统一模型与数据库结构迁移 |
| HTTP 采集 | Python http.client + 线程池 | 固定已校验的目标 IP，并保留域名用于 TLS 校验，避免 DNS 重绑定 |
| RSS / Atom 解析 | 成熟解析库，具体依赖在实现时验证 | 处理日期、编码与订阅格式差异 |
| 调度与任务 | 数据库任务表 + Worker 定期扫描 | 任务可恢复，减少初期部署组件 |

版本在实现时验证兼容性并锁定，不使用浮动的生产依赖。

## 4. 模块边界和数据

建议模块：`api`、`subscriptions`、`imports`、`articles`、`jobs`、`collectors`、`storage`、`auth`。业务逻辑不直接依赖 OpenCLI 命令；采集器统一返回规范化的 Feed / Entry 数据与类型化错误。

| 表 / 实体 | 核心字段与约束 |
| --- | --- |
| users | 第一版预置一个用户，无注册；后续可扩展 |
| api_tokens | owner_id、令牌摘要、创建 / 撤销时间；每台客户端可单独配置令牌 |
| groups | owner_id、parent_id、name；同父级名称唯一，禁止树循环 |
| feeds | feed_url、title、site_url、采集方式、ETag、Last-Modified、最近采集结果；规范化地址唯一 |
| subscriptions | owner_id、feed_id、group_id、display_title、paused、next_refresh_at；用户与源组合唯一 |
| articles | feed_id、dedupe_key、title、url、published_at、first_seen_at、摘要、净化正文；源与去重键组合唯一 |
| article_states | owner_id、article_id、is_read、is_starred、updated_at；用户与文章组合唯一 |
| jobs | owner_id、type、status、触发来源、进度、错误、起止时间 |
| job_items | job_id、订阅 / 导入条目、关联采集任务、执行结果；驱动逐项进度 |
| feed_tasks | feed_id、状态、租约、重试次数、下次尝试时间；每个源最多一个活动采集任务 |
| settings | owner_id、刷新时间、时区、启用状态 |

订阅与源分离：用户重命名、分组、暂停属于订阅；文章和源元信息属于源。即使第一版只有一个用户，也不把阅读状态放到公共文章表。

退订只删除用户订阅，不立刻删除文章。收藏文章仍可通过收藏列表读取；未收藏文章仅在仍订阅对应源时可见。阅读状态保留；第一版不自动清理文章，后续另行制定保留策略。暂停只停定时更新，允许手动刷新。

## 5. 导入与更新流程

### OPML 导入

1. API 限制文件大小为 5 MiB，以禁用 DTD / 外部实体的 XML 解析器校验 OPML 结构；超限返回 413，结构错误返回 422。
2. 最多接受 1,000 个订阅条目、10 层分组；空清单返回 422。将已校验的待导入内容与任务一起持久化，返回 202。
3. Worker 按规范化 URL 合并订阅。仅规范化主机大小写、默认端口与 fragment；保留路径大小写、查询参数及参数顺序，不擅自合并 http / https。
4. 保留分组层级。同一源出现于多个分组时采用文件中的首次位置，后续记为重复；已存在的订阅保留用户当前名称和分组。重名分组按完整路径合并。
5. 无效的单条 URL 跳过并记录原因。有效订阅与分组、统计在一个事务中提交；事务失败不留下半次导入。
6. 导入不触发采集；`refresh_job_id` 返回 null，新增订阅等待下一统一采集时段。

### 定时 / 手动刷新

1. 所有未暂停订阅统一在 Asia/Shanghai 每日 03:00、15:00 调度，与服务器 TZ、用户设置和单订阅 next_refresh_at 无关。旧设置字段保留兼容读写，但不控制调度；next_refresh_at 对外仅展示下一全局时段。未启用的浏览器 Worker 对应源继续跳过。
2. Worker 用 PostgreSQL 事务级 advisory lock 串行调度；持久化 collection_schedule 游标和所有用户的任务同事务提交。首次启动及停机恢复只补最近一次时段，不回放所有遗漏；重启和并发 Worker 不重复该时段，游标不参与历史任务清理。采集网络重试/冷却与排队执行可晚于时段，不是周期轮询。
3. 手动刷新仅供管理员令牌/CLI 使用，默认及现有客户端令牌均无权限。新增订阅、导入、GET 和认证不触发采集；Apple 客户端启动、登录、界面刷新只读已保存数据，不调用手动刷新。管理员刷新按请求时订阅集合建子项。
4. 相同源已有排队、运行或等待重试的采集任务时，新父任务关联该任务；通过数据库约束避免两个并发采集。
5. 领取任务使用短事务与 `FOR UPDATE SKIP LOCKED`；网络请求在事务外执行。使用可续租的超时租约与执行代次，过期任务可重领；旧执行者不得覆盖新代次结果。
6. 优先条件请求；304 表示源无变化，正常记为成功。200 时解析源，文章 upsert、缓存验证器和任务成功结果在事务中提交；解析失败不推进缓存验证器。
7. 去重键优先使用 RSS GUID / Atom ID，其次条目 URL，最后使用标题、作者和条目原始时间的稳定哈希。缺失稳定标识时不能保证绝不重复；保留首次入库时间，已读和收藏不被源更新重置。
8. 网络超时、429、部分 5xx 最多尝试 3 次，指数退避并遵守合理上限内的 Retry-After；其余失败记录为不可重试。重复手动点击不绕过源冷却时间。
9. HTTP 总并发上限 5、同一订阅源主机并发 1；连接超时 10 秒、单次网络请求总期限 30 秒、解压后响应上限 10 MiB、最多 5 次重定向。第一版仅接受目标端口 80 / 443。并发与响应上限目前固定，轮询间隔和租约长度可通过环境配置。
10. 只有所有子项终止才汇总父任务；无新文章也是成功。任务重放和进程重启不会重复插入同一文章。

每日两个时段采集可能漏掉源已经移除的条目，不承诺补齐历史文章。

## 6. 浏览器适配边界

管理员已可用 `myrss feed-mode` 为共享源设置 `browser` 模式和公开页面目标；切换使旧代次任务失效并清除 HTTP 条件请求缓存，保留文章及用户状态。第二阶段提供默认关闭的 Pi + DeepSeek 本地原型，不接入采集调度。HTTP 失败不会默认启动浏览器。浏览器并发初始为 1，使用单独期限和进程控制。

适配器应将错误区分为登录过期、验证码、页面结构变化、超时、不可访问；人工处理状态通过任务接口显示。不得把用户上传 URL 拼入 shell 命令执行。

动态站点可由 Pi + DeepSeek 决策，通过受限 OpenCLI 工具执行。消息格式、读取边界、图文内容块和媒体元数据见 [Agent 契约](agent-contract.md)。默认关闭的宿主 browser-worker 已接入现有刷新任务、日程和文章存储；[接入与部署验收](browser-worker-integration.md) 区分实现、真实站点审计及尚待审核的生产部署。观察/候选持久化恢复仍未实现。

### 第 2 阶段：本地执行原型（默认关闭）

入口 myrss browser-run --target-url URL 默认 dry-run；必须显式 --live 才尝试运行，不读写数据库、不改变订阅、不新增 Compose 服务，也不自动启动宿主机 Worker。现有 browser_worker_unavailable 行为保留。运行环境是宿主机 cherry-lite-ts 上 TigerVNC :10 的用户 Chrome Default profile，沿用浏览器登录状态；不是容器、隔离 profile 或独立网络命名空间。DeepSeek 凭据由 Pi 已有配置读取，不进入参数、BrowserTask、日志或仓库。

执行链为 Python runner → Pi 1.4.0 RPC → 仓库固定可信扩展 → 私有 Unix socket → Python 网关 → 固定 OpenCLI argv。runner 唯一持有 Pi JSONL 控制通道；扩展仅能传递 7 个固定工具，不能执行 shell。默认 bash/read/write/edit、MCP、扩展自动发现、skills、context files 和 prompt templates 全部禁用。精确工具清单和说明生成到现有 BrowserTask.tool_instructions，消息 v1.0 与两个 Schema 不变。

工具只有 browser.open_target、browser.read_page、browser.wait、browser.scroll、browser.network、browser.validate_result、browser.submit_result。模型不能传 URL、shell、JS、路径、请求头、selector 或子命令。网关读取使用固定常量表达式（可见正文、链接、图片 currentSrc/尺寸、Performance 资源 URL 元数据），模型无 OpenCLI eval 权限；不读 Cookie、storage、脚本状态、表单值、认证头或网络响应正文。返回按字段选择、再移除敏感字段/参数与明显凭据文本，单次返回最多 64 KiB；这不是任意页面中全部隐秘信息的自动识别保证。页面内容始终为不可信数据。

只允许 Agent 自己新建的后台标签页，不能绑定、列出、读取或操作用户其他标签页；成功、失败、超时都必须清理自己的标签页。只读，不登录、发帖、评论、点赞、关注、私信、上传、填写表单或修改设置；登录/验证码必须由用户在虚拟桌面处理，结果报告 requires_login / requires_attention。每个宿主用户共享文件锁，全局并发 1；每个运行只有一个 owned tab。锁不协调其他程序直接使用 Chrome，同一 Unix 用户不是恶意本地进程的隔离边界。

管理员白名单 MYRSS_BROWSER_TARGET_HOSTS 默认 www.zhihu.com、zhihu.com、space.bilibili.com、www.bilibili.com。feed-mode 写入目标和运行入口都检查主机；运行继续检查同源（scheme/host/port）与现有公网 DNS 规则，拒绝 loopback、私网、link-local、元数据地址，不使用 RSSHub 私网例外。开发命令的 URL 是管理员对 feed-mode 目标的手动等价指定，不从模型或网页取得；因为不访问数据库，本原型不验证它与某条 Feed 记录相等。

预算在每次工具调用前原子扣减：动作数、滚动数、最多 3 次校验，使用同一 monotonic 绝对期限。候选 JSON、流式文本、RPC 记录、IPC 输入与工具返回均有字节上限；超限先发 abort，再 TERM/KILL 整个 Pi 进程组，OpenCLI 子进程组同样受期限约束。标签页清理有独立最多 10 秒期限，不因任务预算耗尽跳过；无法确认清理时报告 cleanup_failed。

证据由 runner 分配 ID，仅保留过滤 URL、动作、规范化值的 SHA-256 与字节数。CandidateReview.append_observations 需要 runner 的对象能力，追加观察撤销旧批准但不重置 3 次配额。成功校验保存原始候选 bytes/摘要，并返回本轮随机 candidate_ref；browser_submit_result 仅接收该句柄，由受信 submit 将保存的同一 bytes 交给 accept 比较 SHA-256 并独立复验。每次校验都替换句柄，失败或新增观察撤销旧批准；跨任务、伪造、过期和重复提交拒绝。提交消耗动作，成功后所有工具关闭；最终助手文字只作生命周期/字节预算检查，不作为结果，没有显式提交即失败。仍等待 agent_settled 并复查顶层 URL/DNS、绝对期限及清理，失败不交付暂存结果。校验只验证协议和证据引用，不证明正文忠实；运行器另将结果与引用的有界过滤观察做URL/标题/文本/图片对应检查，不匹配在同一3次预算内反馈，仍不等于一般真实性保证。宿主worker可按开关入库，观察/候选尚无持久化恢复，不下载媒体。

### 已核实的安装版本限制（live 阻断）

静态读取 OpenCLI 2.0.2 和扩展 1.0.26 源码，无需连接 Chrome：扩展 CDP_ALLOWLIST 没有 Fetch.enable、Fetch.continueRequest、Fetch.failRequest，也没有 Fetch.requestPaused 转发。因此无法实现所有导航/iframe/XHR/fetch/图片/重定向的事前公网过滤。原型只在显式导航前和观察前后检查顶层 URL/DNS；跨站/private 跳转发现后丢弃观察并返回 navigation_blocked，但浏览器可能已发出请求；看不到瞬时跨站后返回原站的中间链路，也不能固定 Chrome DNS，仍有 DNS rebinding、子资源 SSRF 与重定向竞态风险。不得称为完整请求拦截。

首次 browser tab new / browser open 会复用既有 OpenCLI group 页面，无法原生保证 fresh-only。协调者明确批准收窄例外：只允许复用 OpenCLI 组中的空白占位页，并逐次检查后放行。网关只查询 title=OpenCLI Browser、color=orange 的组（不查询其他组的标签），必须恰好一个组、组内恰好一个 about:blank/chrome://newtab 空白页；组内存在非空白页立即 browser_unavailable，issue 仅为“OpenCLI 窗口中存在非空白页，需要人工清理”。归属不明、多个组/页均 fail closed。

随后只执行不带 URL 的 browser tab new，交叉核对该 session 唯一 page 与同一组唯一空白 native tab，确认后才导航。内部元数据（标题/URL/native ID）不进入模型、工具返回、普通日志或结果。每次读取/滚动/网络观察前重新确认同一组/同一 tab/session。该边界仍有人工并发修改 Chrome 的竞态，不是浏览器内部事务；用户不应在任务运行时操作 OpenCLI 组。

browser open 自动启用含 requestHeaders/响应预览的 capture，因此绝不调用；导航使用受信固定表达式 location.replace 的定时调用，URL 只由 runner 的管理员目标 JSON 编码填入，模型不能提供 JS/URL。native tabs.update 因 managed_resource_conflict 不适用。只读 DOM 和 Performance 元数据，不调用 browser network。browser close 默认保留空白占位页，必须 OPENCLI_CLOSE_OWNED_TAB=1 才真正移除 owned 标签页。分配超时后只在验证仍为同一空白 lease 时清理；若创建返回非空白或归属变化，不导航/不读取/不关闭无法证明归属的页，报告 cleanup_failed 需人工处理。

当前宿主 Chrome Default profile 在 OpenCLI 配置中明确别名为 chrome（context gn4dp79k），固定 --profile chrome，不能把字符串 default 当 Chrome Default profile。未修改该配置。开始前需要现有 OpenCLI 组中只有一个空白占位页；没有合格组不自动创建/整理用户窗口。真实试运行仍需协调者转交用户明确批准。未来应补充原生 fresh-only、精确所有权与 Fetch 接口，避免上述保守元数据推断。

## 7. 必要的安全与运维约束

- 所有用户数据接口认证并检查 owner_id。第一版使用管理员离线生成的高熵 Bearer Token，数据库只存摘要；令牌管理命令在实现阶段提供。
- 公网入口使用 HTTPS；优先让网页客户端与 API 同源。跨域部署时仅允许配置的 Origin。
- 订阅地址是用户输入：只允许 HTTP / HTTPS、禁止 URL 内嵌账号密码。普通 HTTP 源与浏览器目标 URL 不允许访问回环、私网、链路本地和云元数据地址。只对运维配置的 RSSHub 精确实例、公开别名主机和明确路由白名单放宽私网连接；连接地址由受信实例 DNS 解析后固定，绝不让通用客户端重新解析。重定向不能继承例外，同实例仍须匹配白名单，外部目标重新校验公网地址。浏览器运行时后续还要限制子资源请求。
- 不执行源 HTML 的脚本；存储并提供经过白名单净化的正文，移除脚本、事件、危险 URL、iframe 等。第一版不提供任意 URL 代理。
- 日志隐藏 Token、Cookie 和源 URL 中的敏感查询信息；记录 request_id、job_id、feed_id、耗时和错误类别。
- `/health/live` 检查进程，`/health/ready` 检查数据库与迁移状态；内部监控记录 Worker 心跳，发现积压或 Worker 离线。不能把 API 存活当作采集正常。
- PostgreSQL 提供备份脚本，定期执行需部署时配置；更新前执行迁移。任务详情保留 30 天，供客户端追踪，过期查询返回 404；Worker 每小时清理过期终态任务。

## 8. 实现与验收顺序

1. API / Worker 骨架、数据库迁移、Token 认证、健康检查。
2. OPML 导入 → 任务 → HTTP 采集 → 文章查询闭环。
3. 分组、阅读状态、分页与定时刷新。
4. 进程重启恢复、并发去重、部分失败与权限隔离验证。
5. 验证现有 Chrome / OpenCLI 环境，选择少量站点接入。

核心验收：重复导入不增加重复订阅，重复刷新不产生重复文章，重启后任务可恢复，单源失败不影响其他源，客户端离线仍可按时刷新，多端能读取同一份阅读状态。

## 9. 参考资料

- [FastAPI 官方文档](https://fastapi.tiangolo.com/)
- [PostgreSQL SELECT / SKIP LOCKED](https://www.postgresql.org/docs/current/sql-select.html)：用于任务领取；不用于普通文章列表查询。
- [HTTPX 官方文档](https://www.python-httpx.org/)
- [SQLAlchemy 文档](https://docs.sqlalchemy.org/)
- [OPML 规范入口](https://opml.org/spec2.opml)


DeepSeek API 的 function name 只接受字母、数字、下划线和连字符（官方 create-chat-completion 文档）。因此 Pi 精确白名单为 browser_open_target、browser_read_page、browser_wait、browser_scroll、browser_network、browser_validate_result、browser_submit_result；可信扩展映射回 browser.open_target 等逻辑名，tool_instructions 同时说明映射，BrowserTask/BrowserResult v1.0 无字段变动。依据：https://api-docs.deepseek.com/api/create-chat-completion/ 的 tools.function.name。已安装 Pi 的 openai-completions.js 原样传 tool.name，无自动转换，不能直接使用带点名字。
