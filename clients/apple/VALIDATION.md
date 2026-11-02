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
