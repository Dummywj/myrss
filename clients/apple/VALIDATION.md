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
