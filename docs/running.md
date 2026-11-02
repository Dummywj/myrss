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

## 自动化验证

```bash
.venv/bin/pytest -q
.venv/bin/ruff check myrss tests migrations
.venv/bin/alembic check
```

依赖版本固定在 `requirements.lock`，包含开发验证工具。测试使用独立的 `myrss_test` 数据库并在每个用例前清空该测试库中的业务表，不清空运行库。可用 `MYRSS_TEST_DATABASE_URL` 指定专用数据库，但库名必须以 `_test` 结尾。

当前检查覆盖健康状态、OpenAPI、认证与撤销、Worker 心跳、OPML 导入与去重、分组、任务复用、定时调度、夏令时、RSS / Atom 解析、正文净化、增量更新、条件请求、重试、部分失败、租约恢复与过期结果隔离、文章分页、阅读状态和用户权限。

采集测试在网络边界注入可控响应，不依赖外部网站可用性，也不会为测试关闭生产内网访问限制。
