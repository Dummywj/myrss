# Local Mac / Codex：Apple 客户端任务书

目标：在 Local Mac 的 myrss 仓库 `feat/apple-client` 分支，实现可运行的 SwiftUI macOS 与 iPhone 客户端。当前由 Mac 上通过 Orca 新启动的 Codex 进程执行；不允许用 Linux 运行替代 Mac 构建验证。遵循 [开发约定](development.md) 与根 AGENTS.md，保留遗留未提交修改，本轮由协调者审阅后分阶段提交，Worker 不自行提交或推送。

## 开始前确认

1. 读取所在路径及上层适用的 AGENTS.md / CLAUDE.md；确认实际主机是 macOS，并记录 Xcode、Swift 与可用 Simulator 版本。
   用户要求默认 Full Access：新进程的实际运行时必须为 `danger-full-access`、`approval_policy=never`，不能只凭配置文件宣称生效；只读取配置中的权限键，结合家目录独立临时文件写读删除与本机 Orca 连通性验证，禁止输出其他配置或凭据。
2. 检查 Git 状态和 origin 是否为 Dummywj/myrss。保留已有未提交工作，不 reset、clean、强制切换或覆盖文件。
3. 使用已有 feat/apple-client 分支；不存在时以最新 origin/main 创建。若主分支存在用户未提交内容，使用 Orca 的独立工作区，不移动用户修改。
4. 读取 docs/http-api.md、docs/running.md、contracts/http-api.openapi.json 与实际服务端行为。contracts/browser-agent-* 不是客户端 HTTP API。
5. 原生工程放在 clients/apple。首先检查既有工程，延续其结构；没有时创建能由 Xcode 打开和构建的 macOS / iOS 工程，优先共享模型、网络层和 SwiftUI 视图。最低系统版本依据现有 SDK 合理选择并记录。

## 功能范围

- 连接设置：可配置服务端根地址、输入与验证 Bearer Token；用 /api/v1/me 与健康接口检查连接。macOS 当前默认使用当前用户私有的 `Application Support/MyRSS/credentials.json`（目录 `0700`、文件 `0600`、原子写入，拒绝不可信链接）；启动、测试、保存、清除均不访问旧 Keychain，禁止自动读取或迁移旧令牌，保留用户现有有效文件。iOS 继续使用原生 Keychain；两端均不把 Token 写入 UserDefaults、日志或 Git，支持更换与清除，保持服务端认证启用。Mac 文件的明文属性与恢复方式须在运行文档说明。
- macOS 使用侧栏 / 列表 / 阅读详情布局；iPhone 使用适合小屏的导航。中文主界面，支持系统明暗模式、动态字号和基本辅助功能。
- 订阅与分组：列表、未读数、更新状态；新增订阅、改名、移动分组、暂停 / 恢复、退订。分组新增、改名、移动与删除空分组，清楚展示接口失败。
- OPML 导入：系统文件选择器，multipart 上传；显示新增 / 已有 / 无效统计，并跟踪独立的首次刷新任务。
- 刷新：全部及指定源刷新，追踪任务进度和逐项失败。非终态按 poll_after_seconds 轮询、网络错误退避、终态停止；避免重复轮询。保留最后显示的数据，不用无限加载遮挡已有内容。
- 文章：按订阅 / 分组 / 未读 / 收藏筛选，游标分页，刷新筛选时清空旧游标。正确处理空列表、超时、无权限、分页失败与重试。
- 阅读：标题、作者、日期、正文与原文链接；安全显示服务端已净化的 HTML，禁用页面脚本和无关导航，链接通过系统浏览器打开。没有正文时明确提示并提供原文入口。已读、未读、收藏 / 取消收藏同步服务端，写入失败时恢复或刷新状态。
- 调度设置：自动刷新开关、每日时间、有效 IANA 时区，对接 settings；保存失败可见。

## 接口约束

- HTTPS + JSON；根地址统一规范化，不能重复拼 /api/v1。生产用 HTTPS，本地调试如需 HTTP 应仅提供限定的 Debug 配置，禁止全局关闭 ATS 校验。
- HTTP 401 显示令牌失效 / 连接设置，429 遵守 Retry-After；Problem Details 使用 code / detail 展示合理信息。
- RFC3339 时间兼容带 / 不带小数秒，published_at 可空；ID 作为不透明字符串。
- PATCH 仅传实际修改字段，正确区分缺失与 null。仅 POST OPML / refresh 使用相应幂等键；同次网络重试复用键，新操作生成新键。
- 使用 URLSession 与 async/await；取消离开页面后不再需要的请求，并确保 UI 状态在主线程更新。
- 没有自动推送接口，多端同步通过重新查询和前台刷新完成，不虚构 WebSocket、搜索、批量已读或登录注册接口。
- 当前 HTTP 文章接口没有 Agent 图文 blocks / assets；不把未来契约假装为已上线功能。额外全文、AI 功能和离线写入队列不属于本任务。

## 范围与协调

仅负责 clients/apple、必要的客户端文档与专用构建配置。不要改 Python 服务端或 HTTP 业务协议。发现服务端缺口时，给协调方准确端点、请求、期望和实际响应，并继续不依赖该缺口的工作。不要将密钥 / 服务器登录信息提交到仓库；服务器服务地址及 Token 应可由用户配置。

可以先用 URLProtocol 或测试客户端构造接口响应验证 UI 状态，但必须明确标记 Preview / 测试数据，正常运行不能静默回退到虚构文章。真实服务器连通性有阻碍时报告具体原因，不将 mock 验证描述为真实联调。

## 分阶段 Git 提交

每完成一个可编译且相对完整的小阶段就交协调者审查，提交前检查只包含本任务文件；当前 Worker 不提交、不推送。阶段可按以下范围拆分，由协调者确认与执行：

1. 原生工程、共享 HTTP 模型 / 网络层、连接设置与平台凭据存储。
2. 订阅 / 分组、OPML 导入与任务进度。
3. 文章分页、阅读与状态操作。
4. 调度设置、错误恢复、完整构建与使用说明。

可依实际依赖调整拆分，每阶段报告已完成功能与验证结果，提交后由协调者记录 commit SHA。协调者完成审查后将 feat/apple-client 正常推送到原有私有仓库，不合并 main、不强推、不创建第二个远端仓库。

## 验收证据

- 实际运行 macOS 与 iOS Simulator 的 xcodebuild 构建；无需发布证书，不因没有签名而跳过 Simulator 验证。记录实际 scheme、destination 与命令。
- 有价值的自动化测试：可空 / 带小数秒时间解码、Problem Details、分页游标与筛选切换、multipart OPML、轮询终止、令牌失效、更新失败状态恢复。测试实际行为，避免仅重复实现。
- 启动至少一个可用 Simulator 和 macOS App，检查连接界面、订阅列表、文章列表 / 详情、任务进度与错误提示；若设备能力不支持某项，列明无法验证的原因。
- 当前真实服务只验证现有配置恢复、现有订阅正常刷新、文章读取及读 / 收藏状态往返并恢复原状；不退订、删除、导入、新增订阅或保存调度设置，不改变用户浏览器状态。OPML 等有数据写入的流程使用隔离测试数据，不将其当成真实联调。Pi / Chrome OpenCLI 采集由服务端工作区协同实现，客户端依据真实任务 / HTTP 响应验收，不能假定后端新阶段已部署。
- 提供 docs/apple-client-running.md：打开工程、构建运行、服务地址设置、Mac SSH 隧道示例，以及 iPhone 真机的 localhost 与 Mac 不同、需要可达 HTTPS 服务的说明。
- 最终报告：提交列表、已实现 / 未实现项、构建与测试结果、截图或运行证据位置、服务端问题、分支推送状态和工作区状态。
