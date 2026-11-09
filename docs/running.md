> 当前浏览器执行引擎升级见 [Codex browser upgrade](codex-browser-upgrade.md)。下文 Pi/DeepSeek 段落保留历史验收背景，当前采集仅使用 Codex app-server + gpt-6.1-sol。

# 运行与验证

## 本地开发

需要 Python 3.12+、Docker 与 Docker Compose。以下命令在项目根目录执行。

```bash
python3 -m venv .venv
.venv/bin/pip install -r requirements.lock
.venv/bin/pip install --no-deps -e .
cp .env.example .env
```

编辑 `.env`，将两处密码改为相同的随机 URL-safe 密码（可用 `python3 -c 'import secrets; print(secrets.token_urlsafe(24))'` 生成）。不要覆盖已经存在的 `.env`。数据库端口为本机 55432，不影响现有的 5432 服务。

```bash
docker compose up -d db
.venv/bin/alembic upgrade head
.venv/bin/myrss token-create --name development
.venv/bin/uvicorn myrss.api:app --host 127.0.0.1 --port 8000 --no-access-log
```

令牌仅在创建时显示一次，复制到安全位置。另开终端执行 `.venv/bin/myrss worker`。

本地 Worker 若需使用受信 RSSHub，在其环境中设置 `MYRSS_TRUSTED_RSSHUB_URL=http://rsshub:1200`（或本地可达的专用实例地址）；未设置时仅走现有公网采集。不要把私网 RSSHub 地址直接写入订阅 URL。

访问 `http://127.0.0.1:8000/docs`，点击 Authorize 填入令牌。远程使用时可通过 SSH 隧道转发本地端口，不必先开放公网 API 端口：

```bash
ssh -L 8000:127.0.0.1:8000 your-user@your-server
```

该命令在你自己的 Mac 上运行。之后在 Mac 浏览器打开相同本地地址。

`myrss token-list` 显示令牌 ID 与状态，`myrss token-revoke <id>` 撤销令牌。两者通过服务端管理终端执行。

## 容器运行

```bash
docker compose up -d --build
docker compose run --rm api myrss token-create --name development
docker compose logs --tail 100 api worker
```

迁移服务完成后 API 与 Worker 才启动。容器默认只把 API 绑定本机 8000，正式公网接入需由现有反向代理配置域名与 TLS。不要执行 `docker compose down -v`，除非明确要销毁数据库。

### 私有 RSSHub 与采集模式

Compose 中的 `rsshub` 使用官方无 Chromium 镜像，固定为 `ghcr.io/diygod/rsshub:2026-11-01@sha256:2704bc6925532260daebc438fda55315688c9de6fb34dd791e6855871c06f324`。它只连接项目的 `rsshub_backend` 桥接网络，不发布端口，也没有 Cloudflare 路由、Cookie、账号、代理或凭据挂载。该网络保留向外访问能力，供 RSSHub 获取公开站点内容；Worker 同时连接数据库所在的默认网络和 RSSHub 网络，API 与数据库维持原有网络配置。不得把 `rsshub` 添加到反向代理或 `ports`。资源上限为 512 MiB、1 CPU、128 PIDs；内存缓存最多 256 条，路由缓存 600 秒，内容缓存 3600 秒。

宿主机上的进程可以通过桥接 IP 访问 RSSHub，外部机器不能通过服务器地址访问未发布的 1200 端口。隔离边界依赖 Docker 的默认桥接转发策略；部署前应核实没有为容器网段开放直接路由或绕过 Docker 的防火墙规则。RSSHub 不保存任何凭据或 Cookie。不要设置 `internal: true`，否则 RSSHub 无法从公开站点获取内容。

Worker 的 `MYRSS_TRUSTED_RSSHUB_ID` 标识实例；`MYRSS_TRUSTED_RSSHUB_URL` 必须是精确的 scheme、主机和端口（默认 `http://rsshub:1200`）；`MYRSS_TRUSTED_RSSHUB_ALIAS_HOST` 默认为 `rsshub.app`；`MYRSS_TRUSTED_RSSHUB_ROUTE_PREFIXES` 是 JSON 数组，默认 `["/zhihu","/bilibili","/github"]`。只有公开别名主机、默认 URL 端口和白名单路径同时匹配时才连接内部实例，路径编码与 `/rsshub/transform` 不享受例外。其他 URL 继续走公网 DNS 和 80/443 端口检查。重定向逐跳检查，同实例保留白名单约束，离开实例后重新执行公网校验。

`feeds.collection_mode` 是共享源属性，默认 `rss`；`browser` 模式将公开页面 URL 保存在 `browser_target_url`，供后续浏览器 Worker 使用。默认尚未启用宿主浏览器 Worker：手动刷新会在子项报告 `browser_worker_unavailable`，定时刷新跳过这些源；HTTP 失败不会自动切换模式。管理员在服务器终端执行（不要在本阶段对生产数据运行）：

```bash
myrss feed-mode <feed_id|feed_url> --mode browser --target-url https://www.zhihu.com/people/deepseek-75/activities
myrss feed-mode <feed_id|feed_url> --mode rss
```

CLI 校验浏览器目标为白名单内的公网 HTTP(S) 地址，切换时使排队或运行中的旧任务失效、清除 ETag / Last-Modified 与冷却状态，保留文章、阅读与收藏状态。共享 Feed 的切换会影响所有订阅它的用户。模式字段不在公开 HTTP 接口中新增；对外 `feed_url`、Feed ID 与订阅 ID 保持原样。

## 自动化验证

```bash
.venv/bin/pytest -q
.venv/bin/ruff check myrss tests migrations
.venv/bin/alembic check
```

依赖版本及其下载哈希固定在 `requirements.lock`，包含开发验证工具。修改 `pyproject.toml` 的依赖后，使用 `uv pip compile --generate-hashes --extra dev --python-version 3.12 --constraint requirements.lock --no-annotate --output-file requirements.lock pyproject.toml` 更新锁文件并保留现有版本；镜像构建会检查依赖关系并导入所有运行依赖。测试使用独立的 `myrss_test` 数据库并在每个用例前清空该测试库中的业务表，不清空运行库。可用 `MYRSS_TEST_DATABASE_URL` 指定专用数据库，但库名必须以 `_test` 结尾。

当前检查覆盖健康状态、OpenAPI、认证与撤销、Worker 心跳、OPML 导入与去重、分组、任务复用、定时调度、夏令时、RSS / Atom 解析、正文净化、增量更新、条件请求、重试、部分失败、租约恢复与过期结果隔离、文章分页、阅读状态和用户权限。

采集测试在网络边界注入可控响应，不依赖外部网站可用性，也不会为测试关闭生产内网访问限制。

在功能 worktree 中验证时，`.env` 的 `MYRSS_DATABASE_URL` 也应指向 `myrss_test`，以便单独执行的 `alembic check` 使用测试库；只在测试库执行迁移升级、降级与往返测试，不对运行库执行验证迁移。不要将包含连接信息的 `.env` 提交到 Git。

浏览器 Agent 的输出协议可以独立于模型和浏览器验证：

```bash
.venv/bin/python -m myrss.agent_validation --task examples/browser-agent-task.json --observations examples/browser-agent-observations.json --result examples/browser-agent-result.json
```

`valid=false` 时根据报告修正候选再运行；本地 Pi 原型见下文（live 先检查受信空白页归属）。示例 observations 是开发样本，生产应由执行网关写入可信观察记录，不能让 Agent 自己编写。详见 [Agent 契约](agent-contract.md)。

## 手动验收闭环

1. 打开 `/docs` 并认证；通过 `POST /api/v1/imports/opml` 上传 `examples/subscriptions.opml`。
2. 将返回的 ID 填入 `GET /api/v1/jobs/{job_id}`，等待导入完成。
3. 导入结果 `refresh_job_id` 为空；等待北京时间 03:00 / 15:00 自动采集，或使用专用管理员令牌手动创建刷新任务并查询结果。
4. 通过 `GET /api/v1/subscriptions` 和 `GET /api/v1/articles` 查看订阅与文章。
5. 选择文章 ID，获取详情，修改已读和收藏，再查询验证状态。
6. 仅管理员发起 `POST /api/v1/refresh-jobs`，正文为 `{}`；没有新内容时新增数为零也是正常成功。
7. 再次上传同一 OPML，确认没有重复订阅；暂停一个源后，确认全部手动刷新会跳过它，指定 ID 仍可刷新。

也可用脚本检查运行中的 API 与 Worker。此脚本会主动采集，仅供管理员使用；先在服务端用 `myrss token-create --admin --name smoke` 创建专用令牌，将其单独存入仅自己可读的文件后运行：

```bash
.venv/bin/python scripts/smoke.py --token-file data/development.token
```

脚本导入示例清单、等待后台采集、读取文章、修改并恢复一篇文章的已读状态，最后再次刷新。它会保留导入的示例订阅；令牌不会输出到日志或命令行参数中。

示例使用真实网站；返回条目数和可用性会随时间变化。第一版只读取源提供的正文，未接入 Chrome / OpenCLI 或额外全文提取。

## 运行状态与备份

```bash
docker compose exec api myrss status
./scripts/backup.sh
```

status 返回 Worker 心跳、是否在最近 60 秒内在线、排队与运行中的源任务数。备份以 PostgreSQL custom 格式保存到 `data/backups`，目录已被 Git 忽略。生产部署时应按需要为该脚本配置定时任务，将备份复制到其他设备，并验证恢复；仓库不自动修改服务器的 cron。

恢复时应先在独立空数据库验证，使用 `pg_restore`；不要直接覆盖运行库。数据库迁移、定时计划、阅读状态和令牌摘要都包含在备份中，`.env` 与客户端持有的令牌需另外安全保存。

跨域客户端可设置 `MYRSS_ALLOWED_ORIGINS='["https://your-client.example"]'`；原生 App 无需浏览器 CORS 配置。

## RSSHub 第 1 阶段上线草案（审核后另行执行）

本阶段实现、测试和推送代码，不执行下面的生产操作，也不切换现有五个订阅的模式。

1. 记录当前应用镜像、提交与 Compose 配置，运行备份脚本并在独立库验证恢复；另行安全保存 `.env`。
2. 停止旧 Worker，防止旧代码继续领取任务；构建已审核的应用镜像，使用该镜像执行 `alembic upgrade head`，确认迁移版本为 `b6ac904fb173`。
3. 用更新后的 Compose 启动轻量 RSSHub、API 和 Worker，核实 RSSHub 无端口映射；检查转发规则仍阻止局域网直连容器网段，不增加 Cloudflare 路由。
4. 检查健康状态、Worker 心跳、公开路由 RSS，以及普通源采集、手动刷新和已读 / 收藏读取；确认公开 URL、ID 和用户数据均保留。
5. 回滚时先停新 Worker，切回旧应用版本与 Compose 配置，移除 RSSHub 服务；如确需回滚表结构，用新镜像执行 `alembic downgrade 4fb0826bd568`，该操作只删除新增模式与目标字段，保留文章和阅读状态。先导出模式配置以便以后恢复。只有数据损坏才使用已验证备份恢复，并在恢复前停写、另存故障现场。


## 浏览器第 2 阶段开发入口（宿主机、默认关闭）

使用 cherry-lite-ts 宿主机 TigerVNC :10 中用户已登录的 Chrome Default profile 和 OpenCLI 扩展，不启动容器浏览器、不新建 profile、不修改 daemon。登录状态留在 Chrome；Pi 使用已有 DeepSeek 凭据，不输出或复制凭据。执行用户必须为管理员，这是本地命令，不是公开 API。

默认完全离线：不查询 DNS、不启动 Pi/OpenCLI、不碰 Chrome、不访问数据库：

    .venv/bin/myrss browser-run --target-url https://www.zhihu.com/people/deepseek-75/activities
    .venv/bin/myrss browser-run --dry-run --target-url https://www.zhihu.com/people/deepseek-75/activities

只有显式 --live 会尝试运行，且必须先得到用户对真实 Chrome + DeepSeek 试运行的明确同意。前置要求：Default profile 的 OpenCLI 别名 chrome 已连接，现有唯一 title=OpenCLI Browser、color=orange 组中仅有一个空白占位页。网关内部只按该组过滤查询，不查看组外标签；组内有非空白页、无组/多个组、多个页或归属不明即 browser_unavailable（退出码 1），需要用户人工清理 OpenCLI 组。不会自动整理或关闭其他页。

经协调者批准，只可复用上述空白页：先执行不带 URL 的 tab new，再确认返回 lease 和组内空白页一致，才由固定受信导航表达式打开管理员目标。所有 native 标签元数据留在网关内部，不进模型/日志/结果。browser open 会自动捕获请求头/正文，故不调用；模型仍无 eval/URL 权限。结束使用 OPENCLI_CLOSE_OWNED_TAB=1 真正关闭 verified owned tab。若 tab new 返回非空白/归属不明，则不导航/读取/关闭该页，报告 cleanup_failed 需人工处理；该 fail-closed 异常不是“确认已清理”。

管理员可用 MYRSS_BROWSER_TARGET_HOSTS 设置主机白名单 JSON 数组，默认值为 ["www.zhihu.com","zhihu.com","space.bilibili.com","www.bilibili.com"]；feed-mode 与 runner 都使用它。只接受管理员目标，模型无任意 URL、JS、shell、子命令、路径或请求头参数。登录/验证码由用户在虚拟桌面自行处理。

输出仅含校验报告和 BrowserResult 摘要：状态、条目数、issue code、execution_error、观察数、tab_closed 和 network_enforcement；不打印全文、请求头、Cookie、令牌、原始 RPC 或子进程 stderr。不写数据库或改订阅。所有工具计入动作数，滚动额外计滚动数，最多 3 次校验；追加证据不重置次数，成功校验返回 candidate_ref，必须调用 browser_submit_result 显式提交；运行器用保存的相同 bytes 通过 accept 复验，最终助手文字不作为结果。提交消耗动作，须预留一次动作预算；第3次成功校验仍可提交。校验失败、新校验或新增观察撤销旧引用，跨任务/伪造/过期/重复提交拒绝；提交后任何工具调用使整轮失败。仍等待 agent_settled，并检查期限、输出上限和顶层 URL/DNS。清理失败返回 cleanup_failed。

当前网络能力只有 top_level_pre_post_only：初始 URL/观察前后检查白名单、同源及公网 DNS，无法拦截子资源、DNS rebinding、中间重定向，这些请求在事后发现前可能已发生。扩展允许的 CDP 不含 Fetch 暂停/继续能力。详见 architecture.md 的已核实安装版本限制；不放宽限制、不改用户 Chrome/网络配置。

离线测试使用 tests/fixtures/browser/fake_pi.py 和 fake_opencli.py，不调用 DeepSeek、不访问网站、不碰 Chrome；覆盖越权、注入、预算、进程组终止、导航、校验和证据追加、脱敏与清理。业务测试只用专用 _test 数据库。第 3 阶段需原生 fresh-only 浏览器接口、逐请求拦截、批准后真实试运行、证据/候选/回执持久化与崩溃恢复、调度/租约、正文对账/净化/去重和媒体策略；部署第 1 阶段不会自动启用原型。


DeepSeek API 的 function name 只接受字母、数字、下划线和连字符（官方 create-chat-completion 文档）。因此 Pi 精确白名单为 browser_open_target、browser_read_page、browser_wait、browser_scroll、browser_network、browser_validate_result、browser_submit_result；可信扩展映射回 browser.open_target 等逻辑名，tool_instructions 同时说明映射，BrowserTask/BrowserResult v1.0 无字段变动。依据：https://api-docs.deepseek.com/api/create-chat-completion/ 的 tools.function.name。已安装 Pi 的 openai-completions.js 原样传 tool.name，无自动转换，不能直接使用带点名字。


## 可选宿主浏览器刷新集成

功能分支已提供默认关闭的 `myrss browser-worker`，通过 `MYRSS_BROWSER_WORKER_ENABLED` 接入现有刷新任务/日程、全局并发1、代次和租约、观察对应检查、净化/去重入库与现有文章API。生产尚未启用；具体审核、同版本宿主用户服务、启用和回滚见 [宿主浏览器 Worker 接入与验收](browser-worker-integration.md)。`MYRSS_BROWSER_CREATE_BLANK_GROUP` 是独立管理员开关，仅允许在受检组不存在时创建自己的空白组，已有非空白仍阻断。

## 使用 Claude Haiku 翻译（可选）

默认翻译走 DeepSeek。要让 Worker 容器改用 Claude Haiku，在部署目录的 `.env` 中设置：

```
COMPOSE_FILE=compose.yaml:compose.claude.yaml
MYRSS_CLAUDE_BINARY=/home/<user>/.local/share/myrss-claude/claude
MYRSS_CLAUDE_SETTINGS=/home/<user>/.config/myrss/claude/settings.json
```

`MYRSS_CLAUDE_BINARY` 是固定版本的 Claude Code 可执行文件；`MYRSS_CLAUDE_SETTINGS` 是只含 `env`（网关地址、令牌）的 settings.json，权限 0600、位于 Git 之外，容器内只读挂载为 managed-settings。Haiku 拒绝或返回非法 JSON 时按原有重试处理，不会发布拒绝文本。
