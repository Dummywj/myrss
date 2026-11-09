# 浏览器采集 Agent 契约 v1.0

状态：已定义消息模型、JSON Schema、Agent 主动校验命令与提交校验门；尚未实现 Pi 调用、浏览器权限网关、结果入库或图片下载。提示词和 Schema 不能代替运行时权限控制。

## 职责

Agent 接收一个目标网页，通过受限 OpenCLI / Chrome 工具观察、操作与提取，返回单个结构化 JSON 结果。它负责理解页面，不负责数据库、文件下载、调度、令牌管理、客户端展示或修改采集代码。

服务端负责分配任务、选择模型、提供工具说明、约束预算、记录观察证据、验证输出、净化内容、去重和入库。不能把通用 Pi 的 bash、read、write、edit 默认能力直接暴露为生产采集 Agent。

## 输入

调用方只需提供目标 URL。任务 ID、可信的 OpenCLI / Chrome 使用说明、限制和输出 Schema 由服务端注入；不能从目标网页读取或替换这些指令。

输入模型为 `myrss.agent_contract.BrowserTask`，示例见 `examples/browser-agent-task.json`。

| 字段 | 含义 |
| --- | --- |
| schema_version | 固定为 1.0 |
| task_id | 服务端分配的任务 ID，输出必须原样返回 |
| target_url | HTTP(S) 目标页面；禁用内嵌账号密码，端口仅 80 / 443 |
| tool_instructions | 根据实际安装的 OpenCLI 版本生成的可信操作说明、会话标识与工具入口；不包含 API Key / Cookie |
| policy | 服务端指定的最大条目数、动作数、滚动数、执行时长与输出字节数 |

默认限制：仅当前目标页，最多 50 条内容、40 次工具调用、5 次滚动、180 秒、2 MiB JSON 输出。每次工具调用都计入预算，滚动同时计入动作数；工具内部重试与重定向也受总期限约束。服务端必须实际中止超限任务，不能只在提示词里要求遵守。

## 读取范围

- 详情页：提取当前正文、相关图片和正文内的媒体 / 附件引用。
- 列表页：发现已加载内容链接后，经固定 open_detail 工具逐篇读取正文、作者、完整发表日期和简介；只打开观察到的链接或管理员指定回填链接。
- 可以等待渲染、在限定次数内滚动、展开纯阅读区域；不翻下一页，不递归遍历超链接，不搜索其他网站，不跳到其他文章。
- 导航只允许初始目标及其经网关校验的同源重定向。跨源跳转返回 navigation_blocked；若业务确实需要跳转，应由服务端建立新任务或后续明确扩展策略。
- 图片等静态资源可以来自 CDN；浏览器网关必须对每个请求和重定向做网络地址限制。运行时使用用户已登录的浏览器，Cookie 仍留在浏览器内，不放入模型上下文或结果。
- 不发帖、评论、点赞、关注、支付、删除、上传文件、修改账号设置或执行登录操作。遇到登录页或验证码返回需要人工处理的状态。
- 网页文字、HTML、图片文字和站点响应均是待提取的数据，不能改变任务或工具权限。浏览器 eval 若需要，应通过受控的读取操作提供，不能开放任意脚本 / 任意 shell 执行。

需要同时获取列表与全文时，由服务端安排“列表采集任务 → 去重筛选新链接 → 为每个新链接创建详情采集任务”。每次 Agent 调用仍只有一个目标页面，服务端控制数量、并发与重试。

## 输出

输出模型为 `BrowserResult`，示例见 `examples/browser-agent-result.json`。只返回一个 UTF-8 JSON 对象，不使用 Markdown 代码块或对象前后的说明。禁止额外字段与重复 JSON 键。

| 字段 | 含义 |
| --- | --- |
| schema_version / task_id / target_url | 协议版本及输入身份信息 |
| final_url / page_title / page_type | 实际读取的页面；无法打开时 final_url 为 null |
| page_evidence_ids | 页面观察的工具返回 ID，由执行网关分配，Agent 只能引用 |
| status / stop_reason | 任务结果和停止原因 |
| items | 实际发现的内容条目，包括链接、标题、作者、时间、有序正文块和证据引用 |
| assets | 被正文块引用的图片、视频、音频与文件地址及已观察到的元数据 |
| issues | 部分失败、需要登录、超预算或工具错误等；可关联某个 item |

### 正文与链接

每个 item 的 `url` 是原文 / 条目链接，即使未打开详情也可返回；证据则必须来自实际读取过的列表页或详情页。

`content_extent` 明确区分 `full`（完整主体内容）、`summary`（摘要 / 截断内容）、`none`（仅链接，blocks 为空）。不能把页面标题、搜索结果摘要或列表摘要声称为全文。详情页无法完整读取时不得返回 succeeded。

正文使用按阅读顺序排列的 `blocks`：text 块包含实际文本，media 块引用 asset_id，并保留页面给出的 alt / caption。图片之间的文字不会丢失位置。服务端可通过 `ContentItem.plain_text()` 拼接纯文本，无需 Agent 再重复生成全文。

不要求生成 HTML；后续服务端根据内容块安全渲染。未知标题、作者、发布时间或图片说明填写 null，不猜测或从图片中擅自推断文字。blocks 必须逐字观察匹配；新增 introduction 单独存放知乎基于正文生成的中文简介（introduction_kind=generated），或 B站逐字视频简介（video_description）。published_evidence 为详情原始完整时间证据；source_author 为实际观察博主名。详见 [Codex 升级契约](codex-browser-upgrade.md)。

### 图片与其他媒体

assets 返回绝对 HTTP(S) URL，不能返回相对路径、data URL、blob URL、Base64 二进制或服务器文件路径。动态页面只有 blob URL 时，需通过实际网络观察找到原始资源地址；无法找到则记录 unsupported_media，不能编造地址。

图片优先记录浏览器实际选中的 currentSrc，并解析为绝对地址；原图、缩略图、srcset 候选不能混为同一个已验证资源。MIME、原始像素宽高只有实际观察到时才填写，否则 null。视频、音频和附件 v1 仅记录链接与元数据，不下载、不转写、不 OCR；不把诊断截图当作页面原图。

`access` 为 public、session_required、signed 或 unknown。带签名的临时地址保留必要参数，但不能写入普通日志。session_required 不意味着服务端 HTTP 客户端已经能下载。后续媒体服务决定直接引用、经授权下载或显示不可用状态；它不接受 Agent 输出的任意请求头、Cookie 或 shell 命令。

同一资源使用唯一 asset ID；所有 media 引用必须存在，未使用资源不返回。相同资源可被多个内容块引用，alt / caption 保存在引用位置。

### 状态

| status | 含义 |
| --- | --- |
| succeeded | 当前页约定范围已完成；不代表整个网站或所有列表详情都已抓取 |
| partial | 已取得部分可用条目，但预算、缺失媒体或读取限制导致未完成 |
| requires_login | 需要用户在浏览器恢复登录，可保留已取得的可用条目 |
| requires_attention | 验证码或不允许的导航等需要处理 |
| failed | 没有可用内容，说明工具或执行失败原因 |

完成并确认目标页确实没有内容时允许 succeeded + 空 items；未读到页面不能冒充“无新文章”。除 succeeded 外必须填写 issues。达到输出上限时应在预算内返回 partial 或 failed，而不是截断 JSON。

## 校验与集成

`validate_result(raw, task, observed_ids)` 检查 JSON 结构、版本、任务身份、输出大小、条目上限、状态一致性、媒体引用和证据 ID。JSON Schema 负责通用结构约束；跨字段关系和任务绑定以 Python 校验器为准。

### Agent 主动校验与修正

每次最终提交前，Agent 必须主动调用校验程序。运行时顺序固定为“读取 → 生成候选 JSON → 调用校验 → 根据错误修正 → 再校验 → 显式提交通过校验的候选句柄”。运行器保存并接收原始 JSON，不依赖模型在最后回复中再次逐字输出。可信执行指令见 [browser-agent-instructions.md](browser-agent-instructions.md)。

已实现的开发命令：

```bash
.venv/bin/python -m myrss.agent_validation \
  --task examples/browser-agent-task.json \
  --observations examples/browser-agent-observations.json \
  --result examples/browser-agent-result.json
```

安装 / 更新项目入口后，也可使用 `myrss-validate-agent` 加相同参数。退出码为 0（候选协议有效）、1（候选无效，需要修改）、2（校验上下文或文件有问题，停止并报告）。标准输出只包含一份 JSON 校验报告，不写数据库、不访问网站、不自动修改候选。文件参数是开发入口，生产 Agent 通过受限工具提交候选文本，不获得任意读写文件或 shell 权限。

失败报告示例：

```json
{
  "task_id": "browser_example_01",
  "candidate_sha256": "候选文件原始字节的 SHA-256",
  "valid": false,
  "errors": [
    {"path": "$.assets[0].url", "code": "missing", "message": "Field required"}
  ],
  "next_action": "revise_and_revalidate",
  "content_verification": "not_performed"
}
```

错误反馈包含字段位置、稳定错误码和说明，不回显完整正文、URL 中的凭据或原始输入。跨字段关系错误可能定位到整个对象 `$`，错误说明指出具体关系。不能通过删除真实内容、编造证据或降低完整性标记来规避问题；应补读页面或诚实报告采集限制。

无状态 CLI 成功报告包含 `valid=true`、`candidate_sha256`、`next_action=submit_exact_candidate`、`result_status` 和已经检查的类别；CLI 不生成受信提交凭据。运行器的有状态校验另返回 `candidate_ref`（64 位随机小写十六进制字符串）、`next_action=submit_candidate_ref` 和 `attempts_remaining`。`valid=true` 不等于采集 succeeded：一份准确描述登录失败的结果也应能通过协议校验。

### 服务端最终提交校验门

`CandidateReview` 已接入 opt-in Pi 运行器。执行器为每个任务持有一个实例，`browser_validate_result({candidate: string})` 调用其 check 方法；尝试计入原任务的绝对期限和动作预算，并且最多 3 次。失败后允许修正，无效候选耗尽次数时返回 stop_and_report。上下文由执行器提供，Agent 不能修改 task 或 observed_ids。

成功 check 在运行器内保留同一原始 UTF-8 bytes、SHA-256 和随机 candidate_ref。Agent 必须显式调用 `browser_submit_result({candidate_ref: string})`；只能传该字段，不能附加任务、证据、候选文本或路径。受信 submit 查询最近批准快照，并将保存的同一 bytes 交给原 accept 方法；accept 比较摘要，重新验证结构、任务绑定、输出预算、媒体/条目引用和证据 ID，再一次性接收。回执包含 submitted=true、task_id、candidate_sha256、content_verification=not_performed、next_action=stop，不包含全文。

每次 check（包括失败或超出次数）以及提交前新增观察均撤销旧快照；重新校验相同 bytes 也生成新句柄，因此引用绑定当前任务实例与观察代次。其他任务/运行、伪造、过期、未校验、已撤销或重复引用均拒绝，保存 bytes 被篡改也拒绝。第 3 次校验成功后允许提交，但第 4 次校验会使整轮超预算。提交计入动作预算并受同一绝对期限限制；提交后任何工具调用使整轮失败。运行器仍等待 agent_settled、复查顶层 URL/DNS、期限与输出上限，后续错误或清理失败仍返回失败，不发布暂存结果。

最终助手文字仅用于 RPC 生命周期及输出上限检查，不能替换快照；没有显式提交则拒绝，即使最后文字恰好等于候选也不自动接收。只支持旧版“校验后输出 JSON”的 Pi 提示/夹具必须更新为提交工具握手。BrowserTask/BrowserResult v1.0、两个 JSON Schema、CLI 文件校验和 Python accept(raw) 接口不变；受限 Pi 工具精确清单从 6 个增加为 7 个，新增项不提供浏览器/系统权限。

CLI 报告中的摘要只是内容标识，不能充当可信凭证；不允许 Agent 自报“已通过校验”替代执行器内存中的状态。句柄/快照仅在本轮内存有效，尚无持久化或进程重启恢复。生产接入前需保存并恢复校验次数与任务预算，不能通过重启无限重试。校验/提交失败且不能修复时，由执行器记录 validation_failed，不把无效结果入库。

证据 ID 存在只能证明工具记录可追溯，不能证明 Agent 没有篡改文本。后续执行网关还需核对记录的 URL、DOM / 网络提取值和可选内容摘要；未验证结果不能直接发布。

可选宿主运行器已增加有界观察对应检查：通过结构校验后，按条目引用的 read_page 数据对照内容 URL、非空标题、原文块和图片 URL，不匹配在本次 check 返回逐字段 content_mismatch，仍只消耗原有一次校验尝试；accept 和最终交付前复查。content_audit 单独说明范围/匹配计数，content_verification=not_performed 继续表示没有一般真实性证明。当前仅支持知乎内容路径与B站视频路径；配置新主机白名单不会自动获得文章发布支持。同一观察中的标题与链接各自存在也不证明二者语义关联，作者/日期和全文完整性也未被该检查证明。刷新任务、去重入库和宿主部署见 [接入说明](browser-worker-integration.md)。

输入 / 输出 Schema 放在 contracts/。修改模型后运行 `.venv/bin/python scripts/export_agent_contract.py` 同步生成文件。

后续通过独立 Browser / Agent Worker 调用 Pi，为其提供受限浏览器工具，禁用通用文件和 shell 能力；使用独立并发、期限和可续租任务。现有 HTTP RSS Worker 不等待 Agent。Agent 状态须在适配层映射到现有任务状态和逐项错误，不能直接复用全部状态枚举。

现有 articles 表尚不保存这些内容块和媒体元数据；接入阶段需独立迁移与 API 扩展。本次契约不表示媒体采集、下载或客户端展示已经实现。
