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

## 2026-11-02 新授权：OpenCLI 组诊断、整理及一次真实试运行

本节对应用户在 2026-11-02 新批准的只读诊断、OpenCLI 橙色组整理和一次真实试运行，区别于上节已经用完的旧授权。用户确认不使用 OpenCLI，允许处理该组内页面；仅当本次 live 确认遇到可以安全修复的实现错误时，才允许修复、测试、提交推送后最多追加一次 live。本次从 957073e 开始，仅修改本报告，没有实现修复，也没有追加 live。

### 诊断及整理

- 通过既有网关固定 `--profile chrome`，仅执行 `tabGroups.query([{title: "OpenCLI Browser", color: "orange"}])`。匹配组数 **0**，阻断类别为 **no_group（没有该组）**；组内标签数和非空白数为“不适用/未查询”，归属不一致计数 0（未进入标签归属检查，不能解释成已通过检查）。该查询成功，未观察到 OpenCLI daemon/扩展连接或沙箱导致的命令失败；本次诊断不支持将上次失败解释为登录失效或验证码。
- 持有与运行器相同的全局文件锁，再次确认没有匹配组后，用 OpenCLI 自身不带 URL 的 `browser tab new` 创建会话和空白组；没有调用 `browser open`，没有开启网络 header/body capture。新建组 **1**，关闭既有组内标签 **0**，组外标签查询/操作 **0**。
- 创建后运行原 `prepare()`，交叉核对同一组的唯一空白 native tab 与本会话唯一 page lease，再用 OpenCLI 的正常 `close` 释放该设置会话、保留空白占位页（仅此次设置会话使用 `OPENCLI_CLOSE_OWNED_TAB=0`）。这不是运行器的清理路径修改；真实 live 仍固定 `OPENCLI_CLOSE_OWNED_TAB=1`，真正关闭 Agent 页。
- 整理后原 `prepare()` 再次通过：匹配组 1、组内标签 1、非空白 0、空白会话 lease 已释放。指定目标 dry-run 通过，`dry_run=true`、`live_required=true`、`live_backend=requires_verified_single_opencli_blank_tab`；未修改或跳过任何前置安全检查。
- 只在受限诊断进程内使用页面元数据，没有输出 URL、标题、标签 ID 或页面内容；没有查询或操作用户其他标签页/窗口，没有修改 Chrome profile/启动参数/扩展、daemon 配置或登录状态。

### 唯一一次本轮 live

执行入口仍为：

    .venv/bin/myrss browser-run --live --target-url https://www.zhihu.com/people/deepseek-75/activities

为取得调用和真实清理证据，仅在 `/tmp` 增加临时观察包装，记录 RPC 事件计数、受限工具名、组内清理布尔值，并在进程内对读取数据与返回条目作对照；不保存原始页面、模型文本、候选或认证数据，不改变工具参数、工具返回、策略、预算或 CandidateReview 判定。入口实际使用上述命令，额外环境变量 `PYTHONPATH`/`NODE_OPTIONS` 仅加载这些临时观察器；没有修改已安装运行库或配置。退出码 **1**，耗时约 **51.13 秒**。

| 验收字段 | 本次结果 |
| --- | --- |
| BrowserResult | `failed`，`stop_reason=tool_error` |
| 最终接受条目数 / issues | **0** / `["tool_error"]` |
| execution_error | `validation_failed` |
| 候选校验 | **1 次**，`valid=true`、`errors=[]`、`result_status=succeeded`、`next_action=submit_exact_candidate`、剩余 2 次 |
| 校验范围 | structure、task_binding、budgets、references、evidence_ids；`content_verification=not_performed` |
| 浏览器观察 | **2 条**（open_target、read_page），其中读页 **1 次** |
| 工具调用顺序 | browser_open_target → browser_read_page → browser_validate_result |
| DeepSeek 调用 | **4 轮 RPC 助手请求生命周期**（4 个 assistant message_start / 4 个 message_end，没有 error/aborted） |
| 登录 / 验证码 | 单次读取的过滤正文中未匹配登录/验证码提示，结果也不是 requires_login / requires_attention；未执行登录或验证码处理 |
| 真实 Agent 标签页 | 确认领取唯一空白 lease，实际导航并读页；`close` 成功，受限核对确认原 owned tab 已不存在，`tab_closed=true` |
| 清理后匹配组数 | **0**（唯一 Agent 标签页被真正移除，组随之消失；未另建占位页或再运行） |
| content_extent | 最终返回 `{}`，即 full=0、summary=0、none=0；这是失败结果，不能据此推断页面没有条目 |

模型调用数按 Pi RPC 助手请求生命周期统计，不声称是独立 HTTP 传输审计。另加的默认 `api.deepseek.com` 全局 fetch 计数器没有捕获请求，与已完成的 4 轮助手调用明显不一致，故弃用该计数器的 0，不将其误报成“DeepSeek 未调用”；本轮无法确定底层 HTTP 重试/代理请求总数。

候选曾通过结构/引用/证据校验，随后 `review.accept(final)` 抛出 `ContractViolation`。本轮只有一次校验、校验后没有新增观察且最终只调用一次 accept，结合现有门禁实现，表明最终 assistant 原始 UTF-8 字节没有匹配最后获批候选的摘要；没有发现工具名/参数或 RPC 解析故障。观察器没有保留候选和最终文本，无法区分是空白、序列化形式还是内容发生差异，不能声称只是格式差异。保持门禁拒绝，不对最终文本 parse/reserialize、不替换为已获批候选、不绕过 accept；因此不满足“安全实现修复后追加一次 live”的条件，**没有修复代码，也没有第二次 live**。

最终没有获批返回条目，标题/链接真实性抽查样本为 **0**，不能把候选 `result_status=succeeded` 当成提取成功或内容真实性验收。临时比较器只拿到最终失败结果的空 items；本次未完成非空条目的标题/链接对照。读页未匹配登录/CAPTCHA 字样仅是一次正文观察，不是所有遮罩/图片挑战的完整检测。

### 回归与收尾

- 运行既有离线测试：`.venv/bin/pytest -q tests/test_browser_runtime.py -k 'submission_gate or rpc_success or reviewed_bytes or observation or cleanup or blank or group'`，**12 passed、49 deselected、1 个既有 Starlette/httpx 弃用警告，6.15 秒**。包括获批后改字节被拒绝、缺校验/新增观察被拒绝、正常链路和归属/空白组边界。没有增加镜像式测试或扩大运行时权限。
- 本次仅文档追加；未部署、未触碰运行数据库或订阅、未修改主检出或 clients/apple。临时观测文件清理后不作为运行配置留存。
- 本报告按正常提交推送到 `origin/feature/server-rsshub-browser-worker`；最终提交 SHA 见本文件 `git log` 及本次 worker_done。
- 后续若要再做真实运行，需要新的明确授权；现有安全门继续保留。非空条目真实性验证、原生 fresh-only/请求拦截与第 3 阶段持久化/调度事项仍待完成。

## 候选引用显式提交修复（离线阶段）

起点 `0f0849abcda94b186ef6f8105f7f63794f0da6d8`，工作目录仍为独立 myrss-rsshub 检出。新进程工具上下文实际为 `danger-full-access` / `approval_policy=never`；在 /tmp 和工作区外 /home/yuweijie 成功创建、读回、删除临时探针，进程状态 NoNewPrivs=0 / Seccomp=0。起始工作区干净，分支正确；祖先及检出内未发现适用 AGENTS.md/CLAUDE.md。此阶段没有调用 Chrome/OpenCLI/DeepSeek、访问真实站点或操作运行数据库/订阅，也没有部署。

根因：旧门仅保存获批 bytes 的摘要，最终 accept 的输入来自模型再次输出的助手文字；模型可以在结构校验成功后重新写出不同字节。`48cbcaf` 先独立提交离线复现：同一 Pi/OpenCLI fixture 完成两条观察、一次 valid=true 校验，最后改写 page_title，accept 拒绝并返回 0 条。该样本明确包含内容改写，不假设历史 live 仅发生空白变化，也不把历史候选通过当作 live 成功。

实现提交 `722ca158c4193b9e5c48cd0f0a9e3273752ad091`：

- CandidateReview 成功 check 保存不可变原始 bytes、SHA-256、随机 64 位十六进制 candidate_ref；每次 check 替换旧快照，新增观察撤销批准，次数不重置。
- 新增唯一受限工具 browser_submit_result / 逻辑 browser.submit_result，仅接受 `{candidate_ref: string}`。受信 submit 选中当前任务/观察代次的最近快照，将保存的同一 bytes 交给原 accept，再做摘要及完整契约/引用复验；不解析重排模型最后文本、不自动提交未明确选择的候选。
- 显式提交计入动作数、绝对期限；最多 3 次校验不变，第3次有效候选仍可提交。未校验、旧/跨任务/伪造/过期句柄、篡改 bytes、超预算、重复提交拒绝；提交后任何工具调用使整轮失败。仍需 agent_settled、最终顶层 URL/DNS/期限/输出检查及确认清理，后续失败不交付暂存结果。
- 固定系统提示、task.tool_instructions、可信扩展及精确 allowlist 同步为 7 个工具，仅增加提交握手，没有新增浏览器或通用系统能力。BrowserTask/BrowserResult v1.0、两个 Schema、CLI 和 Python accept(raw) 接口保持兼容；旧“校验后最终输出 JSON”运行方式必须改为显式提交。无状态 CLI 的 submit_exact_candidate 报告不产生可信句柄。

离线结果：

- 旧失败 fixture 继续稳定拒收（valid=true → 最终改写 → validation_failed / 0条）。新 snapshot/submitted_rewrite fixture 均显式提交通过，接收1条中文标题及其观察链接；监视 check 和 accept 的参数，原始 UTF-8、缩进、尾换行及 SHA-256 完全相同，即使最终助手只回复确认文字或改写候选也不会替换已提交快照。此结论仅适用于离线样本，不构成真实站点采集验收。
- `.venv/bin/pytest -q tests/test_agent_validation.py tests/test_browser_runtime.py tests/test_agent_contract.py`：初次修复回归 **121 passed**；追加失效期限/非法引用等边界后全量 `.venv/bin/pytest -q` **188 passed、1个既有 Starlette/httpx 弃用警告，49.09秒**。包括跨任务/跨运行、同字节重新校验、失败重检/第四次校验撤销、补观察、bytes/结构/证据故障注入、第三次成功提交、动作不足、提交后流上限、重复提交及提交后工具拒绝。
- `.venv/bin/ruff check myrss tests migrations`、`git diff --check` 通过；重新运行 schema exporter，contracts 无差异。已安装 Pi 的 loadExtensions 在 /tmp 离线装载固定扩展，errors=[]，精确注册7个工具，没有启动模型或浏览器。
- alembic check 先断言显式使用的数据库名以 `_test` 结尾，仅对该测试库运行，结果 No new upgrade operations detected；未输出连接信息。

此阶段尚未做修复后的真实站点/生产验收，内容真实性仍是 not_performed；未接入调度、持久化或入库，默认 dry-run 与已部署 phase1 的 browser_worker_unavailable 不受本阶段改变。协调端随后转达新的用户持续联调授权，允许后续单独阶段真实读取现有源并接入刷新链路；离线结果与之后的真实/部署结果分开记录，部署仍须协调端审核具体实现后指示。

## 新用户持续联调授权：宿主刷新接入阶段

协调端随后明确覆盖旧的“只离线/每轮live另批”限制，允许持续只读联调现有五源、创建自己的 OpenCLI 空白组，以及接入现有刷新/租约/去重/入库/API；生产部署仍须协调端审核具体提交后指示。完整操作契约、逐源结果和部署/回滚见 [宿主浏览器 Worker 接入与验收](browser-worker-integration.md)。

- `a8addd0`：安全 cherry-pick 协调端共同规范 e07074a，仅 AGENTS.md、README 入口、docs/development.md，已读取遵循。
- `a7115498accec3966c1a431fda30f5e5edea2c27`：默认关闭的宿主 browser-worker，复用 FeedTask/240秒租约/代次隔离/全局浏览器并发1、日程和文章存储；错误/崩溃不自动重试，防止重置候选校验预算；Pi 不继承 MYRSS_* 数据库配置。浏览器和RSS心跳分角色，互不掩盖。
- 结构通过后增加有界观察对照，逐字段 content_mismatch 在同一3次校验预算内反馈，accept及交付前复验；要求实际内容路径、非空标题，匹配引用观察中的链接/标题/文本/图片，仍不证明title-link语义关联、作者/日期或全文完整性。文本安全转义；摘要明确标记，媒体不下载。复用同URL旧RSS文章的原ID/GUID摘要及用户状态。
- `5220aec`：进一步使假OpenCLI真正移除owned组、下轮重建，并要求重复刷新状态 succeeded 且0新增，避免只看到“0新增”把失败算去重成功。
- 最终全量 `.venv/bin/pytest -q`：**209 passed、1个既有 Starlette/httpx 弃用警告，68.28秒**；ruff、diff检查通过；BrowserTask/Result Schema和HTTP OpenAPI再生成均无差异；只在明确 `_test` 库执行 alembic check，无变更。systemd模板经临时路径代换通过verify，尚未安装/启动；只读确认现有用户管理器running、Linger=yes。

五源均已有真实非空原型结果：deepseek知乎4条、91-53-41-34知乎14条、yahah知乎10条、两个B站各10条。均经显式候选提交，已完成范围明确的观察对应并清理owned页；早期超预算/原文不匹配拒收保留在接入报告，不计成功。源读取成功没有被混称生产刷新成功。

独立 `myrss_browser_live_test` 库进一步进行真实“Pi读取→受信提交→观察对照→刷新任务→去重入库→HTTP文章查询”验收，创建前断言该库不存在，未清空任何已有库；截至此提交已有yahah10条和B站67079745 10条通过，可经同版API查到20条，余下源及重复刷新继续执行，完成后追加最终结果。生产只读核实五源历史文章均0，没有写生产文章/订阅，也未部署或重启服务。

按协调端最初要求，经production管理员CLI只创建了一枚独立临时Mac设备Token，输出只在进程内捕获并写0700目录/0600文件；之后协调端确认Mac已使用原有有效文件凭据，指示仅撤销这枚未用Token。已按唯一名称精确定位、通过原CLI撤销并确认，再删除本次唯一导出文件；未读/改其他凭据，没有秘密进入消息/Git/日志。`/home/yuweijie/.codex/config.toml` 顶层默认两项已持久化为 danger-full-access/never，仅核实两字段，没有输出配置全文或改其他项。

### 测试库真实全链路最终结果

上述测试库验收已全部完成：5/5源 Job=succeeded，新增44条且同版本HTTP应用可查询44条；yahah10、B站67079745 10、91-53-41-34 10、B站38061207 10、deepseek4。所有条目通过实际内容链接/非空标题及有界观察对应检查，所有自有页清理成功。91源实际用满3次校验后仍成功提交，未增加预算。再次真实读取deepseek，Job=succeeded、新增0，原Article ID保持，URL无重复。

脱敏运行收据见 [browser-live-chain-report.json](browser-live-chain-report.json)，只含摘要、候选SHA-256、范围和匹配计数，不含页面全文/候选bytes/凭据。B站67079745该轮仅标题/链接，不声称正文或封面已入库。生产数据库/容器/宿主service均未改变；生产发布与Mac客户端读取仍待协调端审核部署后的验收。

## 协调审查后的固定版本发布

以上“未部署”为当时测试库阶段记录。协调端于2026-11-02 16:44 UTC独立审查并明确批准 `397eccd0a98624ce3b9a9651c251af1d53b2317c` 后，已在myrss-deploy detached固定该SHA，只更新API/RSS Worker与新增宿主用户服务；没有合并main或运行迁移。旧1c2fd8d及镜像均留回滚记录，16:46 UTC生产数据库备份已完成，路径及完整启动证据见 [接入报告的生产启动章节](browser-worker-integration.md)。

宿主非editable项目包强制安装，并从实际venv/site-packages逐一核对24个py/ts文件与同SHA release一致。systemd最小PATH实际缺少node，已仅在私有服务环境补齐；指定chrome profile的受限托管组查询和既有daemon连接均通过，没有重启/修改Chrome或daemon。16:49 UTC本机live/ready均200、APIhealthy、宿主service active且NRestarts=0、两角色heartbeat均true；DB/RSSHub容器ID及StartedAt未变化。

已立即通知协调端用Mac原有效文件凭据执行七源公网刷新和HTTP/客户端/去重验收，不再创建设备Token；这些结果仍待追加，服务启动不等于生产完整验收。
