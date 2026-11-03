# 2026-11-04 日常安装验收

本记录独立于已有且未提交的 `VALIDATION.md`，不覆盖其编辑。服务端未改动，未读取或输出 API token，未读取旧 macOS Keychain 项。

- 基线：`feat/apple-client`，`fa7ae702abd7867322c1e14d462a61d480724eae`。Xcode 27.2 / 27B52。
- `swift test --package-path clients/apple`：130 tests / 16 suites 全部通过，使用隔离假凭据。日志 `/tmp/myrss-daily-tests.log`。
- 两端采用 Personal Team `M7FNUMRM94` 的 Apple Development 证书；Mac 保持 `app.myrss.client`，iOS 使用独立 ID `app.myrss.yuweijie101.ios`。
- Mac Release 构建成功，安装到 `/Applications/MyRSS.app`，`codesign --verify --deep --strict` 通过。首次启动安装包 PID 75106，最终重建安装后 PID 76432；Orca Computer Use 截图和 AX 均确认真实分组（哔哩哔哩、技术、知乎）、7 个订阅、文章列表，以及 Python Blog 正文显示。最终安装包重启后也已加载真实订阅与文章；应用偏好服务地址为 `https://api.yuweijie101.top`。Mac 现有私有凭据文件权限 `0600`，未出现钥匙串密码框。
- UI 同时显示部分源服务端采集错误：Git源宝「已保存部分内容，采集尚不完整」、DeepSeek「浏览器采集未完成」；其余订阅仍能读取。这是当前真实数据状态，不作服务端修复。
- 真实 iPhone 17 已配对，Developer Mode 为 Enabled，通过本地网络可达；真机 Release 自动签名构建成功并已安装，`devicectl device info apps` 确认版本 0.1.0 / build 1。
- iOS embedded profile 是 Personal Team 的 LocalProvision，TimeToLive=7，CreationDate=`2026-11-03T17:12:20Z`，ExpirationDate=`2026-11-10T17:12:20Z`。记录工具返回的实际 UTC 日期，不据本地日历推算有效期。
- 首次自动启动被 iPhone 锁屏拒绝：`FBSOpenApplicationErrorDomain 7 / Locked`；最终脚本重跑正确报告安装成功但启动失败，错误变为 `FBSOpenApplicationErrorDomain 3 / Security`（签名、权限或开发者描述文件尚未被用户信任）。本地 `codesign --verify --deep --strict` 通过，团队与 application-identifier 匹配；仍需用户在 iPhone「设置 → 通用 → VPN 与设备管理」信任 Personal Team 开发者，再打开 myrss。因此尚未验收手机连接表单、Keychain 实际写入或真实订阅列表。
- 安装脚本以不带设备参数的形式实测自动选择唯一已配对真机；构建、描述文件到期时间输出、覆盖安装均成功，启动受上述系统安全阻塞时正确以非零状态退出。两端 plist、工程 `plutil -lint`、脚本 `bash -n`、`git diff --check` 通过；补全 iPad 方向声明后真机构建不再有方向警告。
- iOS 代码审查确认：连接页可输入/保存 URL 与 token，URL 使用 UserDefaults，token 使用 iOS Keychain 的 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；Mac 继续使用 FileTokenStore。

构建日志 `/tmp/myrss-daily-mac-build.log`、`/tmp/myrss-daily-ios-build.log`；Orca 截图路径由本机会话返回，未提交任何用户内容截图或凭据。安装与 7 天续签步骤见 [INSTALL.md](INSTALL.md)。
