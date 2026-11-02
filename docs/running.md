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

`feeds.collection_mode` 是共享源属性，默认 `rss`；`browser` 模式将公开页面 URL 保存在 `browser_target_url`，供后续浏览器 Worker 使用。本阶段尚未运行浏览器 Worker：手动刷新会在子项报告 `browser_worker_unavailable`，定时刷新跳过这些源；HTTP 失败不会自动切换模式。管理员在服务器终端执行（不要在本阶段对生产数据运行）：

```bash
myrss feed-mode <feed_id|feed_url> --mode browser --target-url https://example.com/public-page
myrss feed-mode <feed_id|feed_url> --mode rss
```

CLI 校验浏览器目标为公网 HTTP(S) 地址，切换时使排队或运行中的旧任务失效、清除 ETag / Last-Modified 与冷却状态，保留文章、阅读与收藏状态。共享 Feed 的切换会影响所有订阅它的用户。模式字段不在公开 HTTP 接口中新增；对外 `feed_url`、Feed ID 与订阅 ID 保持原样。

## 自动化验证

```bash
.venv/bin/pytest -q
.venv/bin/ruff check myrss tests migrations
.venv/bin/alembic check
```

依赖版本固定在 `requirements.lock`，包含开发验证工具。测试使用独立的 `myrss_test` 数据库并在每个用例前清空该测试库中的业务表，不清空运行库。可用 `MYRSS_TEST_DATABASE_URL` 指定专用数据库，但库名必须以 `_test` 结尾。

当前检查覆盖健康状态、OpenAPI、认证与撤销、Worker 心跳、OPML 导入与去重、分组、任务复用、定时调度、夏令时、RSS / Atom 解析、正文净化、增量更新、条件请求、重试、部分失败、租约恢复与过期结果隔离、文章分页、阅读状态和用户权限。

采集测试在网络边界注入可控响应，不依赖外部网站可用性，也不会为测试关闭生产内网访问限制。

在功能 worktree 中验证时，`.env` 的 `MYRSS_DATABASE_URL` 也应指向 `myrss_test`，以便单独执行的 `alembic check` 使用测试库；只在测试库执行迁移升级、降级与往返测试，不对运行库执行验证迁移。不要将包含连接信息的 `.env` 提交到 Git。

浏览器 Agent 的输出协议可以独立于模型和浏览器验证：

```bash
.venv/bin/python -m myrss.agent_validation --task examples/browser-agent-task.json --observations examples/browser-agent-observations.json --result examples/browser-agent-result.json
```

`valid=false` 时根据报告修正候选再运行；实际 Pi 工具调用尚未接入。示例 observations 是开发样本，生产应由执行网关写入可信观察记录，不能让 Agent 自己编写。详见 [Agent 契约](agent-contract.md)。

## 手动验收闭环

1. 打开 `/docs` 并认证；通过 `POST /api/v1/imports/opml` 上传 `examples/subscriptions.opml`。
2. 将返回的 ID 填入 `GET /api/v1/jobs/{job_id}`，等待导入完成。
3. 使用导入结果中的 `refresh_job_id` 查询首次采集，查看各子项结果。
4. 通过 `GET /api/v1/subscriptions` 和 `GET /api/v1/articles` 查看订阅与文章。
5. 选择文章 ID，获取详情，修改已读和收藏，再查询验证状态。
6. 发起 `POST /api/v1/refresh-jobs`，正文为 `{}`；没有新内容时新增数为零也是正常成功。
7. 再次上传同一 OPML，确认没有重复订阅；暂停一个源后，确认全部手动刷新会跳过它，指定 ID 仍可刷新。

也可用脚本检查运行中的 API 与 Worker。将令牌单独存入仅自己可读的文件后运行：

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
