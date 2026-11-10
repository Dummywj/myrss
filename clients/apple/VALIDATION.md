> 当前阅读器功能与本次移除验证见 [阅读器交互说明](docs/reader-interactions.md)。下方保留历史验收记录，不能将旧测试数或构建结果视为最新运行验收；macOS 默认使用私有凭据文件，iOS 保留 Keychain。

# 阶段 1 验收记录

验证日期：2026-11-02。仓库分支为 `feat/apple-client`，远端为 `Dummywj/myrss`；本次仅写入 `clients/apple/`，没有提交、推送或切换分支。

## 核心库与测试

运行于本机 macOS arm64，Apple Swift 6.4（swiftlang-6.4.0.34.1）、macOS 27.0 SDK；构建部署目标为 macOS 14.0。使用整理后的仓库脚本直接调用 `swiftc`，没有修复或改动系统工具链。

```sh
clients/apple/scripts/build.sh kit
clients/apple/scripts/build.sh test
```

两条命令均退出 0，核心库和测试编译均启用 `-warnings-as-errors`，无错误、无警告。最终输出：

```text
MyRSSKit: build succeeded (warnings treated as errors)
✔ Test run with 36 tests in 5 suites passed after 0.014 seconds.
```

结果：36 个测试全部通过，0 失败；其中参数化测试合计展开为 66 次用例执行。完整命令输出保存在本机 `/tmp/myrss-build/phase1-kit.log` 和 `/tmp/myrss-build/phase1-test.log`，编译产物位于 `/tmp/myrss-build/core/`。

测试覆盖：

- RFC3339 的整数秒、小数秒、`+00:00`、可空发布日期、非法时间及不透明文章 ID。
- PATCH 未修改字段省略、可空字段明确发送 null、布尔 false 正确发送。
- Problem Details（含 instance、code、request_id、字段错误）、401、429 的两种 Retry-After、422/409 code、非 JSON 错误。
- 地址规范化、路径前缀、查询串/片段清理、避免重复 `/api/v1`、HTTPS 和本机例外、凭据/无效端口拒绝，以及 URL 初始化入口的同等校验。
- 令牌空值、Bearer 前缀、空格/换行与 URL-safe 样式校验。
- Authorization、健康接口匿名请求、带键 POST 重试保持同一键和正文、无键 POST 不重试、GET 重试及次数上限、HTTP 500 不重试、URLSession/Task/退避中的取消。
- 连接设置独立持久化、ready 503、401、空令牌复用、清除令牌保留地址、非法地址不覆盖设置、测试连接不持久化、功能请求 401，以及保存检查与清除令牌并发时的状态保护。

全部使用 URLProtocol 桩和 InMemoryTokenStore；UserDefaults 使用逐测试唯一 suite 并清理。没有访问真实 HTTP 服务或真实 Keychain，也没有使用真实令牌。

## 配置校验

```sh
plutil -lint clients/apple/MyRSS.xcodeproj/project.pbxproj \
  clients/apple/Configuration/Info-Debug.plist \
  clients/apple/Configuration/Info-Release.plist \
  clients/apple/Configuration/MyRSS.entitlements
```

实际输出：

```text
clients/apple/MyRSS.xcodeproj/project.pbxproj: OK
clients/apple/Configuration/Info-Debug.plist: OK
clients/apple/Configuration/Info-Release.plist: OK
clients/apple/Configuration/MyRSS.entitlements: OK
```

另外通过 `bash -n` 检查脚本语法，并用 plist/JSON/XML 解析检查工程结构、共享 scheme 的 target 引用、本地包路径与产品依赖、平台和版本、签名、显示名与 ATS 配置。静态检查输出：

```text
Project structure, scheme XML, package dependencies, platforms, signing and ATS settings: OK
```

工程包含一个多平台 App target `MyRSS`，App 目录使用 `PBXFileSystemSynchronizedRootGroup`；本地 package 引用 `.`，依赖 `MyRSSKit` 和 `MyRSSUI`。共享 scheme 为 `MyRSS`；bundle ID 为 `app.myrss.client`，开发区域为 `zh-Hans`，显示名为 `myrss`，未指定开发团队，macOS 为本地签名。

Debug 仅增加 `NSAllowsLocalNetworking = YES`，Release 没有 ATS 放宽项；两者均没有 `NSAllowsArbitraryLoads`。macOS entitlement 仅为 App Sandbox、出站网络和用户选择文件只读访问。

## 修复的草稿问题

- 只剥离完整 `/api/v1` 后缀，保留恰好名为 `/api` 的反向代理路径前缀。
- 本机 HTTP 例外仅接受 localhost、IPv6 loopback 和合法的 127 段 IPv4，不再误收 `127.evil.test` 等域名。
- 拒绝超范围端口；`ServerEndpoint(root:)` 也执行规范化与校验，因此该初始化器现在需要 `try`。
- 连接检查引入版本标识，清除令牌、更换配置或报告 401 后，旧检查不能覆盖新状态；加载设置时清除已不存在的旧地址。
- Problem Details 补全 instance 字段；URLProtocol 桩增加会话清理和独立测试夹具。

## 本次新增或修改文件

修改既有草稿（4 个）：

- `clients/apple/Sources/MyRSSKit/APIError.swift`
- `clients/apple/Sources/MyRSSKit/ConnectionModel.swift`
- `clients/apple/Sources/MyRSSKit/ServerEndpoint.swift`
- `clients/apple/Tests/MyRSSKitTests/StubURLProtocol.swift`

新增（13 个）：

- `clients/apple/Tests/MyRSSKitTests/APIClientTests.swift`
- `clients/apple/Tests/MyRSSKitTests/APIErrorTests.swift`
- `clients/apple/Tests/MyRSSKitTests/CodingTests.swift`
- `clients/apple/Tests/MyRSSKitTests/ConnectionModelTests.swift`
- `clients/apple/Tests/MyRSSKitTests/EndpointTests.swift`
- `clients/apple/MyRSS.xcodeproj/project.pbxproj`
- `clients/apple/MyRSS.xcodeproj/xcshareddata/xcschemes/MyRSS.xcscheme`
- `clients/apple/Configuration/Info-Debug.plist`
- `clients/apple/Configuration/Info-Release.plist`
- `clients/apple/Configuration/MyRSS.entitlements`
- `clients/apple/scripts/build.sh`
- `clients/apple/README.md`
- `clients/apple/VALIDATION.md`

协调者提供的其他草稿保持原样；Git 中原有草稿本来就是未跟踪文件，因此 `git status` 会把它们与本次新增文件一起列为 `??`。

## 尚未验证

本机只有 Command Line Tools，没有 Xcode.app、iOS SDK 或 Simulator；CLT 的 SwiftPM manifest 链接损坏，SwiftUI 的 `@State` 宏插件不可用。因此本次没有验证 MyRSSUI/App 编译、Xcode 是否能打开/解析/构建该工程、macOS App 启动与界面、iOS Simulator 编译/启动、真机签名、ATS/沙盒运行行为或真实 Keychain 存储。

没有运行 xcodebuild、simctl、SwiftPM 构建或测试，没有安装 Xcode、执行 sudo、修改 xcode-select 或替换 `@State`。工程与 plist 的静态校验不能代替完整 Xcode 构建；这些验证仍须在有完整 Xcode 的 Mac 上完成。真实服务联调也尚未进行。

## 补充验证（2026-11-02，安装 Xcode 后）

上面“尚未验证”部分记录的是初次验收时的状态。安装 Xcode 27.2（27B52）后补充了以下验证：

- macOS 构建：`xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/myrss-dd build` 结果为 `BUILD SUCCEEDED`。唯一的 warning 来自 appintentsmetadataprocessor（“no AppIntents.framework dependency found”），与本工程代码无关。MyRSSUI 与 App 已由 Xcode 完整编译。
- 签名中的 entitlements 只有 app-sandbox、network.client、files.user-selected.read-only。
- macOS App 已启动。用户在连接设置中填写 `https://api.yuweijie101.top` 和自己生成的令牌后，界面显示“已连接”，这是对真实服务端的 /health/live、/health/ready、/api/v1/me 检查。令牌由用户直接输入，没有经过协调者或日志。
- 存储位置：令牌在登录钥匙串中（service `app.myrss.api-token`，account `default`），沙盒 UserDefaults 只有 `myrss.serverURL`，没有令牌。
- 仍未验证：iOS Simulator 构建与运行（运行时下载中）、iPhone 真机。

# 阶段 2 验收记录

验证日期：2026-11-02。基线分支 `feat/apple-client`，基线 HEAD `ad8e7e1`；本阶段只修改 `clients/apple/`，未提交、推送或切换分支。环境为 macOS arm64、Xcode 27.2（27B52）、Apple Swift 6.4.2、macOS 27.2 SDK，部署目标继续为 macOS 14 / iOS 17。

## 已实现

- MyRSSKit 增加分组 CRUD、订阅 CRUD 与全量分页、OPML multipart 导入、刷新任务、任务查询和子项全量分页端点。Problem Details 解析顶层 `subscription_id`，常见业务 code 映射为中文。
- multipart 使用随机 boundary、CRLF、`file` 字段、`application/xml`；文件名转义引号、换行和反斜杠。内存上传与文件读取都在本地拒绝超过 5 MiB 的内容，读取系统选择文件后释放 security-scoped 访问。
- `LibraryModel` 保存分组树与订阅状态；写入成功采用服务端返回值，失败保留原状态。分页失败保留已读页并可重新加载，PATCH 只发送变化字段，移出分组发送 null。
- `JobPoller` 每个任务 ID 只有一个轮询 Task，首次采用 JobRef 间隔，随后采用 Job 间隔；缺省 / 非正数为 2 秒。未知状态继续，网络错误按 2 / 4 / 8 / 16 / 30 秒退避，恢复后重置，429 遵循 Retry-After，404 / 401 结束并显示相应状态。取消后不再请求，始终保留最近快照。
- `JobsModel` 为新导入 / 刷新创建新幂等键，网络和手动重试复用原请求与键，提交操作的 429 重试也等待 Retry-After。导入结束后自动跟踪 `refresh_job_id`，任务结束自动重载订阅并读取逐项结果。
- MyRSSUI 用订阅界面替换阶段 1 占位：Mac NavigationSplitView 侧栏树，iPhone NavigationStack，中文工具栏、编辑 / 移动 / 暂停 / 恢复 / 刷新 / 删除菜单及滑动操作、删除确认、系统 OPML 文件选择和任务面板。可选择后台继续，关闭面板或界面会停止相应查询；服务端任务不会取消。文章显示后续版本占位，正常运行无 Preview / 假数据回退。

## 自动化测试

实际使用 SwiftPM，无需回退到脚本或 xcodebuild test：

```sh
swift test --package-path clients/apple
```

退出码 0，汇总：

```text
✔ Test run with 62 tests in 9 suites passed after 0.025 seconds.
```

结果为 **62 通过，0 失败**，测试编译无 warning。完整输出：`/tmp/myrss-phase2-test.log`。沿用阶段 1 的 36 项测试，新增 26 项测试，覆盖：

- multipart 完整字节结构、boundary 随机性、文件名转义、CRLF、Content-Type / Content-Disposition、恰好 5 MiB 可读取与更大文件本地拒绝。
- 导入自动重试复用 multipart 与幂等键；刷新全量 `{}` / 指定 `subscription_ids`；新导入 / 刷新键不同，手动网络重试复用键，提交 429 等待 Retry-After。
- queued → running → succeeded、partial_failed / failed 终止、未知状态继续、null / 非正间隔默认值、恢复时采用快照间隔、网络退避上限与恢复重置、429、404、401 回调、重复启动去重及取消后零请求。
- 订阅游标与筛选参数、全量分页、分页中途失败保留内容与重试；删除非空分组 / 分组环错误保留原状态；PATCH 最小字段与 `group_id:null`；服务端返回值更新、新建 / 删除和重复订阅 ID。
- 导入终态自动跟踪首次刷新、两次终态触发重新加载订阅、子项分页、无效项错误信息及子项分页失败保留内容。

全部 HTTP 使用隔离 URLProtocol、假地址与假令牌，连接测试使用内存令牌存储与隔离 UserDefaults。轮询测试注入 sleep / 时钟，没有真实等待轮询或退避秒数；取消测试只启动可立即取消的长 sleep。没有读取、打印、删除或修改真实 Keychain 项，没有调用真实服务端写接口，也没有启动会自动读取已保存配置的 App。

## 构建

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/myrss-dd build
```

退出码 0，`** BUILD SUCCEEDED **`。MyRSSKit、MyRSSUI 和 App 均完成编译；完整输出为 `/tmp/myrss-phase2-macos-build.log`。唯一 warning：

```text
appintentsmetadataprocessor: warning: Metadata extraction skipped, no AppIntents.framework dependency found
```

无 Swift 编译警告或错误。

阶段开始运行：

```sh
xcrun simctl list runtimes
```

输出仅为 `== Runtimes ==`，没有 iOS 运行时。因此 **iOS Simulator 运行时未安装，未验证构建与运行**；未自行下载运行时。iOS 导航与滑动操作代码已实现，但 macOS 构建不覆盖 iOS 条件编译分支。

## 未验证的交互

本阶段没有启动 macOS App 或进行真实服务联调；未验证真实订阅列表、增删改操作、系统文件选择器和沙盒授权、实际任务后台 / 关闭交互、401 弹出设置、暗色模式 / 动态字体 / VoiceOver 的运行效果。上述界面与文件访问实现已通过 macOS 编译，自动化证据仅限列出的模型、网络桩与本地测试文件读取，不等同于端到端 UI 验收。文章列表 / 阅读属于阶段 3，调度属于后续阶段。

## 本阶段文件

修改（5 个）：

- `clients/apple/Sources/MyRSSKit/APIError.swift`
- `clients/apple/Sources/MyRSSKit/Models.swift`
- `clients/apple/Sources/MyRSSUI/RootView.swift`
- `clients/apple/README.md`
- `clients/apple/VALIDATION.md`

新增（13 个）：

- `clients/apple/Sources/MyRSSKit/Endpoints+Subscriptions.swift`
- `clients/apple/Sources/MyRSSKit/Endpoints+Jobs.swift`
- `clients/apple/Sources/MyRSSKit/Multipart.swift`
- `clients/apple/Sources/MyRSSKit/LibraryModel.swift`
- `clients/apple/Sources/MyRSSKit/JobPoller.swift`
- `clients/apple/Sources/MyRSSKit/JobsModel.swift`
- `clients/apple/Sources/MyRSSUI/LibraryView.swift`
- `clients/apple/Sources/MyRSSUI/LibraryEditorView.swift`
- `clients/apple/Sources/MyRSSUI/JobsView.swift`
- `clients/apple/Tests/MyRSSKitTests/MultipartTests.swift`
- `clients/apple/Tests/MyRSSKitTests/LibraryTests.swift`
- `clients/apple/Tests/MyRSSKitTests/JobPollerTests.swift`
- `clients/apple/Tests/MyRSSKitTests/JobsModelTests.swift`

# 阶段 3 验收记录

验证日期：2026-11-02。基线分支 `feat/apple-client`，基线 HEAD `959c1e9`；本阶段只修改 `clients/apple/`，没有提交、推送、reset、clean 或切换分支。环境为 macOS arm64、Xcode 27.2（27B52）、Apple Swift 6.4.2；iOS 27.2 Simulator 运行时（24B8117）已安装，部署目标继续为 macOS 14 / iOS 17。

## 已实现

- 增加文章列表、详情和状态 PATCH 端点。`ArticleScope` 的互斥枚举保证订阅和分组筛选不会同时发送；仅未读发送 `is_read=false`，收藏发送 `is_starred=true`，全部订阅不发送范围筛选。
- `ArticlesModel` 使用可取消 Task 与 revision 管理列表请求。切换筛选立即清空列表和游标；晚完成的旧请求不能覆盖当前筛选。刷新保留已展示内容并从第一页读取，分页只使用当前筛选的游标，重复并发加载只发一个请求，末页停止，分页失败原位重试，`400 invalid_cursor` 自动重新查询第一页。
- 空列表、超时、401、404 和 429 均有中文状态。错误不会用加载遮罩盖住已有文章；429 显示 Retry-After 秒数，列表、详情和状态重试不会早于该时间发送。
- 列表与详情共享文章状态。已读 / 收藏先乐观更新，随后采用服务端返回的两个状态；同一文章串行写入，尚未提交的操作叠加显示，最后一次响应确定最终状态。失败移除对应乐观修改；超时、网络错误、5xx 或响应解码不确定时额外读取详情核对服务端状态，之后才处理下一笔写入。
- 已读变化本地调整 LibraryModel 的订阅未读数，服务端确认或失败回滚也相应调整；已退订收藏文章的 `subscription_id=null` 不调整订阅计数。仅未读列表中标记已读不会立即移除行，下一次刷新才更新结果集合。
- `ArticleDetailModel` 读取详情后自动提交 `is_read=true`，自动已读失败保留正文并显示可重试的错误；404 明确显示“文章不存在或已无权访问”。列表 / 详情在写入之前启动的读取不能覆盖已确认的新状态。
- macOS 为侧栏 / 文章列表 / 阅读详情三栏，iOS 为 NavigationStack 三层导航。提供收藏入口、仅未读开关、自动翻页、下拉刷新、前台重新查询、已读 / 收藏菜单与 iOS 滑动操作。行中显示来源、时间、摘要和状态；发布日期为空时标注“首次收录”。
- 阅读器显示标题、作者、来源、日期和状态按钮；按钮在窄宽度或大字体下可纵向排列。HTML 使用 WKWebView，`allowsContentJavaScript=false`、`loadHTMLString` 的 `baseURL=nil`、非持久 websiteDataStore，CSP 为 `default-src 'none'; img-src https: data:; style-src 'unsafe-inline'`。只放行初始 about:blank 主框架文档导航，用户点击的 http / https 链接通过系统 openURL 打开，其他导航取消。CSS 适配深浅色、动态字号、阅读宽度和图片最大宽度；无 HTML 时使用原生纯文本，无正文时明确提示，原文地址缺失时禁用打开按钮。

## 自动化测试

```sh
swift test --package-path clients/apple
```

最终退出码 **0**，测试编译无 warning，完整日志 `/tmp/myrss-phase3-test.log`；最终汇总行：

```text
✔ Test run with 89 tests in 11 suites passed after 0.042 seconds.
```

结果为 **89 通过，0 失败**，较阶段 2 新增 27 项测试。新增测试覆盖：

- 全部 / 订阅 / 分组 / 收藏的查询映射，互斥范围筛选、仅未读、游标转义、默认与指定 limit。
- 连续跟随游标直到 null；并发 loadMore 去重；切换筛选立即清空列表与游标、取消旧分页且旧完成不能改写新结果；分页失败保留内容并复用游标重试；失效游标从第一页重载；普通刷新保留当前内容且不复用旧游标。
- PATCH 仅发送修改字段；乐观状态可在响应之前观察，服务端返回不同状态时以返回值为准；失败回滚并重试，未读数先减 / 撤销 / 再次提交，标记未读加回，相同已读值不重复计数；未读行刷新前保留；null 订阅不计数。
- 同一文章连续读写串行提交，读与收藏并发、同字段后续失败恢复前次确认值；请求超时后重新读取已提交状态；排队的写入也遵循 Retry-After。
- 详情可空 HTML / 文本 / 订阅 / 发布时间 / 作者解码，打开时自动发送绝对已读 PATCH，自动已读失败可见且可重试，404 精确文案，401 将已连接的内存连接模型转为令牌失效。
- 写入前启动的列表读取不能覆盖已确认状态；HTML 的 CSP、字体、主题、阅读宽度和图片样式；仅初始 about:blank 主框架放行，用户网页链接交给系统浏览器，脚本 / data / file / mailto / 非初始空白导航取消。

HTTP 全部使用隔离的 URLProtocol 桩、假地址和假令牌；异步 URLProtocol 用 gate 暂停响应以验证并发与中间状态，不使用真实服务。连接路由测试使用 InMemoryTokenStore 与独立 UserDefaults suite。没有读取、打印、修改或删除真实 Keychain 项，没有启动 App，也没有访问用户已保存的服务配置。

开发中测试曾发现失效游标重载会取消它自己创建的新请求；现已在建立新的第一页请求前释放旧任务引用，该行为由实际分页测试覆盖并通过。最终测试日志对应修复后的版本。

## 两端构建与 warning 列表

macOS：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/myrss-dd build
```

退出码 **0**，`** BUILD SUCCEEDED **`；日志 `/tmp/myrss-phase3-macos-build.log`。

iOS Simulator：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=NO build
```

退出码 **0**，`** BUILD SUCCEEDED **`；日志 `/tmp/myrss-phase3-ios-build.log`。两端均完整编译 MyRSSKit、MyRSSUI 与 App；Simulator 构建覆盖 iOS 条件编译分支。

每端均只有以下 **1 条 warning**，无 Swift 编译 warning 或 error：

```text
appintentsmetadataprocessor: warning: Metadata extraction skipped, no AppIntents.framework dependency found
```

`git diff --check` 通过。构建与测试没有启动 App，编译成功不代表完成界面交互或真实服务验收。

## 未验证的界面交互

未运行 macOS App 或 iOS Simulator 中的 App，未进行真实服务联调。侧栏选中与三栏联动、iPhone 导航 / 滑动、实际滚动触底和下拉刷新、前后台切换、WebKit 初始文档呈现与外部浏览器跳转、正文空值回退、暗色模式 / 大字号 / VoiceOver 的实际效果仍需人工检查。安全策略的自动化证据是 HTML 生成与导航决策的纯函数测试；JavaScript 配置和 WKWebView 接线已由两端编译验证，尚未通过运行时界面测试验证。没有把模型桩测试或构建描述为端到端 UI 验收。

## 本阶段文件

修改（5 个）：

- `clients/apple/Sources/MyRSSKit/Models.swift`
- `clients/apple/Sources/MyRSSKit/LibraryModel.swift`
- `clients/apple/Sources/MyRSSUI/LibraryView.swift`
- `clients/apple/README.md`
- `clients/apple/VALIDATION.md`

新增（10 个）：

- `clients/apple/Sources/MyRSSKit/Endpoints+Articles.swift`
- `clients/apple/Sources/MyRSSKit/ArticlesModel.swift`
- `clients/apple/Sources/MyRSSKit/ArticleDetailModel.swift`
- `clients/apple/Sources/MyRSSKit/ArticleHTML.swift`
- `clients/apple/Sources/MyRSSUI/ArticlesView.swift`
- `clients/apple/Sources/MyRSSUI/ArticleReaderView.swift`
- `clients/apple/Sources/MyRSSUI/ArticleWebView.swift`
- `clients/apple/Tests/MyRSSKitTests/ArticleTestSupport.swift`
- `clients/apple/Tests/MyRSSKitTests/ArticlesTests.swift`
- `clients/apple/Tests/MyRSSKitTests/ArticleDetailTests.swift`

# 阶段 3 用户试用反馈改进

验证日期：2026-11-02。基线为 `feat/apple-client` / `25969c8`。本次仅修改 `clients/apple/`，没有 commit、push、reset、clean 或切换分支；未启动 App，未读取真实 Keychain，未访问真实服务。测试使用 URLProtocol 桩、假地址、假令牌、InMemoryTokenStore 和独立 UserDefaults suite。

## 阅读区与自动加载检查

- 已确认 `ArticleListView.task(id: scope)` 会在范围变化时自动调用 `setFilter`，首次默认筛选也会加载，不需要点击刷新。原来每次切回都清空重取的原因在 `ArticlesModel.setFilter`，现已改为恢复筛选缓存；前台恢复使用相同的过期检查，手动刷新及下拉刷新仍强制请求第一页。
- 新增纯函数 `ArticleContent.isSummaryOnly`：非空文本去除空白后等于摘要或包含于摘要、HTML 去标签及常见实体解码后等于摘要，或不超过 500 字符且以 `...` / `…` 结尾时，显示“此订阅源只提供摘要”。优先检查实际使用的 HTML；存在完整 HTML 时，不会仅因 `content_text` 是摘要就误判。空正文不推断订阅源能力，继续显示无正文提示。
- 摘要正文只显示一次，提示下方提供 `.borderedProminent` 大号“打开原文”按钮；HTML 保留原始链接结构，不会为了比较摘要而改写或转成纯文本。原文地址无效时按钮禁用。
- 统一标题、元数据、操作区、正文、错误和摘要提示的阅读列：最大内容宽度 736，左右边距 20；标题/元数据/操作间距 16，元数据行间距 6，原生正文区间距 24。元数据使用统一的次要文字样式，按钮在窄宽度下纵向排列。
- 一并修复原生正文与标题阅读列未对齐、HTML 首尾默认段落空隙不一致、列表缩进/项目间距、宽表格溢出的显示问题。原生文本的标题和正文共同滚动；HTML 保留 WebKit 正文滚动区。Hacker News 这类链接正文保持可点击链接、列表与长 URL 换行，宽表格可横向滚动；不增加 JavaScript 或放宽原有 CSP/导航策略。

## 内存缓存与状态

- 按完整 `ArticleFilter`（范围和仅未读）保存文章 ID 集合、游标、第一页加载时间与使用顺序；文章字段由共享存储提供。最多保留最近 20 个筛选、每个筛选最多 500 篇，达到单筛选上限后停止继续分页；淘汰条目时也回收不再被其他筛选、详情或待完成写入引用的文章和状态数据。
- 切回 60 秒内的缓存不发列表请求，立即恢复所有已加载页及游标。过期或手动刷新时保留文章并显示行内“正在更新文章…”，请求不带游标；成功后原子替换为新第一页及其游标，分页继续使用新游标。失败保留缓存、恢复原游标并显示行内错误，错误的重试仍从第一页开始。
- 取消刷新时恢复缓存游标，避免返回同一范围后无法继续分页；切换范围和取消后的旧请求不能覆盖当前筛选。原有单次 loadMore、重复游标保护、invalid_cursor 重载与 Retry-After 行为继续通过测试。
- 详情缓存最多保留最近 50 篇，命中后构造详情模型即可显示且不重复 GET；仍沿用原行为，发送绝对 `is_read=true`（包括缓存文章尚未已读的情况）。已读、收藏、服务端确认值与失败回滚同步到共享文章和缓存详情；每个筛选中的结果成员仍在下一次刷新时重新计算。
- `ConnectionModel` 通过弱引用通知已注册模型；重建连接、更换令牌、清除令牌或连接状态变为 401 时清空所有文章/详情缓存。文章模型自身在列表、详情或写入收到 401 时也清空。缓存代际和取消检查阻止旧详情/写入响应回填；清空时还撤销未确认已读操作对订阅未读数的乐观调整。
- 缓存只存在于内存，没有磁盘持久化或离线写入队列。

## 自动化验证

最终版本执行：

```sh
swift test --package-path clients/apple
```

退出码 **0**，无编译 warning，汇总行：

```text
✔ Test run with 106 tests in 13 suites passed after 0.032 seconds.
```

完整日志：`/tmp/myrss-phase3-feedback-test.log`。较阶段 3 基线增加 17 项测试声明；参数化用例另外覆盖多种状态写入、401 来源、连接变更和摘要输入。行为覆盖：

- A → B → A 缓存命中零额外请求、恢复多页与游标、仅未读是独立缓存键、默认筛选自动加载，以及切回缓存后丢弃 B 的晚响应。
- 注入时钟推进 61 秒，观察旧文章在刷新请求挂起时仍可见；成功替换第一页、随后 loadMore 只使用新游标；手动刷新失败保留文章、游标和错误，重试请求第一页。
- 筛选与详情 LRU 淘汰、淘汰后重取、共享文章存储回收、单筛选篇数上限，以及取消刷新后保留分页能力。
- 跨筛选及详情的乐观已读/收藏、失败回滚、确认状态；详情重开立即有内容、GET 不重复但仍发已读 PATCH，详情收藏状态与列表一致。
- 列表/详情/写入 401、更换地址/令牌、清除令牌和连接级 401 清空缓存；旧详情与写入完成后不能回填；401 写入撤销未读数的乐观修改。
- 正文与摘要相等、忽略空白、正文包含于摘要、HTML 去标签与实体、短省略文本、真实全文、HTML 全文优先、链接列表、null/空正文和长正文结尾省略号。

## 两端构建

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/myrss-feedback-macos-dd build

xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-feedback-ios-dd CODE_SIGNING_ALLOWED=NO build
```

macOS 与 iOS Simulator 均退出 **0**，结果均为 `** BUILD SUCCEEDED **`，覆盖 MyRSSKit、MyRSSUI 与 App。完整日志分别为 `/tmp/myrss-phase3-feedback-macos-build.log`、`/tmp/myrss-phase3-feedback-ios-build.log`；每端只有原有的 AppIntents 元数据提示，无 Swift warning/error：

```text
appintentsmetadataprocessor: warning: Metadata extraction skipped, no AppIntents.framework dependency found
```

`git diff --check` 通过。没有运行 App 或 Simulator App，未作真实服务端或运行时 UI 验收；Python Blog 摘要提示、Hacker News 链接正文、窄窗口/大字体、WebKit 呈现和系统浏览器跳转仍需协调者人工试用。这里的布局说明是实现与两端编译检查结果，不作为截图或端到端 UI 验证的替代。

## 修改文件

- `clients/apple/Sources/MyRSSKit/ArticleContent.swift`（新增）
- `clients/apple/Sources/MyRSSKit/ArticleDetailModel.swift`
- `clients/apple/Sources/MyRSSKit/ArticleHTML.swift`
- `clients/apple/Sources/MyRSSKit/ArticlesModel.swift`
- `clients/apple/Sources/MyRSSKit/ConnectionModel.swift`
- `clients/apple/Sources/MyRSSUI/ArticleReaderView.swift`
- `clients/apple/Sources/MyRSSUI/ArticlesView.swift`
- `clients/apple/Sources/MyRSSUI/LibraryView.swift`
- `clients/apple/Tests/MyRSSKitTests/ArticleCacheTests.swift`（新增）
- `clients/apple/Tests/MyRSSKitTests/ArticleContentTests.swift`（新增）
- `clients/apple/Tests/MyRSSKitTests/ArticleDetailTests.swift`
- `clients/apple/VALIDATION.md`


# 阶段 4 验收记录（2026-11-02）

起始分支 `feat/apple-client`，HEAD `5ea88b2`；本轮仅修改 `clients/apple/` 与新增的 `docs/apple-client-running.md`，没有修改服务端、HTTP 文档或 contracts，没有 commit / push / reset / clean / 切换分支。

## 实现范围

- 沿用 `ScheduleSettings` / `ScheduleSettingsPatch`，新增 GET / PATCH settings 端点与 `@MainActor @Observable SettingsModel`。加载当前值、编辑草稿、差异 PATCH、保存中 / 成功 / 失败状态均由模型管理。空差异不发请求；失败保留草稿，成功采用服务端完整返回值。
- 时间严格校验 ASCII `HH:mm` 和 00:00–23:59；时区用 `TimeZone(identifier:)` 预检，支持 `knownTimeZoneIdentifiers` 搜索与设备时区建议。422 按 problem.code 与 errors.field 显示中文，包含服务端 body 级 validation_error，服务端校验优先。
- macOS Settings 场景与 iPhone 设置提供连接、调度页签，并解释“下一次按每日时间自动刷新，不会立即刷新”。
- 统一 `RequestControl` 在所有端点及底层网络重试之前检查离线、令牌失效和 Retry-After；任一端点 401 都通知当前 ConnectionModel，旧连接的晚到响应不会使新身份失效。新令牌重建客户端并恢复数据加载。500 / 503 使用固定中文提示，不显示服务端内部 detail。
- `RecoveryModel` 共用前台 / 网络恢复流程，连接检查可加入正在进行的检查，随后刷新订阅、按缓存期限刷新当前文章筛选并恢复未完成轮询；后台与离线暂停轮询，保留最后快照和未完成 ID。`NWPathMonitor` 提供实际网络变化通知。保留任务 429 截止时间，暂停后重新跟踪也不会提前请求。
- 离线使用不遮挡内容的顶部提示；429 在错误提示 / 连接设置 / 编辑保存等位置显示或遵守倒计时，相关重试在等待期间禁用，到期恢复。文件选择、表单、文章、任务查询和连接错误提供重试入口；失败任务可重新执行，保留原请求目标并使用新的幂等键。
- 新增中文运行文档，README 链接并精简重复的环境、构建、令牌和隧道说明。

## 自动化测试（模型与 HTTP 桩）

```sh
swift test --package-path clients/apple
```

最终退出码 **0**，没有 Swift 编译 warning，日志 `/tmp/myrss-phase4-test.log`，最终汇总行：

```text
✔ Test run with 119 tests in 15 suites passed after 0.057 seconds.
```

本轮新增 / 更新测试验证实际请求与状态：

- settings 的 GET / PATCH 路径、只发送变动字段、不发送 null、布尔 false 不被省略、无改动时不请求、服务端成功快照覆盖草稿。
- 服务端拒绝 Foundation 接受的时区：invalid_timezone、带字段的 validation_error、body 级 validation_error 均保留草稿、显示中文，并能重试保存。
- HH:mm 的 00:00 / 23:59 等边界，以及 24:00、23:60、缺位、前后空白、全角数字等无效输入；非法本地时区不发 PATCH；搜索包含设备可用的 IANA 条目。
- 前台与联网恢复确实请求健康 / 身份、订阅列表，并只在过期时重新查询当前分组 + 未读筛选；重复恢复信号合并。离线手动触发多个模型也没有新增 HTTP 请求，已有文章保留，加载状态结束。
- 未完成任务在后台 / 离线暂停；前台仍离线时不请求，网络恢复后继续原任务直到终态。验证结果加载完成后停止轮询。
- settings、订阅、文章列表、详情、刷新提交、任务轮询及任务子项 7 条请求路径的 401 都令当前连接失效；换假令牌后新客户端能重新加载订阅。旧身份在 401 后不继续发送请求。
- 已接受任务的重新执行保留原目标与正文，但产生新幂等键，与丢失响应后的原请求重试区分。
- 429 真实 HTTP 响应驱动倒计时，跨模型重试被拦截；推进可控时钟后剩余秒数由 19 → 1 → 0，到期可重试并复用原幂等键；其他模型同样在截止时间前没有新增 HTTP 请求。

测试全部使用 URLProtocol 桩、假地址 / 假令牌、独立 UserDefaults suite 与 InMemoryTokenStore。没有真实服务请求，也没有访问用户 macOS 钥匙串。初轮失败包括旧测试仍期待 429 点击后内部等待、旧身份 401 后可直接重用，以及终态与完成结果读取之间的异步时点；已调整为本阶段要求并重新全量通过，最终日志为修正后结果。

## 构建验证

macOS：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/myrss-dd build
```

退出码 **0**，`** BUILD SUCCEEDED **`；日志 `/tmp/myrss-phase4-macos-build.log`。

iOS Simulator：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=NO build
```

退出码 **0**，`** BUILD SUCCEEDED **`；日志 `/tmp/myrss-phase4-ios-build.log`。两端均编译 MyRSSKit、MyRSSUI、App，覆盖 iOS / macOS 的条件分支；最低部署目标 macOS 14 / iOS 17。

Xcode 27.2（27B52），Swift 6.4.2，iOS 27.2 运行时。两端都有一条工具 warning：`Metadata extraction skipped, no AppIntents.framework dependency found`；macOS 另有 `Using the first of multiple matching destinations`（同一 Mac 的 arm64 / x86_64 候选）。没有 Swift 编译 warning / error。`git diff --check` 通过。

## Simulator 实际启动与截图

设备：**iPhone 18 Pro**，iOS 27.2，UDID **C52EAB40-FFC8-4B53-A745-E24A8C64F8A9**。

先以 `xcrun simctl boot` 和 `bootstatus -b` 完成首次启动迁移。初次安装无签名构建发现钥匙串读取返回 -34018（缺少授权），没有修改 TokenStore 或回退到内存存储；随后使用 Xcode 的 Simulator 本地签名方式构建：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug \
  -destination 'platform=iOS Simulator,id=C52EAB40-FFC8-4B53-A745-E24A8C64F8A9' \
  -derivedDataPath /tmp/myrss-sim-run \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
```

退出码 **0**，`** BUILD SUCCEEDED **`，日志 `/tmp/myrss-phase4-ios-run-build.log`；Xcode 为 Simulator 生成模拟 application-identifier，并使用本地签名，不需要真实开发团队或发布证书。

最终安装、启动与截图命令：

```sh
xcrun simctl install C52EAB40-FFC8-4B53-A745-E24A8C64F8A9 \
  /tmp/myrss-sim-run/Build/Products/Debug-iphonesimulator/MyRSS.app
xcrun simctl launch C52EAB40-FFC8-4B53-A745-E24A8C64F8A9 app.myrss.client
xcrun simctl io C52EAB40-FFC8-4B53-A745-E24A8C64F8A9 screenshot \
  /tmp/myrss-evidence/phase4-iphone-connection.png
```

截图位于 **`/tmp/myrss-evidence/phase4-iphone-connection.png`**（1206 × 2622 PNG，不提交）；已打开图片检查：标题“连接设置”，地址与令牌均为空，“测试连接” / “保存”禁用，当前状态“尚未配置”，没有钥匙串错误。仅启动并观察无令牌连接界面，未填写真实或假令牌，未访问任何真实服务。模拟器保持运行。

## 验证边界与剩余界面交互

本轮没有启动用户已连接真实服务的 macOS App，没有读取、打印、写入或删除该 App 的钥匙串条目。macOS 证据限于构建；iOS 运行证据限于上述无令牌连接设置截图。没有把模型桩测试当作 App UI 端到端验收。

调度页签 / 时区搜索的点击、真实保存与 422 文案呈现、系统前后台与 NWPathMonitor 通知的实际触发、离线提示与重试按钮倒计时的运行时呈现，以及已连接后的订阅 / 文章 / 任务完整界面、深浅色 / 大字号 / VoiceOver、真机签名和真实服务闭环仍未验证。其模型行为已有自动化覆盖，界面与系统接线由两端编译验证；此限制与禁止使用真实令牌 / 服务的约束一致。

## 本轮新增 / 修改文件

合计 **27 个**（新增 8 个，修改 19 个）：

- `clients/apple/App/MyRSSApp.swift`（修改）
- `clients/apple/README.md`（修改）
- `clients/apple/Sources/MyRSSKit/APIClient.swift`（修改）
- `clients/apple/Sources/MyRSSKit/APIError.swift`（修改）
- `clients/apple/Sources/MyRSSKit/ConnectionModel.swift`（修改）
- `clients/apple/Sources/MyRSSKit/Endpoints+Settings.swift`（新增）
- `clients/apple/Sources/MyRSSKit/JobPoller.swift`（修改）
- `clients/apple/Sources/MyRSSKit/JobsModel.swift`（修改）
- `clients/apple/Sources/MyRSSKit/RecoveryModel.swift`（新增）
- `clients/apple/Sources/MyRSSKit/RequestControl.swift`（新增）
- `clients/apple/Sources/MyRSSKit/SettingsModel.swift`（新增）
- `clients/apple/Sources/MyRSSUI/AppSettingsView.swift`（新增）
- `clients/apple/Sources/MyRSSUI/ArticleReaderView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/ArticlesView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/ConnectionSettingsView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/JobsView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/LibraryEditorView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/LibraryView.swift`（修改）
- `clients/apple/Sources/MyRSSUI/RootView.swift`（修改）
- `clients/apple/Tests/MyRSSKitTests/ArticleCacheTests.swift`（修改）
- `clients/apple/Tests/MyRSSKitTests/ConnectionModelTests.swift`（修改）
- `clients/apple/Tests/MyRSSKitTests/JobsModelTests.swift`（修改）
- `clients/apple/Tests/MyRSSKitTests/RecoveryTests.swift`（新增）
- `clients/apple/Tests/MyRSSKitTests/SettingsTests.swift`（新增）
- `clients/apple/Tests/MyRSSKitTests/StubURLProtocol.swift`（修改）
- `clients/apple/VALIDATION.md`（修改）
- `docs/apple-client-running.md`（新增）

## macOS 窗口尺寸修复（2026-11-02）


基于 `feat/apple-client` / `b3b3191`，2026-11-02。仅修改 `clients/apple/`，未提交或推送。

## 原因与检查结果

- 设置场景在 `App/MyRSSApp.swift` 对内容使用固定的 `560 × 560` frame。SwiftUI 的 Settings 场景默认采用 `contentSize` 策略，会同时根据内容限制窗口的最小和最大尺寸，因此此 frame 将设置窗口锁定。
- `Sources/MyRSSUI/AppSettingsView.swift` 原第 117 行的 `480 × 460` frame 实际属于 `TimezonePicker`，限制的是独立的时区选择 sheet；它不与设置场景的 frame 直接叠加。
- 主窗口的三栏使用 `List`、`ScrollView` 和 `WKWebView`，没有固定整栏高度。`ArticleReaderView` 中唯一的 `fixedSize(horizontal: false, vertical: true)` 仅作用于标题文字，保留以支持标题换行。未发现整栏被该修饰符固定高度的情况。
- 连接和调度页均已使用 `.formStyle(.grouped)`；这是带滚动能力的 Form，无需再嵌套 ScrollView。
- 任务和编辑 sheet 原本仅有最小尺寸；OPML 导入使用系统 `fileImporter`，没有自定义的固定尺寸容器。

依据：[Apple windowResizability 文档](https://developer.apple.com/documentation/swiftui/scene/windowresizability(_:))、[contentMinSize](https://developer.apple.com/documentation/swiftui/windowresizability/contentminsize)、[GroupedFormStyle](https://developer.apple.com/documentation/swiftui/groupedformstyle)。

## 修改

| 文件 | 改动 |
| --- | --- |
| `App/MyRSSApp.swift` | 主场景和设置场景显式采用 `.windowResizability(.contentMinSize)`；删除设置场景的固定 frame，以 defaultSize 提供初始 560 × 560。 |
| `Sources/MyRSSUI/AppSettingsView.swift` | 共享设置内容采用最小 480 × 320、理想 560 × 560、双向无限最大尺寸，窗口与设置 sheet 共用约束；时区 sheet 改为最小 360 × 300、理想 480 × 460、双向无限最大尺寸。 |
| `Sources/MyRSSUI/RootView.swift` | macOS 主内容使用最小 900 × 420、双向无限最大尺寸，允许三栏随窗口伸缩；设置 sheet 删除重复的外层最小尺寸约束，统一使用 AppSettingsView 的约束。 |
| `Sources/MyRSSUI/JobsView.swift` | 保留最小 520 × 420，补充理想 640 × 520 和双向无限最大尺寸。 |
| `Sources/MyRSSUI/LibraryEditorView.swift` | 保留最小 420 × 320，补充理想 480 × 400 和双向无限最大尺寸。 |

所有布局改动均置于 `#if os(macOS)`；iOS 布局修饰符与视图层级不变。

## 测试与构建

环境：Xcode 27.2（27B52），macOS arm64。

```sh
swift test --package-path clients/apple

xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-dd-fix \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build

xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-dd-fix-ios CODE_SIGNING_ALLOWED=NO build

codesign --verify --deep --strict --verbose=2 \
  /tmp/myrss-dd-fix/Build/Products/Debug/MyRSS.app
```

- Swift 测试退出码 0：119 tests，15 suites 全部通过；日志 `/tmp/myrss-fix-swift-test.log`。
- macOS 构建退出码 0：`BUILD SUCCEEDED`；日志 `/tmp/myrss-fix-macos-build.log`。
- iOS Simulator 构建退出码 0：`BUILD SUCCEEDED`；日志 `/tmp/myrss-fix-ios-build.log`。
- macOS 产物 `/tmp/myrss-dd-fix/Build/Products/Debug/MyRSS.app` 为 ad hoc 本地签名；codesign 完整性检查通过，Identifier 为 `app.myrss.client`。
- 两端仅有 AppIntents 元数据提取跳过的工具 warning，没有 Swift 编译 warning 或 error。
- `git diff --check` 通过。未为纯布局 frame 改动添加镜像单元测试。

## 运行时验证边界

本轮未启动验证包，未通过 AppleScript/System Events 操作任何 App 窗口，因此**没有调整前后 size 的运行时证据**。按任务允许的回退条件，仅完成代码修复、测试和构建。

检查发现用户副本仍以 PID `79021` 从 `/private/tmp/myrss-dd/Build/Products/Debug/MyRSS.app/Contents/MacOS/MyRSS` 运行。新包具有相同 bundle ID；独立 derivedDataPath 仅隔离构建产物，不隔离偏好、窗口恢复或钥匙串。原入口的 `.task { connection.load() }` 会无条件读取 `KeychainTokenStore`，其 service 固定为 `app.myrss.api-token`、account 固定为 `default`，仅替换 bundle ID 也无法保证不读取该条目。

因此没有启动第二个普通 App 副本，没有读取钥匙串、连接真实服务、关闭或操作用户进程，也没有覆盖 `/tmp/myrss-dd`。结束检查时 PID `79021` 仍在原路径运行。设置两页缩小后的实际滚动、主窗口三栏随高度变化、以及各 sheet 拖动缩放仍需在用户可安全退出原副本后人工验收，或后续使用专门隔离的内存凭据和网络桩入口验证。

## macOS 主窗口布局回归修复（2026-11-02，152b1f1 后）

基于 `feat/apple-client` / `152b1f1`，仅修改 `clients/apple/`，未提交或推送。以下是本轮记录，取代上一节的运行时验收边界。

### 原因与修复

- `RootView` 新增的同时设置 min/max 的无限 frame，叠加主 `WindowGroup` 的 `contentMinSize`，改变了三栏原生导航容器接收的内容尺寸约束；主窗口三栏顶部出现遮挡，阅读头被推出可见区域。保留 `900 × 420` 最小尺寸，去掉无限 max 约束，使用顶部左对齐；主场景恢复默认 resizability。首轮真实 App 验证中侧栏首项、文章首行与阅读头均恢复。
- 缩小真实窗口时额外发现 `WKWebView` 的当前 native frame 参与 SwiftUI 默认尺寸测量，阅读正文会撑住旧高度，底部摘要提示被推出窗口，部分尺寸变化后窗口反弹。仅为 macOS 的 `HTMLWebView: NSViewRepresentable` 实现 `sizeThatFits`，让滚动 viewport 采用 SwiftUI 提议尺寸；HTML 内容仍由 WebKit 内部滚动。
- `ArticleReaderView` 的标题 `fixedSize(horizontal: false, vertical: true)` 仅保证文字换行；标题、作者、来源、日期和三个动作的视图结构不变。未用顶部 padding 或隐藏内容来掩盖布局问题。
- 设置场景继续保留 `contentMinSize`，设置 / 时区 / 任务 / 编辑页的可变高度约束全部保留。改动均在 macOS 条件分支，iOS 布局和 `UIViewRepresentable` 不变。

修改文件：`App/MyRSSApp.swift`、`Sources/MyRSSUI/RootView.swift`、`Sources/MyRSSUI/ArticleWebView.swift`、本验证记录。

### 最终代码测试与构建

```sh
swift test --package-path clients/apple
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-layout-ios CODE_SIGNING_ALLOWED=NO build
codesign --verify --deep --strict /tmp/myrss-dd/Build/Products/Debug/MyRSS.app
```

- Swift：119 tests / 15 suites 全通过，退出码 0，`/tmp/myrss-layout-swift-test.log`。
- macOS：`BUILD SUCCEEDED`，退出码 0，产物位于用户原路径 `/tmp/myrss-dd/Build/Products/Debug/MyRSS.app`，日志 `/tmp/myrss-layout-macos-build.log`。
- iOS Simulator：`BUILD SUCCEEDED`，退出码 0，日志 `/tmp/myrss-layout-ios-build.log`。
- codesign 完整性验证通过；两端只有 AppIntents 元数据提取跳过 warning，没有 Swift 编译 warning/error。

### 真实 App 操作与证据（最终验收被系统授权阻塞）

已先执行 `orca skills get computer-use` 并遵循当前技能。Orca Computer Use 辅助功能和截图权限均已 granted，截图来自 `orca computer`，均保存于 `/tmp/myrss-evidence/`，不提交。每张截图旁有同名 `.json` 保存可访问性树、窗口尺寸与动作元数据。

已退出用户原 App，再用新构建重启同一路径；首轮 PID 6994，中间轮 PID 14356。App 自己读取已有凭据连接真实服务；没有读取、打印或修改任何钥匙串条目、令牌，也未操作系统的凭据授权对话框。重编译导致 ad hoc 签名变化时出现系统访问确认，由协调者联系用户处理，不能将此阻塞误报为 App UI 验收通过。

| 验收项 | 当前证据 / 状态 |
| --- | --- |
| 顶部布局 | `22-final-main.png`：侧栏“全部订阅”和中栏第一篇完整显示，均在工具栏下方，无红绿灯重叠；“正在加载订阅…”在加载完成后消失。 |
| Hacker News 阅读头 | `26-hn-reader.png`：标题、FacZap、Hacker News、日期、标记未读 / 收藏 / 打开原文三个动作和 Article URL / Comments URL / Points 正文完整显示。 |
| Python Blog 阅读头与摘要 | `01-main-python.png` 和对应 AX 树：标题、Hugo van Kemenade、来源、日期、动作、正文及“此订阅源只提供摘要”已显示；`32-python-reader.png` 暴露缩小窗口后的 WebKit 高度问题，已追加修复，等待最后构建复验。 |
| 缓存往返 | `33-cache-hn.png` / `34-cache-python.png`：两个源首次加载后往返立即出现列表，无全屏加载，也无忙指示器；右栏恢复“选择一篇文章”是既有选中重置行为。 |
| 主窗口缩放 | Orca 拖动已将窗口从 `1073 × 1009` 改为 `1001 × 600`，`27-main-resized.png` / `28-main-resized-stable.png`；中间版暴露 WebKit 高度问题，最后构建待复验。早期角拖动高度不稳定时也用 System Events AXSize 验证，未改用户数据。 |
| 列表底部 / 加载更多 | 受阻：中间版 `35-python-bottom.png` / JSON 滚动条为 1，仅证明滚动到底部；未观测到新增页，因此不能报告分页成功。 |
| 设置 / 时区 / 任务 / 编辑高度 | 受阻：保留全部现有可变高度实现，未取得本轮真实操作证据。 |
| 浏览器源错误 / Hacker News 成功任务 | 受阻：未执行刷新验收，尚未将代码或模型测试等同实际任务验收。 |

最后一次 WebKit 修复构建已完成并重新启动（PID 17241），但系统钥匙串访问确认未解除，App 无可访问窗口，`get-app-state` 持续 `action_timeout`、`list-windows` 持续空数组。已向协调者升级并通过 ask 等待 10 分钟，再恢复等待 1 分钟，均未收到回复；未自动点击系统确认或读取凭据。本次不能报告完整验收成功，最后 WebKit 修复的缩放复验、列表底部分页、设置与 sheet 高度、浏览器源错误和 Hacker News 成功任务仍受阻；需要系统授权解除后由代理继续验证，不将此工作转交用户测试。

## 2026-11-03：macOS 私有文件凭据与布局复验

### 当前结论与运行权限

**文件版 macOS App 已实测冷启动和两次正常退出重启均无钥匙串密码框，真实服务的现有分组、订阅和文章已恢复；完整 UI 验收仍未完成。** 最后一次重编译后桌面已锁屏，不能观察真实窗口，阅读列约束与设置 / sheet 拖动修复尚不可认定通过。本节取代此前「只读 Keychain」和「119 测试 / 构建通过」作为当前验收结论，不改写旧记录。

执行者为新启动的 Mac Codex Worker，Orca 会话 `orca_session_id:964511cb-db86-4d94-b63f-3292e296c126`，任务 `task_b9f733ef9d58`，dispatch `ctx_643a6371cfae`；初始 Codex app-server PID `40362`，本机 Orca runtime `709d2e99-f778-48bd-ac21-3c009ef6dd8a`。未创建子 Agent，也未复用已关闭的旧 Worker。

开发前以运行时权限声明核对 `sandbox_mode=danger-full-access`、`approval_policy=never`，且环境文件系统 unrestricted；只读取 `~/.codex/config.toml` 的权限相关键，其值一致。随后在家目录独立临时文件完成写入、读取、删除，并通过本机 Orca 连通检查，实际均成功；已向协调者发送「新进程 Full Access 已核实」。没有输出配置全文或任何凭据。不能只用配置文件证明实际进程权限；本次同时有运行时声明和实际访问验证。

工作分支 `feat/apple-client`；原有四个未提交文件 `MyRSSApp.swift`、`RootView.swift`、`ArticleWebView.swift`、`VALIDATION.md` 均保留并审核。本轮未提交、推送、切换分支或修改 Python 后端。协调者期间提交开发约定 `e07074afb5b344217d91dc169320d0ea1952033f`，已阅读新增根 AGENTS.md 与 `docs/development.md`，客户端实现仍未暂存，供协调者审阅。

### 凭据机制与最终实现

最初运行包使用 ad hoc 签名、无 Team ID，designated requirement 仅依赖该次构建的 cdhash（初始观察为 `3ade2d36cfb692748df65b9cb2a59a338f7b4499`）。重编译会改变这一身份，与旧通用密码项的访问授权不能稳定复用相符；初始 `ConnectionModel.load()` 又在主线程同步读取 `app.myrss.api-token / default`，授权等待可阻塞启动。没有读取真实令牌或旧项 ACL，因此不能将「每次启动提示」的全部原因断言为已完整证实。

后续用户明确要求先关闭 Mac 钥匙串功能，协调者指定私有文件方案。最终实现如下：

- `PlatformTokenStore` 在 macOS 默认为 `FileTokenStore`，iOS 仍为原有 `KeychainTokenStore`。Mac 的启动、测试、保存、清除均走文件，不自动读取或迁移旧 Keychain 项，也不删除旧项。未把令牌放进 UserDefaults、日志、源码或 Git，服务端 Bearer 认证保留。
- 沙盒实际路径为 `~/Library/Containers/app.myrss.client/Data/Library/Application Support/MyRSS/credentials.json`；格式 `{"version":1,"token":"<设备令牌>"}`。目录 `0700`、文件 `0600`、所有者为当前用户。文件是明文，依赖文件权限与 App Sandbox，**不具备 Keychain 加密保护**。
- 以 Foundation 提供的 Application Support 目录为可信锚点，使用描述符相对的 `openat` / `fstatat` 与 `O_NOFOLLOW` 打开私有目录及文件；拒绝符号链接、硬链接、FIFO 等特殊文件、错误所有者、非 `0600` 文件与无效 / 过大的 JSON。保存使用唯一临时文件、`fsync`、`renameat` 原子替换，正常完成或失败均清理本次临时文件；不会跟随目标链接读写其他文件。
- 并发测试发现原子替换后已打开的旧 inode 可变成 link count 0；读取允许这种仍然私有且完整的已打开 inode，目标路径校验仍拒绝硬链接，避免把合法并发读取误报为权限错误。
- 连接模型异步读取 / 保存 / 清除，存储操作移出 MainActor；加载期间显示进度，先恢复已保存地址，令牌仅在当前进程内缓存。一次 `load()` 幂等，测试与空令牌保存复用缓存；文件错误显示在连接页，可通过修正权限或保存有效令牌恢复。

本轮没有写入或覆盖用户当前有效凭据文件。首次文件版冷启动时文件尚不存在，之后首次重启前文件出现；Worker 未执行保存或注入，因此无法确定创建者。仅检查路径、所有者、权限及时间（birth / mtime 均为本机 `Nov 3 00:08:36 2026`），没有读取文件内容。协调者随后在自己的进程内核对其与预备设备令牌不同，并验证现有凭据 HTTP 200、7 个订阅，决定保留；这是协调者提供的验证结果，不是本 Worker 的 HTTP 联调证据。

此前调查曾安装一个本机代码签名身份 `MyRSS Local Development`（SHA-1 `727E2705C18A975523182B23FA724ECC4675E417`），私钥不可导出、仅授权 `/usr/bin/codesign`，用户域仅信任代码签名用途。后续按指令停止证书研究，相关构建 / 配置脚本未保留，工程最终恢复 ad hoc 签名并不依赖该身份；该本机身份仍存在，未通过可能触发系统授权的删除操作清理。调查的独立合成密码测试项已清理，真实旧密码项保持不变；未代替用户输入系统密码或处理系统授权框。

### 最终测试和双端构建

环境：macOS arm64，Xcode `27.2 (27B52)`，Apple Swift `6.4.2`；部署目标 macOS 14 / iOS 17。

```sh
swift test --package-path clients/apple
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-file-ios CODE_SIGNING_ALLOWED=NO build
codesign --verify --deep --strict /tmp/myrss-dd/Build/Products/Debug/MyRSS.app
```

结果：

- Swift **126 tests / 16 suites 全通过，退出 0**，日志 `/tmp/myrss-file-tests.log`。新增文件存储测试覆盖重新实例化恢复、缺失文件、权限、原子替换 / 删除、符号链接 / 硬链接 / FIFO 拒绝、无效数据不泄漏和 20 个独立实例并发替换；新增连接测试证明慢速存储不阻塞 MainActor、重复 load 与空令牌操作复用一次读取、存储读错后保存恢复以及后台清除。均用假令牌、隔离 UserDefaults 和独立临时目录，不访问真实凭据。
- macOS **BUILD SUCCEEDED，退出 0**，日志 `/tmp/myrss-file-macos-build.log`；产物 `/tmp/myrss-dd/Build/Products/Debug/MyRSS.app`，最终 ad hoc 签名，codesign 完整性验证通过。
- iOS Simulator 通用目标 **BUILD SUCCEEDED，退出 0**，日志 `/tmp/myrss-file-ios-build.log`。两端构建仅有无 AppIntents 依赖的元数据提取提示，无 Swift 编译错误。
- 额外为已启动 iPhone 18 Pro（`C52EAB40-FFC8-4B53-A745-E24A8C64F8A9`，iOS 27.2）使用 `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-` 构建，derivedDataPath `/tmp/myrss-file-ios-run`，日志 `/tmp/myrss-file-ios-run-build.log`，**BUILD SUCCEEDED**；实际安装、启动 `app.myrss.client`，PID `65662`。通过 `simctl io ... screenshot` 取得 `/tmp/myrss-evidence/v3-36-ios-file-build-launch.png` 并打开检查：原生连接页、空地址 / 令牌、尚未配置，无钥匙串错误，文案明确 iOS 保留 Keychain。没有为 Simulator 配置真实服务或令牌，不能据此宣称 iOS 真实服务闭环。

### 实际 macOS 启动与服务加载

实际运行原路径的新 App，通过 `orca computer` 观察；每个 `.png` 旁保留同名 JSON 状态。没有以 mock 替代以下真实服务结果。

| 时点 | 真实结果与证据 |
| --- | --- |
| 文件版冷启动，PID `56886` | `v3-25-file-cold.png`：正常连接页，恢复原服务地址，无凭据时「尚未配置」，无存储错误；`v3-25-prompts.txt` 对当时屏幕上的 SecurityAgent / CoreAuthUI / authorizationhost 窗口检查为空数组。 |
| 正常退出后重启 1，PID `57083` | `v3-26-file-relaunch-1.png`：恢复主界面，无密码框；对应 `-prompts.txt` 为空数组。该截图处于初始加载，不能单凭它宣称订阅已加载。 |
| 正常退出后重启 2，PID `57133` | `v3-26-file-relaunch-2.png`：恢复主界面，无密码框；对应 `-prompts.txt` 为空数组。 |
| 随后重新打开，PID `59415` | `v3-29-file-loaded.png`：真实分组、7 个订阅及文章可见，全部未读 67、HN 23、Python 44，证明现有地址与有效凭据恢复并实际加载服务数据。 |
| 再次重编译后启动，PID `61372` | 最终包可运行、无同步凭据调用；但此时桌面锁屏，不能取得真实窗口内容。`v3-34-prompts.txt` 为空只说明该时刻未列出授权窗口，**不足以认定锁屏下跨重编译完整恢复或所有交互通过**。此项仍待活动桌面复验。 |

上述截图与 AX / 系统窗口证据均在 `/tmp/myrss-evidence/`，不提交。无密码框的三轮实测在锁屏前完成；真实加载截图在独立时点完成，二者未混为同一次瞬时快照。当前有效凭据已存在，不需要用户再次输入系统密码或进行旧 Keychain 迁移。

锁屏后另用与 App 一致的 Foundation ephemeral URLSession 执行无凭据只读 HTTP 检查：`/health/live` 与 `/health/ready` 均为 **200 / ok**，不带 Authorization 的 `/api/v1/me` 为 **401 / invalid_token**，证明该传输路径健康且服务端认证没有被关闭；仅保存状态 / code，证据 `/tmp/myrss-evidence/v3-38-foundation-public-health.json`。初次 Python urllib 诊断收到三个 403（`v3-37-public-health.json`），其差异原因未调查，不能将它误报为 App URLSession 路径不可用。这些公共端点不证明浏览器源采集或已认证文章链路完成。

### 布局问题、已写入的修复与未通过项

本轮重新检查证明上个 Worker 的布局补丁不足。`v3-12-ax-layout.txt` 和 `v3-31-ax.txt` 显示，窗口 `1085 × 621` 时，正文加载后侧栏和文章列高度变为 `2005`，摘要提示 y 约 `2269`，超出窗口底部 `908`；截图 `v3-12-hn-small-ready.png` 与 `v3-31-hn-loaded.png` 中提示不可见。因此「AX 树里有摘要提示」不能认定用户可见。旧 `991 × 541` 证据仍在 `/tmp/myrss-evidence/v2-*`。

已写入且双端编译通过的修复：根内容按窗口 GeometryReader 的有限尺寸布局；macOS 阅读详情列再单独使用 GeometryReader 隔离原生 split controller 的理想尺寸测量；HTML viewport 按剩余有限高度布局并裁剪；macOS representable 响应提议尺寸。最后的详情列外层约束加入后已重编译，但锁屏使其真实效果无法验收，不能宣称正文空白 / 越界 / 摘要可见性已修好。

设置原先即使使用 `.contentMinSize` 和柔性 frame，真实 AX 仍是 `AXSize settable=false`，底边 / 边角拖动无效（`v3-18-ax.txt` 及该轮截图）。本轮将专用 SwiftUI `Settings` 场景替换为可调整大小的独立 `Window("设置", id: "myrss-settings")`，菜单 `⌘,` 与工具栏齿轮共用 openWindow；设置、时区、任务、编辑页均保留原有 Form / List 滚动和柔性高度，并通过 macOS WindowProbe 配置原生 `.resizable` 与最小内容尺寸。该实现已编译，拖动效果待真实复验。

| 验收项 | 最终状态 |
| --- | --- |
| 无密码冷启动 / 两次重启 | **通过**，锁屏前实际操作，见上表。 |
| 原配置与真实服务文章恢复 | **通过**，`v3-29-file-loaded.png`；只读取现有数据。 |
| 跨重编译连接恢复 | **未验收**，最终包启动后锁屏，不能以无窗口提示或进程存在替代。 |
| HN / Python 小窗口正文、滚动、摘要可见性 | **未通过最终复验**；最后可见版本仍有越界 / 空白问题，新增详情列约束仅完成构建。 |
| 极长标题 / 极窄详情列 / 最小高度 | **未验收且存在边界风险**：header 的固定理想高度与摘要区可能合计超过 viewport，正文被压缩甚至被父 clip 隐藏，需活动桌面测量后决定是否增加有界可滚动头部，未盲加新的布局分支。 |
| 设置底边 / 角拖动、连接和调度页滚动 | **未验收**，独立窗口实现待实际 AXSize 与截图核对。 |
| 时区 / 任务 / 编辑 sheet 调高调低与滚动 | **未验收**，保留滚动容器并配置可调整窗口，尚无最终运行证据。 |
| 列表底部分页与跨源缓存往返 | **未完成本轮最终复验**，旧截图的滚动到底不能证明新增页。模型分页 / 缓存测试通过不代表真实 UI 已通过。 |
| HN 实际刷新终态 / 浏览器源实际明确错误 | **本轮未验证**，没有在锁屏前完成正常刷新任务链路，不能假设 Pi / Chrome OpenCLI 服务端新阶段已部署；需依据真实任务和当前 HTTP 响应继续验收。 |
| 读 / 收藏状态往返 | **本轮未新增写入验收**；查看 HN 首篇时原本已读、未收藏，未切换状态，未改变原值。 |

### 当前阻塞与后续代理复验

Orca 辅助功能和截图权限均为 granted；新包启动后 `get-app-state` 报「visible windows but no accessibility window」，单独 AX 查询也返回空窗口。进一步只读取系统会话锁定标志，实际 `IOConsoleLocked=true`、`CGSSessionScreenIsLocked=true`。因此这是活动桌面不可用，而非已证明应用崩溃或要求 Keychain 密码；短暂置前重试也不能恢复。已向协调者升级，按后续指示不请求用户解锁或操作系统密码，继续完成测试、双端构建、iOS Simulator 截图和文档。

当前没有需要用户完成的一次性钥匙串授权 / 迁移步骤。待活动桌面自然恢复后由代理继续验证以上未通过项，重点依次为最终包跨重编译冷启动、`991 × 541` 的 HN / Python viewport 和摘要、最小高度长标题可达性、设置 / 各 sheet 拖动与滚动、真实分页、HN 刷新成功和浏览器源现阶段的实际结果；保留非破坏性边界，不新增 / 导入 / 删除订阅、不保存调度、不操作用户浏览器，任何测试读 / 收藏状态均恢复。

完整工作区变更清单以协调者审阅时的 `git status --short` 为准；本轮实现 / 测试 / 文档只在 `clients/apple/`、`docs/apple-client-running.md`、`docs/apple-client-task.md`，没有更改后端、HTTP 契约或生产配置。`git diff --check` 通过；未暂存或创建实现提交，不将「review-ready」等同完整 UI 验收成功。

## 部署后生产数据链路验收（协调端补充）

客户端实现已审查、提交并推送为 `196240636555653647517134b63f3fee071d8c3b`；服务端在独立部署检出固定为 `397eccd0a98624ce3b9a9651c251af1d53b2317c`。本节记录协调端随后完成的生产验收，服务器只读交叉核对时间为 `2026-11-02T17:15:32Z`。此前锁屏前未执行刷新的记录仍是对应时点的事实，当前生产数据链路结果以本节为准。

临时 Swift 验收程序链接本提交构建的实际 `MyRSSKit`，在进程内通过 `FileTokenStore` 读取现有 Mac 私有凭据，使用 Foundation URLSession 连接 `https://api.yuweijie101.top`。没有创建新 Token、读取旧 Keychain 或输出凭据；这是真实公网 API 与客户端模型验收，未调用 mock，也未将无界面的程序当作 UI 操作证据。

`checkConnection()` 的 live、ready、authenticated 均为 true。全源刷新 Job `f1b904d41ae44110aa5cbc07f480a1a1` 为 **succeeded，7 / 7 成功、0 失败**，约 333.33 秒完成，新增59篇，其中浏览器源44篇。生产数据库只读查询与公网任务子项 / 文章查询的数量一致：

| 订阅 | 本次新增 | 当前文章数 | 浏览器内容范围 |
| --- | ---: | ---: | --- |
| Hacker News | 15 | 47 | 普通 RSS |
| Python Blog | 0 | 50 | 普通 RSS |
| 知乎 yahah-97 动态 | 10 | 10 | 页面摘要 |
| 知乎 91-53-41-34 动态 | 10 | 10 | 页面摘要 |
| 知乎 DeepSeek 动态 | 4 | 4 | 页面摘要 |
| B站 67079745 视频投稿 | 10 | 10 | 页面摘要 |
| B站 38061207 视频投稿 | 10 | 10 | 标题和链接，无正文 |

实际客户端模型的检查结果：

- `LibraryModel` 加载全部7个原有订阅，ID集合与刷新前一致；`ArticlesModel` 通过3页加载全部141篇，无重复 Article ID，每源 URL 无重复。
- 逐一查询44篇浏览器文章详情，标题和来源链接与列表一致；34篇 `content_source=web` 均保留“页面摘要（非完整正文）”正文标记，另10篇为 `none` 的链接条目。没有将摘要或链接条目报告为全文，也未下载 / 验收媒体。
- `JobsModel` / `JobPoller` 经真实 API 加载上述成功终态及全部7个子项，无错误、无残留轮询；完成回调重新加载7个订阅。
- 刷新前82篇文章的已读和收藏值全部保持。`ArticleDetailModel.load()` 与真实状态 PATCH / GET 往返通过；本次选中文章的原始已读和收藏值已恢复，恢复日志文件已删除，没有待恢复状态。

随后再次真实刷新 DeepSeek：Job `ca7f4780154042dd8167ccfb28a29adb` 为 **succeeded，1 / 1 成功、新增0**。4篇原文章 ID、URL、已读和收藏值均保持，URL 无重复；没有用失败任务的0新增冒充去重成功。

服务器交叉核对使用只读数据库事务：两个角色心跳均在线，宿主 browser-worker 为 active / running、`NRestarts=0`，队列无 queued / running 任务。脱敏汇总在服务器分支 `docs/browser-production-acceptance.json`；本机原始元数据保留于 `/tmp/myrss-evidence/production-*.json`，不包含 Token、请求头或浏览器登录资料。

以上补齐了生产采集、入库、公网查询、客户端分页 / 详情 / 任务模型与状态保持的验证。Mac 此时仍为 `CGSSessionScreenIsLocked=Yes`，**最终小窗口正文 / 摘要可见性、长标题可达性、设置和 sheet 拖动滚动、真实 UI 分页与任务面板展示仍未完成复验**；这些界面项目继续保留 Draft，不能由本节的无界面结果替代。

## 2026-11-03：显式已读、发表排序与站点简介

用户本轮要求采集改为 Codex + **gpt-6.1-sol**，并调整真实作者、发布时间、简介和按栏目增量采集。服务端由独立的新 Worker 实现，本节先记录客户端已完成的部分，不将尚未部署的服务端行为当作现有结果。

- 打开文章详情与再次打开缓存详情均只读，不发送已读 PATCH；标记已读 / 未读仍由列表、滑动或详情中的显式按钮执行。
- 已加载文章按未读优先、`published_at` 倒序（未知时间在后）、ID 升序排列；乐观写入和失败恢复都会反映在排序中。成功改变已读值后，有分页的缓存丢弃旧游标并标为过期，继续加载时重新请求首屏，避免读取变动后的排序边界漏项。全库跨页顺序仍需服务端同步实现。
- 列表作者优先显示 `author`，只显示真实发布时间，右对齐置于行底部；缺少发布时间时隐藏，不再显示“首次收录”或以 `first_seen_at` 代替。
- 阅读头去掉重复的订阅名称和日期行；发表时间在阅读区域右下方独立显示。知乎和 B站分别显示“文章简介”“视频简介”，使用可选中的纯文本，空内容留空；兼容去除旧的“页面摘要（非完整正文）”前缀。真实博主名、日期和简介仍由服务端提取 / 回填，不在客户端猜测。

验证：`swift test --package-path clients/apple` **130 tests / 16 suites 通过**，日志 `/tmp/myrss-editorial-swift-test.log`。新增 / 修改回归验证首次打开及缓存重开不写状态、显式操作错误恢复、未读 / 发表排序、已读变动后旧游标不再使用、精确站点识别与空简介不被列表文字替代。

测试中复现已有私有凭据并发替换检查的竞态：`fstatat` 获取旧 inode 时可能已被另一原子替换 unlink，link count 为0而被误报权限不安全。目标检查现与已打开文件读取采用相同的0/1链接规则，仍拒绝额外硬链接、非当前用户、公开权限与特殊文件；原并发替换回归及全部文件存储测试通过，未访问真实 Keychain。

macOS 和 iOS Simulator `xcodebuild` 均 **BUILD SUCCEEDED**，日志 `/tmp/myrss-editorial-macos-build.log`、`/tmp/myrss-editorial-ios-build.log`；最终 macOS codesign 验证通过，产物仍为 `/tmp/myrss-dd/Build/Products/Debug/MyRSS.app`。构建仅有无 AppIntents 依赖的元数据提示。

协调端另将临时 Swift 程序链接实际新建 MyRSSKit，使用现有私有凭据只读访问生产 API：7个订阅，4页读取173篇，无重复ID且已加载内容符合新排序；选取一篇未读文章，首次加载详情和缓存重开后再次查询服务端，均仍为未读、收藏值保持，状态写入0次。脱敏结果 `/tmp/myrss-evidence/editorial-client-readonly.json`。本次全量读取后的客户端排序不证明尚未升级的服务端游标已支持新顺序。

本轮 Computer Use 请求 `cua.getApp("app.myrss.client")` 返回 **Computer Use was not approved to use myrss**，未使用其他工具绕过，也未操作真实窗口。因此尚未核对新增右下角日期、简介区域和长标题在实际窗口中的位置；没有将构建和模型测试记为 UI 验收。服务端作者 / 日期 / 简介回填及 gpt-6.1-sol 真实采集、增量去重仍由后续独立证据补齐。

## 2026-11-03：Codex 生产回填与公网刷新验收

Apple 实现版本为 `fa7ae702abd7867322c1e14d462a61d480724eae`。服务端已从旧 Pi 版本切换到固定 `0526ced0a23ebdd8b7355f0ea6e34edfb6063799`，真实采集使用 Codex `gpt-6.1-sol` 与 Chrome/OpenCLI。以下结果来自生产库、真实公网 HTTPS 和链接实际 MyRSSKit 的临时 Swift 程序，未用测试库结果代替生产验收，也不代表真实 App 窗口验收。

### 历史数据修正及客户端读取

五个浏览器源共49篇既有文章已完成定向回填。主计划14批中一批4篇被导航规则拦截、没有写入；随后两批各2篇有界补读均成功，原失败记录保留。五个订阅显示 Git源宝、玄离199、DeepSeek、奇迹的闪光迪迦和 yahah；文章作者按详情证据提取，不把转载作者一律改成订阅博主。

| 信息源 | 文章数 | 非空简介 | 可靠原发表时间 |
| --- | ---: | ---: | ---: |
| Git源宝 | 10 | 10 | 10 |
| 玄离199 | 10 | 10 | 10 |
| DeepSeek | 4 | 4 | 4 |
| 奇迹的闪光迪迦 | 12 | 12 | 12 |
| yahah | 13 | 12 | 9 |

合计49个作者、48篇非空简介、45个可靠发表时间。一篇知乎想法完整正文仅7字，不编造简介；4篇缺少可信原发表时间，不能用编辑时间或首次收录时间填充。B站保留真实视频简介，知乎简介基于完整正文生成。

协调端逐一读取49个生产详情，检查作者非空、正文简介与列表摘要一致、站点标题为“视频简介”或“文章简介”、空简介不回退成其他内容。原始公网分页以每页7条检查未读优先、发表倒序、未知时间在后及同时间ID升序，并核对无重复ID；MyRSSKit 的 ArticlesModel 分4页读全库，与公网返回集合一致。选取未读条目首次打开与缓存重开，再读服务端确认仍未读且收藏值不变，未发送状态写入。

### 公网刷新结果与数据保护

- 首轮五源任务 `9695853ab777411aa408ddd49095c36c`：公网确认5/5成功，各源新增0篇。
- 第二轮全7订阅任务 `f4e0fb53625b475a814caf9bfbdbef59`：最终 `partial_failed`，5成功、2失败。Hacker News 正常新增9篇，Python新增0篇；yahah、奇迹的闪光迪迦、玄离199均成功且新增0篇。DeepSeek和Git源宝返回 `extraction_incomplete`，各新增0篇，不推进部分结果的水位。
- 两个失败源随后各进行一次同版本真实只读诊断，均成功且0条候选，未写生产库。原任务只保存通用错误，因此两次原失败的详细原因仍为unknown；不能从复测成功推断当时的原因或把第二轮记为全通过。
- 第二轮后再次逐一核对49个详情，作者/简介/日期覆盖不减少，排序及首次/缓存打开不自动已读继续通过。全库182篇，原173个ID全部保留，原阅读/收藏状态变化0；服务端独立核对37条原状态记录保持。9篇合法RSS新增未删除。
- 手动回填后原URL逐字保持；首轮正常刷新仅一篇B站链接移除跟踪参数与末尾斜线，仍是同一BV，原ID、去重标识、首次收录与阅读/收藏状态保持。该等价规范化已审查保留。

私有证据位于 `/tmp/myrss-evidence/editorial-production/`：`baseline.json` 保留初始快照，`after-backfill-verification.json` 保留回填后的验收，`verification.json` 是第二轮后的公开接口核对，任务结果按job ID分别保存。凭据只在进程内读取，没有写入报告或Git。

### Chrome 分组与剩余验收

协调端通过 Chrome 正式 Appearance 界面关闭“Automatically pin new tab groups created on any device to the bookmarks bar”，刷新设置页仍为off；服务器只读核对 `account_values.auto_pin_new_tab_groups=false`。这是可同步偏好，也影响Mac后续新分组的自动固定行为。既有OpenCLI Browser分组通过正式Unpin菜单取消固定；随后服务器自然创建生产分组，Mac真实AX和截图确认未出现新的固定入口。原用户标签、书签和“显示标签组”设置保留。没有删除分组、直接改Chrome配置数据库或关闭同步。证据 `/tmp/myrss-evidence/chrome-unpin/verification.json`。

诊断留存修正 `645873f024706ec7743160d229a66a7f42bf0b44` 已通过270项服务端测试与代码审查，正在按固定版本部署。它只保存有界枚举/计数等内部失败事实，诊断自身失败不会阻断原任务完成；不改变模型、采集验证、水位、重试或公开API契约。尚待该版本部署完成及两个失败源的显式公网单源重试，不能提前记为通过。

MyRSS 的 Computer Use 访问仍受前述应用授权拒绝限制，本轮没有新的MyRSS GUI验证。右下角日期、简介区域、长标题和小窗口布局、设置窗口及sheet拖动滚动仍待实际窗口验收；Chrome获准访问不代表MyRSS也获准。macOS/iOS构建和130项客户端测试结果仍有效，但不能替代这些界面证据。

## 2026-11-04：Mac 平台展示与视觉整理（窗口验收受锁屏阻塞）

本轮保留前一轮未提交实现与上述生产验收记录，在 `feat/apple-client` 完成可选展示字段解码、知乎类型标签（含未知类型和旧 URL 回退）、文字首图与视频封面规则、详情 HTML 优先显示。视频封面占列表内容左半，文字无图不占位；右栏使用来源 / 作者 / 发表时间 / 原文链接与中文友好排版。服务端显式 `content_extent=full/summary` 优先于旧摘要启发规则。

已 fetch 并逐项核对服务端 `c8f9ee7` 的 `docs/platforms/README.md`、各平台文档、`docs/platforms/server-display-report.md` 与 OpenAPI 快照。服务端报告实际位于 `docs/platforms/`，不在 `docs/` 根目录。仅 hdslb.com / zhimg.com 及其子域 HTTPS 图片经认证 `/api/v1/images/proxy?url=...` 加载；普通图片不携带 API 凭据。列表出现时才请求封面，WebKit 图片经自定义资源方案按需加载，二者共用每连接 48 MiB 有界内存缓存；令牌不进入 HTML 或 URL。禁用脚本、桥接和页面直接网络图片请求，失败不隐藏正文。缓存仅在本次连接生命周期有效，不持久保存图片。

订阅侧栏移除刷新状态及采集失败文字 / 警告图标；保留暂停状态与低调的请求、网络、认证和用户操作错误提示。Mac 三栏采用 200/320 的侧栏 / 列表最小宽度，默认 240/400，其余分配给阅读器；通过原生 NSSplitView 的 `MyRSS.MainColumns.v1` autosave 保存分隔位置，尚待解锁后实测拖动及重启恢复。`git diff --check` 已修复并通过。

验证：133 tests / 16 suites 全部通过；macOS Release（arm64 + x86_64）和 iOS Simulator Debug 均构建成功。日志：`/tmp/myrss-polish-tests.log`、`/tmp/myrss-polish-release.log`、`/tmp/myrss-polish-ios.log`。Release 安装至 `/Applications/MyRSS.app`，未读取旧 Keychain、未改现有凭据、未进行生产部署或数据写入。

真实 UI 验收尚未通过：已使用 `open /Applications/MyRSS.app`、osascript activate 与 Cmd-N，Orca CLI 可列出可见窗口（如 33127），但 CUA 连续返回 `cgWindowNotFound`，CLI AX 连续返回 `permission_denied`；Orca 的 accessibility / screenshots 权限均显示 granted。只读 ioreg 进一步确认 `CGSSessionScreenIsLocked=Yes`，已向协调端升级请求解锁桌面。没有生成或伪造 light/dark 截图，故目前没有截图路径；解锁后仍需验证真实内容 / 图片、长标题、小窗口、暗色、列宽拖动与重启恢复，截图应保存至 `clients/apple/screenshots/`。当前生产是否已部署该服务端展示提交亦未由本轮验证，旧数据缺失字段仍按兼容逻辑显示。

## 2026-11-04：Mac 视觉整理（代码完成，视觉验收待做）

`8f40468` 完成列表行（未读圆点、已读弱化、封面圆角 8、底部作者/类型标签/日期）、侧栏（零未读不显示）、阅读器（暖色纸面 / 深色调色板、约 42em 行宽即中英混排约 70 字、标题层级、引用、代码、表格、图片圆角）的代码整理；右栏最小宽度 360。133 项测试、macOS Release 和 iOS Simulator 构建通过，已重装 `/Applications/MyRSS.app`。

桌面会话仍为 `CGSSessionScreenIsLocked=true`（`screencapture` 得到全黑图，Orca 辅助功能与截图权限均 granted、`list-windows` 可见窗口），已等待约 2 小时未解锁。因此没有任何 light/dark 截图，也未验证列宽拖动及重启恢复；这些仍待解锁后用 Computer Use 完成。

## 2026-11-04：Mac 真实窗口视觉验收与调整（桌面已解锁）

使用 `orca computer` 与窗口截图（`screencapture -l`）在真实 `/Applications/MyRSS.app` 上验收；截图在 `clients/apple/screenshots/`（已加入 .gitignore，不入库）：浅色全部订阅 / 知乎列表与阅读器 / B站列表与阅读器（含播放器）/ 最小宽度 900 窗口，以及深色知乎阅读器与拖动后布局。深色仅通过另行构建的临时 `preferredColorScheme(.dark)` 副本截取（未提交、未改系统外观）。

- **列表 / 阅读器**：已读行对比度提高（摘要不再用 tertiary，选中行可读）；阅读器首个标题不再有 1.8em 顶部空隙、正文行高 1.75、`text-wrap: pretty` 避免孤字；移除“来源未声明正文完整度”页脚（按“无状态横幅”）。
- **列宽持久化**：`NavigationSplitView` 自带的 autosave 不记录拖动，原 `MyRSS.MainColumns.v1` 名称从未生效。改为监听 `NSSplitView.didResizeSubviewsNotification` 写入 `MyRSS.MainColumnWidths.v1`（侧栏 / 列表宽），启动后恢复。实测：拖动列表分隔线后退出并重启，宽度恢复；删除该键即回到默认 240/320。
- **排序 / 横幅**：玄离 199 与 yahah 列表按发表时间倒序，已读不改变位置；侧栏无刷新 / 采集状态文字。
- **新增范围**：知乎 `upvote`（及 voteup / vote_up / agree）显示 `赞同`，`content_type_label` 仍优先；摘要在与正文不同时作为正文上方 lead 显示，并删除“此订阅只提供摘要”提示；B站 `/video/BV…` 与 YouTube 在 WKWebView 阅读器中以 iframe 内嵌播放器（沿用 Folo `transformVideoUrl` 的 `player.bilibili.com/player.html?isOutside&bvid=…` 与 `youtube-nocookie.com/embed/…`），CSP 仅放行该 frame origin，仅在内嵌时启用 JS，子框架导航限于 bilibili / hdslb / youtube 域。B站播放器在真实窗口中渲染并可播放（点击后画面推进）；YouTube 未用真实数据验证。
- 验证：136 项测试通过；macOS Release 与 iOS Simulator Debug 构建成功；已重装 `/Applications/MyRSS.app`。生产服务端尚无展示字段，B站封面 / 作者 / 简介仍按降级逻辑显示，列表暂无视频封面。

## 2026-11-04：阅读排版模板与中文翻译（网页模式已撤销）

按用户决定，曾实现的“阅读 / 网页”视图模式（WebPageView、按订阅默认值、持久登录存储、知乎精简规则）已整体撤销，未推送、无残留；阅读器只渲染服务端提取的 `content_html`。

- **排版**：正文宽度随窗格流动，最大行宽 42em，窄窗口左右留白用 `clamp(16px,4vw,28px)`；补充 PingFang / SF Pro 字体栈、h1–h6（`text-wrap: balance`）、列表内段落、`dl`、`kbd`、`mark`、`details`、表格斑马纹、图注，`blockquote` 与图片 / 代码块同宽。保留视频内嵌。
- **中文翻译**：`ArticleDetail.translation` 对齐服务端 d010472：可空对象包含 `lang`、`status` 与 `{index, source_text, translated_text}` 块；缺字段和 null 兼容。`ArticleHTML.interleaveTranslations` 按正文的 `data-block-index` 匹配标题、段落、列表项、引用和图注，在整个对应块下方插入转义后的 `p.tr`；null、空译文和不存在的索引跳过。设置 → 阅读 → “显示中文翻译”（默认开启，`MyRSS.Reader.ShowTranslation`）保持有效。
- **验证**：138 项测试通过（新增翻译对齐与解码 2 项）；macOS Release 与 iOS Simulator Debug 构建成功。视觉验证全部离屏完成：一个独立的小程序（`/tmp/snap`，不在仓库中）用 `NSApplication` 的 `.prohibited` 激活策略与屏幕外窗口，把 `ArticleHTML.document` 渲染到 WKWebView 并用 `takeSnapshot` 输出 PNG，未启动或激活 MyRSS、未使用鼠标键盘。`screenshots/reader-template-{light,dark}-{narrow,medium,wide}.png`（380 / 720 / 1150 宽，含标题、列表、引用、图、图注、代码、表格、翻译段落）已目视检查（该目录被 .gitignore 忽略）。
- **未做**：未重装 `/Applications/MyRSS.app`（避免替换用户正在使用的应用，Release 产物在 `/tmp/myrss-rel`）；原生 SwiftUI 头部未改；生产 `content_html` 目前多为摘要级短文本，完整正文需服务端 readability / 浏览器采集提交后才能看到真实长文效果。

### 2026-11-04：最终翻译契约对齐（服务端 d010472）

- `swift test --package-path clients/apple`：140 项测试通过，覆盖 done、partial/null 块、translation 缺失/null、failed/pending，以及标题、嵌套列表/引用、图注、非连续/重排索引、Unicode 和 HTML 转义。
- macOS Release：`xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/myrss-translation-release CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build` 成功。现有 `ResizableWindow.swift` actor isolation 警告仍存在。
- 客户端测试没有独立 OpenAPI 快照；直接通过 `git show d010472` 核对服务端文档与 schema，未修改共享契约。
- 本轮没有桌面操作、启动/重装应用或真实服务端文章视觉验收；用户正在使用的 `/Applications/MyRSS.app` 保持原样。

## 2026-11-04：iPhone 演示版与导航修复

在 `feat/apple-client`、iPhone 17 Pro（iOS 27.2，Simulator UUID `525B0458-0558-4A37-91D9-1C5991DABDF0`）验证本次实现：

- iOS 移除桌面用的 `List(selection:)` 绑定，保留 NavigationStack/value links。旧实现点击侧栏没有导航；修复后实际点击验证“全部订阅 → 列表”、“OpenAI 订阅 → 列表 → 阅读器”以及“哔哩哔哩分组 → 列表 → 阅读器”，返回侧栏后可再次进入。设置与添加按钮移到 stack 内部，解决手机工具栏不可见。
- 列表复用共享封面与知乎标签规则：视频左侧封面、文字首图；缺图片不占位。iPhone 使用 body 字体、紧凑日期，保留未读点与纯时间排序。拉动刷新仍只调用 reload/sync，不提交服务端抓取任务。Accessibility Medium 实测可读，放大字号时省略封面以保留文字宽度。
- 阅读器仍使用共享 HTML 模板：OpenAI “Accelerating engineering for the physical world”实际显示完整中文正文，“查看原文”切到英文且按钮变为“查看译文”。模板继续保留 75% 图片、正体强调、服务端 CJK 空格和 HN 页脚。标题随 Dynamic Type 缩放、手机动作以带可访问性名称的图标显示，导航标题改 inline。移除全局离线/限流状态横幅，实际请求错误仍可重试。
- iOS WKWebView 开启 inline playback，并仅对视频 embed 请求 desktop content mode。B站“短的发布会”播放器加载，点击播放后出现视频字幕、动态岛音频指示与推进的画面；Simulator 视频解码截图出现绿色画面，不能据此声称真机播放画质已验收。未操作真实手机屏幕，仅确认安装和进程启动。
- 设置页实际确认服务地址、空白的已保存令牌输入框、已连接状态及“英文文章显示中文译文”默认开启。API/图片认证保持开启，未读取旧 Mac Keychain。

检查：149 tests / 21 suites 全通过（`/tmp/myrss-demo-tests-final.log`），iOS Simulator Debug 构建通过（`/tmp/myrss-demo-ios-final-build.log`），macOS arm64 Debug 兼容编译通过（`/tmp/myrss-demo-mac-build.log`，未启动/安装）。未触碰 Mac 桌面或 `/Applications`。

截图在被忽略的 `clients/apple/screenshots/`：`ios-list-{light,dark}.png`、`ios-reader-{light,dark}.png`（英文文章中文正文）、`ios-bilibili-{light,dark}.png`、`ios-video-list-{light,dark}.png`、`ios-settings-{light,dark}.png`（阅读选项）、`ios-settings-connection-{light,dark}.png`、`ios-dynamic-type.png`。截图不包含令牌。

Simulator 本机签名缺少 Keychain entitlement 时返回 -34018。验证构建通过临时 `/tmp/myrss-sim.entitlements` 传入 `CODE_SIGN_ENTITLEMENTS`，使用 application-identifier 与 keychain-access-groups `M7FNUMRM94.app.myrss.yuweijie101.ios`，并用 `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-` 让 Xcode 注入 simulated entitlements。私有凭据仅通过临时 Simulator bootstrap 导入该测试设备的 Keychain，输入文件随即删除；bootstrap 已从源码移除，最终构建无该入口。没有修改证书、撤销 profile、变更工程签名设置或替换 Mac App。

真机：`clients/apple/scripts/install-ios.sh` 自动选择唯一配对物理设备，Release build/install/launch 最终均成功（`/tmp/myrss-demo-device-install.log`）。首次安装后设备锁定导致启动失败，用户解锁后重装启动通过。实际 profile 到期仍为 **2026-11-10T17:12:20Z**；Xcode 复用了有效 profile，本次重装没有延长期限。保持同一团队和 bundle ID，未删除 App 或现有凭据。后续需在过期前重签；真机视频画质与触控体验仍需用户在手机上确认。

## 2026-11-04：阅读器标题随滚动收起

- 标题与来源行移入 HTML 模板顶部（`ReaderHeader`），随正文滚走；视频播放器仍在内容最顶部。原生只保留一条紧凑栏：iPhone 用导航栏（返回 + 单行截断标题 + 已读/收藏/打开原文/译文切换），Mac 用浮在网页上的 40pt 栏。
- 状态机 `ReaderChromeTracker`（MyRSSKit）：向下累计 ≥ 8pt 收起，向上累计 ≥ 8pt 立即显示，顶部 24pt 内始终显示，标题滚出 72pt 后栏内才显示标题，两端回弹忽略。动画 0.2 s，开启“减弱动态效果”时无动画。12 个单元测试覆盖。
- iOS 读取 `scrollView.contentOffset`（KVO，并加上 adjustedContentInset，导航栏收起不造成跳变）；macOS 无公开 scrollView，由注入脚本（隔离 content world，不受文章 CSP 影响）上报 offset，`ReaderScrollReportTests` 在禁用文章 JS 时实测通过。
- iPhone 17 Pro Simulator（本地假服务 + 临时自动滚动脚本，均未提交）：`screenshots/ios-collapse-{1-top,2-scrolled-down,3-scrolled-up}.png`。顶部完整标题 + 导航栏；向下滚动后导航栏隐藏、正文占满；回滚 60pt 导航栏立即出现并显示截断标题与操作。
- 未验证：Mac 真实窗口（未使用桌面，仅编译通过，滚动上报由 WebKit 测试覆盖）、视频条目的实际布局、真机（用户不在手机旁，未安装）。

## 阅读器操作行回到标题与来源下方

操作行（标记已读 · 收藏 · 打开原文 · 查看原文/译文）现在在滚动的文章头部内，位于标题与“作者 · 来源”之下，左对齐；顶部栏仅在标题滚出后出现，并带仅图标的操作按钮。操作行是文档内的静态标记，已读/收藏状态通过脚本更新 `data-*` 属性，文档字符串不变，因此不会重新加载或重置滚动位置（`DocumentLoadGate`、固定内边距保持不变）。点击通过 `myrss-action://` 链接在导航代理中拦截。

证据：`screenshots/action-row-{mac-1100,iphone}-{light,dark}.png` 以及 `-light-read-starred.png`（切换后的图标），由 `MYRSS_ACTION_ROW_SNAPSHOTS=<dir> swift test` 离屏渲染同一份文档（Mac 1100px、iPhone 390px 视口），未使用桌面截图，也未在 iOS Simulator 中运行 App。`swift test` 178 项通过；Release（macOS）与 iOS Simulator 构建均成功。
