# 浏览器第 2 阶段执行报告

日期：2026-11-02。工作目录仅为 /home/yuweijie/projects/myrss-rsshub，分支 feature/server-rsshub-browser-worker，起点 1c2fd8d。未部署、未修改主检出、未迁移运行库、未修改真实订阅、未更改 Chrome/profile/扩展/daemon/网络配置、未操作 clients/apple。

## 实现与状态

- 代码提交：2b579e18c81f8d47e0aaccb533fdb9ff09cb0b1d — opt-in Pi RPC runner、固定可信扩展、私有 Unix IPC、固定 argv OpenCLI 网关、原子预算、进程组终止、候选门与离线测试。
- 文档提交 SHA 见该报告所在提交（说明：运行边界、版本能力、阻断与第 3 阶段清单）；推送结果由 worker_done 单独列出。
- 本地开发命令默认 dry-run，不访问数据库，也不改变第 1 阶段 browser_worker_unavailable。BrowserTask/BrowserResult 模型及两个消息 Schema 无改动；agent-contract.md 只替换 Cookie 留存实现说明。
- **没有完成可用的真实 Chrome 执行原型**：安装版本不能保证只碰 Agent 新标签页，因此真实 backend prepare() 固定 fail closed，退出码 1，状态 failed、0 条目、issue browser_unavailable，未打开标签、未启动 Pi/调用 DeepSeek。没有绕过配置。真实试运行待协调者确认及底层能力补齐；不能把 fake 测试通过当成真实浏览器已验收。

## 验证结果

- .venv/bin/pytest -q：151 passed，1 warning（既有 Starlette TestClient/httpx 弃用警告），20.33s。
- 原有 95 项继续通过；新增 56 项，其中 subprocess fixture 不访问网站/Chrome/DeepSeek。旧 browser 模式测试目标换成默认许可 www.zhihu.com，保留原测试断言。
- .venv/bin/ruff check myrss tests migrations：All checks passed。
- .venv/bin/alembic check：No new upgrade operations detected。执行前单独断言功能 worktree .env 数据库名称以 _test 结尾；未显示连接信息。
- 固定扩展用已安装 Pi 的 loadExtensions() 在 /tmp 离线装载：errors=[]，精确注册 6 个工具；没有发 prompt 或连接 Chrome。
- 实际 .venv/bin/myrss browser-run --dry-run --target-url https://www.zhihu.com/people/deepseek-75/activities 输出 dry_run=true / live_required=true，并明确 live_backend=blocked_fresh_tab_guarantee_unavailable。
- 离线涵盖 bash/read/write/edit/eval/cookies/cdp 拒绝、shell/JS/URL/path/headers 参数拒绝、网页注入不增加权限、动作/滚动/3 次校验/候选与流字节/工具字节/绝对期限、卡住 stdin、TERM/KILL 进程组与 abort 收据、初始白名单/同源跳转/私网 DNS/metadata URL 拒绝、跳过校验/改字节/补证据撤销批准、受信 capability 追加且不重置次数、脱敏/敏感候选拒绝、成功/失败/超时 cleanup、登录/验证码状态、全局并发锁。

## 实际 Pi 参数与核实依据

pi --version = 1.4.0，opencli --version = 2.0.2。参数已逐一与本机 pi --help 核实，所要求名字均支持，无需重命名；另加 --no-themes、--no-approve 和固定 --system-prompt 以避免仓库资源与通用 coding 指令。

    /home/yuweijie/.local/bin/pi --mode rpc --no-session --offline \
      --provider deepseek --model deepseek-v4-pro \
      --no-builtin-tools --no-extensions --no-mcp --no-skills \
      --no-context-files --no-prompt-templates --no-themes --no-approve \
      --system-prompt <仓库固定只读指令字符串> \
      -e /home/yuweijie/projects/myrss-rsshub/myrss/browser_runtime/pi-extension.ts \
      --tools browser.open_target,browser.read_page,browser.wait,browser.scroll,browser.network,browser.validate_result

这里是 argv 展示，实际 Python subprocess(shell=False)，不存在 shell 解析或凭据参数。启动 cwd 是临时空目录。DeepSeek 凭据仍由 Pi 原配置读取，未读取/复制/输出凭据文件内容。--offline 禁用启动网络，不意味着模型请求离线；RPC set_auto_retry=false、set_auto_compaction=false，最终等 agent_settled，从 message_end assistant text 拼回 UTF-8 bytes，不 parse/reserialize 最终候选。

本机参考路径（只读取软件文档/扩展代码，未读 Cookie/登录存储）：

- /home/yuweijie/.local/lib/node_modules/@earendil-works/pi-coding-agent/docs/rpc.md：JSONL framing、agent_settled、stdin 控制。
- 同目录 rpc-commands.md、json.md、extensions.md、examples/extensions/hello.ts：prompt/abort/自动重试设置、message_end、registerTool、扩展加载。
- /home/yuweijie/.local/lib/node_modules/@jackwener/opencli/dist/src/commands/browser.js：固定 command 的参数和自动网络 capture。
- 同包 browser/page.js：OPENCLI_CLOSE_OWNED_TAB 真正清理及 --tab/tabs 行为。
- /home/yuweijie/.config/google-chrome/Default/Extensions/ildkmabpimmkaediidaifkhjpohdnifk/1.0.26_0/dist/background.js：静态核对 CDP_ALLOWLIST、createOwnedTabLeaseUnlocked、findReusableOwnedContainerTab、handleTabs、handleCloseWindow。

## 请求拦截与标签页限制

请求拦截**不可行**：扩展 debugger 虽存在，但 CDP_ALLOWLIST（约 2386 行）不含 Fetch.enable / Fetch.continueRequest / Fetch.failRequest，且无 Fetch.requestPaused 转发。未连接 daemon 做探测，静态代码足以证明调用会拒绝。本原型采用顶层导航前后白名单/同源/公网 DNS 检查，跨站/私网发现后返回 navigation_blocked，不交付观察数据；无法保证在请求发生前拦下中间重定向、iframe、XHR/fetch、图片等子资源，无法固定 Chrome DNS，仍有 SSRF/rebinding/导航竞态风险。网络观察仅固定 Performance 元数据，避免 browser network 的请求头/正文预览及缓存。

额外阻断：首次 tab new/open 的 createOwnedTabLeaseUnlocked（约 1641 行）会复用 OpenCLI group 旧页，--tab 检查会列出窗口内标签页，不满足“只碰 Agent 自己新开的标签页”。browser open 还自动启动网络 header/body capture，不能采用；代码固定使用 tab new（真实仍禁用）。browser close 默认留下空白占位页，必须 OPENCLI_CLOSE_OWNED_TAB=1，当前扩展确有 close-owned-tab 分支真正 chrome.tabs.remove；离线假进程核对该环境参数与每条成功/失败/超时清理。

不修改用户 Chrome 扩展/启动参数/profile、OpenCLI daemon、Mihomo、Cloudflare 或系统服务以规避限制。建议后续经用户单独批准提供 fresh-only 创建/精确所有权接口，且不枚举/复用旧页；在该标签安装 Fetch requestPaused 事件与 fail/continue，并逐跳 DNS/public 检查。必须处理 OOPIF/service-worker、重定向和实际连接地址一致性，而不是仅判断 URL 文本。

## 第 3 阶段待办

1. 补齐 fresh-only 单标签所有权接口；再次审计后台焦点、崩溃/未知结果清理和不触碰其他页；不允许删 prepare() 门作为替代。
2. 经用户批准升级/提供可用的 tab-scoped Fetch 暂停事件、逐请求/重定向 SSRF 控制，明确 DNS rebinding/实际连接地址策略；不私改当前用户环境。
3. 提交推送与离线全绿后，通过协调者 ask 获得明确批准，才执行一个知乎目标的真实 Chrome + DeepSeek 试运行；报告状态、条目数、issues、校验、登录/CAPTCHA 和 cleanup。
4. 证据 manifest、候选原始 bytes/digest、校验次数/批准回执持久化；进程重启恢复，不能重置 3 次校验预算；崩溃后标签回收。
5. 可信 feed.browser_target_url 绑定、调度/租约/代次 fencing、账号和全局并发协调、资源限制与监控；另行审批启用，不影响第 1 阶段发布。
6. 正文与 DOM/网络对账、HTML 净化/去重/幂等入库、登录/验证码人工流程、图片 signed/session_required 策略、媒体持久化/代理权限；证据引用存在不等于内容真实。
7. 评估更强进程权限隔离/凭据最小化、同 UID 本地攻击者、页面伪造敏感信息与脱敏覆盖、软件版本变化审计；不宣称 Python/提示词是 OS sandbox。
