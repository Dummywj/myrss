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
