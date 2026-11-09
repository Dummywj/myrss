# 开发、验证与部署约定

本仓库的 Mac 客户端和服务器共同维护一个 Git 仓库。`main` 是同步与集成基线；每项功能在独立分支、独立检出中实现，测试后提交并正常推送。生产运行目录只使用经过审查的明确提交。

## 当前工作区

| 用途 | 主机与目录 | 分支或版本 | 使用方式 |
| --- | --- | --- | --- |
| Apple 客户端开发 | Mac：`/Users/cherrywj/Desktop/20-venture/myrss` | 每项任务的 `feat/apple-<topic>` 等分支 | 修改 `clients/apple/`，构建和真实 App 验收 |
| 服务端开发 | 服务器：`/home/yuweijie/projects/myrss-rsshub` | 每项任务的 `feat/server-<topic>` 等分支 | 采集、翻译、API 与 Worker |
| Git 同步基线 | 服务器：`/home/yuweijie/projects/myrss` | `main` | 获取与检查集成结果，不在此实现功能或部署 |
| 生产部署 | 服务器：`/home/yuweijie/projects/myrss-deploy` | detached HEAD，固定已审查 SHA | 仅部署与运行；更新前记录旧 SHA、备份和回滚步骤 |

Orca 应显示上述服务器功能与部署 worktree。新启动的服务端 Agent 必须直接定位 `myrss-rsshub` 的完整 worktree ID，避免把工作区显示为 `main`、实际却在其他目录编辑。当前已运行 Agent 的历史终端归属不代表代码所在分支。

## 分支和提交

开始工作先执行：

```sh
pwd
git branch --show-current
git rev-parse HEAD
git status --short --branch
```

`feat/apple-client` 与 `feature/server-rsshub-browser-worker` 已于 2026-11-09 合入 `main`（`c365d29`），生产也固定在 `main` 的提交上。新任务不再续用这两个分支：分支统一采用 `feat/<area>-<topic>`、`fix/<area>-<topic>` 或 `docs/<topic>`，从最新 `origin/main` 创建；通过 Orca 管理新 worktree。不要在另一个 Agent 正在使用的检出中切分支。

Apple 与服务器分别提交，公共 API 或契约变更先协调双方。提交描述说明具体行为变化；文档、测试和实现保持一致。提交前检查差异与暂存区，只加入本任务文件；避免 `git add .` 把其他 Agent 的未完成工作带入。推送使用普通 fast-forward，不强推共享分支。

完成后提供分支、提交 SHA、测试结果、实际验收证据及剩余问题，再进行集成审查。`main` 只接受经过审查的合并结果；当前并行任务无需通过直接修改或合并 `main` 才能构建、验收和部署固定提交。

## 验证

只运行与变更相关且有意义的检查，结果通过后不反复执行相同测试。编译成功不能代替运行时验收。

Apple 客户端：

```sh
swift test --package-path clients/apple
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-ios CODE_SIGNING_ALLOWED=NO build
```

涉及启动、布局和滚动时，用实际构建启动 App 并通过 Computer Use 验收。macOS 当前默认使用 `Application Support/MyRSS/credentials.json` 的私有文件存储；不自动读取或迁移旧钥匙串。必须将“无密码框”“已连接服务”“文章真实加载”分别用运行结果确认。

服务端：

```sh
.venv/bin/pytest -q
.venv/bin/ruff check myrss tests migrations
.venv/bin/alembic check
```

数据库测试和迁移检查使用专用测试库，不能清空生产库。HTTP API 或 Agent 契约变更同时验证对应快照和调用方。真实浏览器源验收要覆盖页面读取、候选校验和提交、数据库增量入库、刷新任务结果、HTTP 查询及客户端展示；单次浏览器原型成功不能等同完整功能交付。

## 中文排版修复

管理员可用 `myrss zh-typography-backfill --dry-run` 预览已有译文的确定性排版修复，
再用 `myrss zh-typography-backfill` 写入。命令输出 JSON：`scanned` 为扫描行数，
`changed` 为需修改行数，`updated` 为实际更新行数，三个译文字段名对应各字段的修改行数。
只更新有变化的 `title_zh`、`summary_zh`、`content_html_zh`，不调用模型，不改翻译指纹、
原文、阶段或发布时间。命令在一个事务中锁定扫描行；运行时须使用明确选定的数据库配置。
HTML 标签和属性、代码块、URL 保留原样；实体引用和块级标签之间不会跨边界推断标点。

## 部署与回滚

部署前完成代码审查、相关检查和具体部署计划，记录目标 SHA、当前生产 SHA、数据库迁移影响、备份位置及回滚命令。协调者根据用户现有授权完成审查和执行，不把例行实施转交用户。

生产命令只在 `myrss-deploy` 执行，保留现有 `myrss` Compose 项目名、配置与持久卷。固定目标 SHA 后再构建/启动，不能在 `main` 目录执行 `docker compose up`，也不能使用 `down -v`。浏览器宿主进程使用文档规定的同一版本和现有登录态，不能让旧、新采集进程并行处理相同队列。

发布后验证健康状态、Worker 心跳、普通 RSS、浏览器源刷新、去重及真实客户端读取。需要回滚时恢复记录的旧 SHA 和对应宿主服务；数据库恢复必须遵循已审查的迁移/备份方案，不能盲目覆盖运行库。

## Agent 权限和凭据

两台主机的 `~/.codex/config.toml` 顶层默认均为：

```toml
sandbox_mode = "danger-full-access"
approval_policy = "never"
```

修改配置后新启动 Codex 进程，并核实运行时权限；不要复用已启动会话来证明新默认已生效。保留其他配置，避免输出配置全文或密钥。

macOS 凭据文件所在目录为 `0700`，文件为 `0600`，属于当前用户并使用原子写入。服务端 Bearer 认证保持开启。密钥、`.env`、Chrome 登录资料和数据库备份不进入 Git 或编排消息。测试完成后清理本次创建且未使用的临时凭据，不改动用户原有有效令牌。
