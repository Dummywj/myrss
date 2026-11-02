# 浏览器第 2 阶段执行报告

日期：2026-11-02。工作目录仅为 /home/yuweijie/projects/myrss-rsshub，分支 feature/server-rsshub-browser-worker，起点 1c2fd8d。未部署、未修改主检出、未迁移运行库、未修改真实订阅、未更改 Chrome/profile/扩展/daemon/网络配置、未操作 clients/apple。

## 实现与状态

- 代码提交：2b579e18c81f8d47e0aaccb533fdb9ff09cb0b1d — opt-in Pi RPC runner、固定可信扩展、私有 Unix IPC、固定 argv OpenCLI 网关、原子预算、进程组终止、候选门与离线测试。
- 文档提交 SHA 见该报告所在提交（说明：运行边界、版本能力、阻断与第 3 阶段清单）；推送结果由 worker_done 单独列出。
- 本地开发命令默认 dry-run，不访问数据库，也不改变第 1 阶段 browser_worker_unavailable。BrowserTask/BrowserResult 模型及两个消息 Schema 无改动；agent-contract.md 只替换 Cookie 留存实现说明。
- 初版因 fresh-only 能力阻断；提交推送后按要求通过 ask 协调者批准了“仅复用受检 OpenCLI 空白页，否则 fail closed”例外，已改为逐次验证。网关查询唯一 title=OpenCLI Browser/color=orange 组、仅按 groupId 读取该组元数据，必须唯一空白页；tab new 不带 URL，确认 lease/组/page 一致且空白后才固定导航。组外标签不查询、不操作；组内非空白报告仅中文人工清理提示。随后已获得用户对一次真实试运行的明确批准并执行，前置检查阻断；详见末尾真实试运行结果。


## 验证结果

- .venv/bin/pytest -q：156 passed，1 warning（既有 Starlette TestClient/httpx 弃用警告），35.53s（最终 wire 名修订后全量运行）。
- 原有 95 项继续通过；新增 61 项，其中 subprocess fixture 不访问网站/Chrome/DeepSeek。旧 browser 模式测试目标换成默认许可 www.zhihu.com，保留原测试断言。
- .venv/bin/ruff check myrss tests migrations：All checks passed。
- .venv/bin/alembic check：No new upgrade operations detected。执行前单独断言功能 worktree .env 数据库名称以 _test 结尾；未显示连接信息。
- 固定扩展用已安装 Pi 的 loadExtensions() 在 /tmp 离线装载：errors=[]，精确注册 6 个工具；没有发 prompt 或连接 Chrome。
- 实际 .venv/bin/myrss browser-run --dry-run --target-url https://www.zhihu.com/people/deepseek-75/activities 输出 dry_run=true / live_required=true，并明确 live_backend=requires_verified_single_opencli_blank_tab。
- 离线涵盖 bash/read/write/edit/eval/cookies/cdp 拒绝、shell/JS/URL/path/headers 参数拒绝、网页注入不增加权限、动作/滚动/3 次校验/候选与流字节/工具字节/绝对期限、卡住 stdin、TERM/KILL 进程组与 abort 收据、初始白名单/同源跳转/私网 DNS/metadata URL 拒绝、跳过校验/改字节/补证据撤销批准、受信 capability 追加且不重置次数、脱敏/敏感候选拒绝、成功/失败/超时 cleanup、登录/验证码状态、全局并发锁。

## 实际 Pi 参数与核实依据

pi --version = 1.4.0，opencli --version = 2.0.2。参数已逐一与本机 pi --help 核实，所要求名字均支持，无需重命名；另加 --no-themes、--no-approve 和固定 --system-prompt 以避免仓库资源与通用 coding 指令。

    /home/yuweijie/.local/bin/pi --mode rpc --no-session --offline \
      --provider deepseek --model deepseek-v4-pro \
      --no-builtin-tools --no-extensions --no-mcp --no-skills \
      --no-context-files --no-prompt-templates --no-themes --no-approve \
      --system-prompt <仓库固定只读指令字符串> \
      -e /home/yuweijie/projects/myrss-rsshub/myrss/browser_runtime/pi-extension.ts \
      --tools browser_open_target,browser_read_page,browser_wait,browser_scroll,browser_network,browser_validate_result

这里是 argv 展示，实际 Python subprocess(shell=False)，不存在 shell 解析或凭据参数。启动 cwd 是临时空目录。DeepSeek 凭据仍由 Pi 原配置读取，未读取/复制/输出凭据文件内容。--offline 禁用启动网络，不意味着模型请求离线；RPC set_auto_retry=false、set_auto_compaction=false，最终等 agent_settled，从 message_end assistant text 拼回 UTF-8 bytes，不 parse/reserialize 最终候选。

本机参考路径（只读取软件文档/扩展代码，未读 Cookie/登录存储）：

- /home/yuweijie/.local/lib/node_modules/@earendil-works/pi-coding-agent/docs/rpc.md：JSONL framing、agent_settled、stdin 控制。
- 同目录 rpc-commands.md、json.md、extensions.md、examples/extensions/hello.ts：prompt/abort/自动重试设置、message_end、registerTool、扩展加载。
- /home/yuweijie/.local/lib/node_modules/@jackwener/opencli/dist/src/commands/browser.js：固定 command 的参数和自动网络 capture。
- 同包 browser/page.js：OPENCLI_CLOSE_OWNED_TAB 真正清理及 --tab/tabs 行为。
- /home/yuweijie/.config/google-chrome/Default/Extensions/ildkmabpimmkaediidaifkhjpohdnifk/1.0.26_0/dist/background.js：静态核对 CDP_ALLOWLIST、createOwnedTabLeaseUnlocked、findReusableOwnedContainerTab、handleTabs、handleCloseWindow。

## 请求拦截与标签页限制

请求拦截**不可行**：扩展 debugger 虽存在，但 CDP_ALLOWLIST（约 2386 行）不含 Fetch.enable / Fetch.continueRequest / Fetch.failRequest，且无 Fetch.requestPaused 转发。未连接 daemon 做探测，静态代码足以证明调用会拒绝。本原型采用顶层导航前后白名单/同源/公网 DNS 检查，跨站/私网发现后返回 navigation_blocked，不交付观察数据；无法保证在请求发生前拦下中间重定向、iframe、XHR/fetch、图片等子资源，无法固定 Chrome DNS，仍有 SSRF/rebinding/导航竞态风险。网络观察仅固定 Performance 元数据，避免 browser network 的请求头/正文预览及缓存。

标签页能力仍缺少原生 fresh-only：首次 tab new 会复用组中旧页，故协调者批准只复用已核实空白占位页。实现保守要求唯一橙色 OpenCLI Browser 组、唯一空白页，tab new 不带 URL 后验证唯一 session page/组内页仍空白，然后固定受信 setTimeout(location.replace(管理员目标))；模型不传 JS/URL。每次读页前重新核对组与 native tab/session。现有 Default Chrome profile 别名是 chrome（context gn4dp79k），已固定 --profile chrome，未更改配置。native metadata 只在网关内使用，不输出 URL/标题/ID。组内非空白/无组/多个组/多个页/错误归属立即阻断；创建后的异常未知页不导航/读取/关闭，报告 cleanup_failed 而不虚称已关闭。空白创建超时可从本 session lease 再核实同一空白 tab 后清理。

browser open 自动启动 header/body capture，不使用；浏览器操作只有无 URL 的 tab new、固定受信导航与读取表达式、scroll 和 close。browser close 必须 OPENCLI_CLOSE_OWNED_TAB=1。Performance 元数据经过滤，不调用 browser network。人工同时移动标签页存在 TOCTOU，检查不能视为原生浏览器事务；原生 fresh-only/ownership 接口仍是第 3 阶段改进。

不修改用户 Chrome 扩展/启动参数/profile、OpenCLI daemon、Mihomo、Cloudflare 或系统服务以规避限制。建议后续经用户单独批准提供 fresh-only 创建/精确所有权接口，且不枚举/复用旧页；在该标签安装 Fetch requestPaused 事件与 fail/continue，并逐跳 DNS/public 检查。必须处理 OOPIF/service-worker、重定向和实际连接地址一致性，而不是仅判断 URL 文本。

## 第 3 阶段待办

1. 以原生 fresh-only/单标签所有权接口替代受检空白页例外，审计后台焦点、崩溃/未知结果清理和不触碰其他页；不允许删 prepare() 检查门作为替代。
2. 经用户批准升级/提供可用的 tab-scoped Fetch 暂停事件、逐请求/重定向 SSRF 控制，明确 DNS rebinding/实际连接地址策略；不私改当前用户环境。
3. 提交推送与离线全绿后，通过协调者 ask 获得明确批准，才执行一个知乎目标的真实 Chrome + DeepSeek 试运行；报告状态、条目数、issues、校验、登录/CAPTCHA 和 cleanup。
4. 证据 manifest、候选原始 bytes/digest、校验次数/批准回执持久化；进程重启恢复，不能重置 3 次校验预算；崩溃后标签回收。
5. 可信 feed.browser_target_url 绑定、调度/租约/代次 fencing、账号和全局并发协调、资源限制与监控；另行审批启用，不影响第 1 阶段发布。
6. 正文与 DOM/网络对账、HTML 净化/去重/幂等入库、登录/验证码人工流程、图片 signed/session_required 策略、媒体持久化/代理权限；证据引用存在不等于内容真实。
7. 评估更强进程权限隔离/凭据最小化、同 UID 本地攻击者、页面伪造敏感信息与脱敏覆盖、软件版本变化审计；不宣称 Python/提示词是 OS sandbox。


## 协调者批准的继续方案

第一次提交推送后通过 orca orchestration ask 请求；协调者选择继续并明确授权“只复用 OpenCLI 组内空白页，否则 fail closed”，要求前置只读组内元数据、tab new 后再次空白/归属核验、禁止组外操作、禁止 browser open 自动 capture、OPENCLI_CLOSE_OWNED_TAB=1 清理和新增离线测试。此授权不等于真实 Chrome/DeepSeek 试运行授权；新增提交推送后仍需再次 ask 由协调者转用户确认。


DeepSeek API 的 function name 只接受字母、数字、下划线和连字符（官方 create-chat-completion 文档）。因此 Pi 精确白名单为 browser_open_target、browser_read_page、browser_wait、browser_scroll、browser_network、browser_validate_result；可信扩展映射回 browser.open_target 等逻辑名，tool_instructions 同时说明映射，BrowserTask/BrowserResult v1.0 无字段变动。依据：https://api-docs.deepseek.com/api/create-chat-completion/ 的 tools.function.name。已安装 Pi 的 openai-completions.js 原样传 tool.name，无自动转换，不能直接使用带点名字。


## 最终提交与推送

按顺序提交，均已普通 push 到 origin/feature/server-rsshub-browser-worker，无 main 合并、无 force push：

- 2b579e18c81f8d47e0aaccb533fdb9ff09cb0b1d：受限 Pi RPC、可信扩展/IPC、固定 OpenCLI 网关、预算/证据/校验门和离线测试。
- 8d5fe55755f8db68c9fc5c22721c9e3661eacb33：架构/运行边界、初始 live 阻断和执行报告。
- d0c7394：落实协调者批准的受检 OpenCLI 唯一空白页复用，前后归属检查，组外不查询，固定导航不启用 capture，并扩展离线测试。
- b6a8620：DeepSeek function wire 名 browser_*，映射回契约逻辑名 browser.*；156 项回归通过，ruff/alembic check 通过，Pi extension loader errors=[]。
- 本报告最后更新提交：记录下面唯一一次获准真实试运行的前置阻断结果；提交 SHA 可由本文件 git log 查询，worker_done 同时列出。

## 唯一一次获准真实试运行（已停止，不重试）

协调者通过 ask 明确转达用户批准，仅允许执行一次指定命令，并明确“第一次前置检查被阻断则直接报告，不清理、不重复”。随后执行：

    .venv/bin/myrss browser-run --live --target-url https://www.zhihu.com/people/deepseek-75/activities

退出码 1，耗时约 0.45 秒。原始安全摘要（无全文、Cookie、令牌或标签元数据）：

    {"task_id":"browser_92302441d7d4430ab76c87a4dcc7dba0","status":"failed","stop_reason":"tool_error","item_count":0,"issues":["browser_unavailable"],"execution_error":"browser_unavailable","validation":null,"observations":0,"tab_closed":true,"network_enforcement":"top_level_pre_post_only"}

说明：失败发生在 backend.prepare() 的 OpenCLI 组/空白页归属前置检查，尚未启动 Pi，**DeepSeek 调用次数 0**；未进行 tab new、目标导航、正文观察、登录/CAPTCHA 检查或候选校验。返回不会披露是哪个标签/URL/标题触发条件；当前摘要不足以细分具体前置子条件，不推断为登录失效或验证码。未再查询 Chrome 作诊断，未清理任何已有页面，未重试或扩大目标。

本次 tab_closed=true 表示未领取/创建 Agent 标签页，因此没有待清理的 Agent 页；不能称为“真实打开并关闭已验收”。成功/失败/超时后的真正关闭由离线假可执行用例验证，真实 Chrome 清理链仍未覆盖。校验报告为 null、观察数 0，亦不构成模型提取真实性或最终 CandidateReview 在真实页面上的验收。

剩余工作：用户在虚拟桌面人工准备合格唯一 OpenCLI 空白占位页后，如需再次试运行，必须另行明确批准；本次授权已经用完。仍需第 3 阶段清单中的原生 fresh-only / 请求拦截、持久化恢复、调度和内容对账等工作。本阶段不部署、不改变运行库/订阅，第 1 阶段部署不会启用此原型。
