# 2026-11-04 日常安装验收

本记录独立于已有且未提交的 `VALIDATION.md`，不覆盖其编辑。服务端未改动，未读取或输出 API token，未读取旧 macOS Keychain 项。

- 基线：`feat/apple-client`，`fa7ae702abd7867322c1e14d462a61d480724eae`。Xcode 27.2 / 27B52。
- `swift test --package-path clients/apple`：130 tests / 16 suites 全部通过，使用隔离假凭据。日志 `/tmp/myrss-daily-tests.log`。
- 两端采用 Personal Team `M7FNUMRM94` 的 Apple Development 证书；Mac 保持 `app.myrss.client`，iOS 使用独立 ID `app.myrss.yuweijie101.ios`。
- Mac Release 构建成功，安装到 `/Applications/MyRSS.app`，`codesign --verify --deep --strict` 通过。首次启动安装包 PID 75106，最终重建安装后 PID 76432；Orca Computer Use 截图和 AX 均确认真实分组（哔哩哔哩、技术、知乎）、7 个订阅、文章列表，以及 Python Blog 正文显示。最终安装包重启后也已加载真实订阅与文章；应用偏好服务地址为 `https://api.yuweijie101.top`。Mac 现有私有凭据文件权限 `0600`，未出现钥匙串密码框。
- UI 同时显示部分源服务端采集错误：Git源宝「已保存部分内容，采集尚不完整」、DeepSeek「浏览器采集未完成」；其余订阅仍能读取。这是当前真实数据状态，不作服务端修复。
- 真实 iPhone 17 已配对，Developer Mode 为 Enabled，通过本地网络可达；真机 Release 自动签名构建成功并已安装，`devicectl device info apps` 确认版本 0.1.0 / build 1。
- iOS embedded profile 是 Personal Team 的 LocalProvision，TimeToLive=7，CreationDate=`2026-11-03T17:12:20Z`，ExpirationDate=`2026-11-10T17:12:20Z`。记录工具返回的实际 UTC 日期，不据本地日历推算有效期。
- 首次自动启动被 iPhone 锁屏拒绝：`FBSOpenApplicationErrorDomain 7 / Locked`；脚本重跑曾返回 `FBSOpenApplicationErrorDomain 3 / Security`。本地 `codesign --verify --deep --strict` 通过，团队与 application-identifier 匹配；随后用户在手机信任开发者，协调者确认用户已能正常打开 myrss，并已自行填写服务地址和 token。
- 安装脚本以不带设备参数的形式实测自动选择唯一已配对真机；构建、描述文件到期时间输出、覆盖安装均成功，启动受上述系统安全阻塞时正确以非零状态退出。两端 plist、工程 `plutil -lint`、脚本 `bash -n`、`git diff --check` 通过；补全 iPad 方向声明后真机构建不再有方向警告。
- iOS 代码审查确认：连接页可输入/保存 URL 与 token，URL 使用 UserDefaults，token 使用 iOS Keychain 的 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；Mac 继续使用 FileTokenStore。

## 用户信任开发者后的最终复验

协调者通过 Orca 转达用户已完成开发者信任并自行配置连接；本次未读取、传输或输出手机 token。随后执行 `xcrun devicectl device process launch --device <已配对真机> app.myrss.yuweijie101.ios`，命令成功返回 `Launched application with app.myrss.yuweijie101.ios bundle identifier.`；再查询真机进程，确认 `MyRSS.app/MyRSS` 正在运行（PID 2205），安装信息仍为 0.1.0 / build 1。此前的锁屏和开发者信任启动阻塞已解除。

本次直接验证到真机安装和启动；手机连接配置成功来自用户反馈，未将其表述为本机 Computer Use 已观察到手机订阅列表，也未读取 Keychain 验证内容。Mac 的真实订阅和文章界面验收、130 项测试及双端 Release 构建结果保持有效；后续日常使用仍需按实际描述文件到期日续签。

构建日志 `/tmp/myrss-daily-mac-build.log`、`/tmp/myrss-daily-ios-build.log`；Orca 截图路径由本机会话返回，未提交任何用户内容截图或凭据。安装与 7 天续签步骤见 [INSTALL.md](INSTALL.md)。
