# Apple 客户端运行说明

## 环境与打开工程

客户端支持 **macOS 14+、iOS 17+**。需要完整 Xcode（本次验证为 Xcode 27.2 / 27B52、Swift 6.4.2、iOS 27.2 Simulator 运行时）；Command Line Tools 不能替代 App / Simulator 构建。

在仓库根目录执行：

```sh
open clients/apple/MyRSS.xcodeproj
```

选择共享 scheme **MyRSS**，Mac 选择 **My Mac**，iPhone 选择已安装运行时中的模拟器，再按 Run。工程使用同目录本地 Swift package，不需要另建工程。macOS 默认本地签名；iPhone 真机需在 Xcode 的 Signing & Capabilities 中选择自己的开发团队并完成设备配对。

命令行构建与核心库测试（从仓库根目录执行）：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath /tmp/myrss-dd build

xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=NO build

swift test --package-path clients/apple
```

Swift package 测试使用 URLProtocol 桩、假令牌、内存 TokenStore 和独立临时目录的文件存储，不访问真实服务或钥匙串。App scheme 没有 UI 测试 target；模型测试、两端编译和实际界面的证据边界见 [VALIDATION.md](../clients/apple/VALIDATION.md)。

上面的 `CODE_SIGNING_ALLOWED=NO` 命令用于编译验证。在本次 iOS 27.2 Simulator 中，直接安装该产物会导致钥匙串缺少授权（-34018）；实际运行请使用 Xcode 的 Run，或为指定模拟器进行本地签名构建（将 `<设备UDID>` 替换为 `xcrun simctl list devices available` 中的值）：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=iOS Simulator,id=<设备UDID>' \
  -derivedDataPath /tmp/myrss-sim-run \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
```

此处 Simulator 的本地签名不需要真机开发证书。iOS 继续使用原生钥匙串，不应改用内存存储或忽略钥匙串错误。

## 服务地址与令牌

首次打开显示连接设置。生产填写 **HTTPS 根地址**，不要包含 `/api/v1`；支持反向代理路径前缀。令牌由服务端管理员在服务器的 Compose 项目目录生成：

```sh
docker compose exec api myrss token-create --name <名称>
```

令牌只显示一次，请当场安全保存。App 的令牌框只填令牌本身，不加 `Bearer `。“测试连接”检查健康状态与身份，不保存输入；“保存”会保存地址与令牌并检查连接。地址保存在本机设置中，令牌不写入 UserDefaults 或日志。已保存令牌时，输入框留空会复用它。

**macOS 当前按用户要求关闭钥匙串凭据路径**：令牌保存在当前用户的 Application Support 中，目录 `MyRSS` 权限为 `0700`，`credentials.json` 权限为 `0600`，使用原子替换。沙盒 App 的实际位置是：

```text
~/Library/Containers/app.myrss.client/Data/Library/Application Support/MyRSS/credentials.json
```

文件是版本化 JSON，结构为 `{"version":1,"token":"<令牌>"}`，属于当前用户，不得是符号链接、硬链接或其他特殊文件。文件中的令牌为明文，保护依赖 macOS 用户权限和 App Sandbox，**不提供钥匙串的加密保护**。不要将该目录放进仓库或分享给其他人，也不要把真实令牌写进命令参数。iOS 仍将令牌保存在本机钥匙串中，使用 `AfterFirstUnlockThisDeviceOnly`，不通过 iCloud 同步。

Mac 启动、测试、保存和清除均不访问旧钥匙串项，也不自动读取或迁移旧令牌；原条目保持不变。已有有效私有文件时直接恢复连接；只有旧钥匙串、尚无凭据文件的安装会显示连接页，需要将服务端提供的设备令牌保存一次，此后正常重启或重编译不应再要求钥匙串密码。本轮现有有效凭据文件已保留，未覆盖。凭据读取在后台执行，加载期间显示进度；文件损坏或权限异常会在连接页显示错误，用户可修正本机权限或保存有效令牌后恢复，不会因同步存储操作卡住启动界面。

Mac 在“myrss → 设置”或按 `⌘,` 进入可调整大小的设置窗口；iPhone 通过齿轮进入设置。“连接”页输入新令牌并保存即可更换。“清除已保存的令牌”经确认后只移除当前平台存储中的令牌，保留地址；Mac 不删除旧钥匙串项，清除也不会撤销服务端令牌。

管理员可查询令牌 ID 并撤销已泄露或不再使用的令牌：

```sh
docker compose exec api myrss token-list
docker compose exec api myrss token-revoke <id>
```

撤销后 App 收到 401 会提示令牌失效并打开连接设置；生成并保存新的令牌后恢复数据加载。不要把令牌写进代码、截图、命令日志或 Git。

## Mac 的 SSH 隧道调试

在 Mac 终端执行并保持连接：

```sh
ssh -N -L 8000:127.0.0.1:8000 <服务器>
```

Debug 版 App 填写 `http://127.0.0.1:8000`。只有 Debug 配置允许本机 HTTP；Release 使用默认 ATS 限制。非本机地址必须使用 HTTPS，没有全局关闭 ATS 校验。

**iPhone 真机中的 `127.0.0.1` 指向手机自身，不是 Mac。** 真机应使用手机可以访问的 HTTPS 服务地址，且需在 Xcode 中配置自己的开发团队；不能直接使用 Mac 的本机隧道地址。

## 调度与恢复

在设置的“调度”页加载服务端配置，修改每日自动刷新开关、`00:00–23:59` 的每日时间和 IANA 时区。时区可搜索，也可采用设备当前时区；服务端校验优先。保存仅提交实际改动的字段，失败会保留草稿，按错误提示修改或重试。

保存后服务端重新计算未来计划，**下一次按每日时间自动刷新，不会立即刷新**；需要立即更新时使用主界面的刷新按钮。暂停的订阅不会参加自动刷新。

App 回到前台或网络恢复时会检查连接、重新加载订阅、按缓存有效期后台更新当前筛选的文章，并恢复未完成任务轮询。后台和离线时暂停轮询；离线提示不遮挡已有内容。429 显示 Retry-After 剩余秒数，倒计时期间禁止相关重试；到期后可重试。其他请求失败会结束加载并保留可用内容，在错误提示中提供重试入口。

## 已知限制

- 服务端没有推送接口，多端同步依赖重新查询和回到前台刷新。
- 只提供摘要的订阅源需要通过“打开原文”阅读完整内容。
- 没有离线写入队列；离线操作不会在后台自动提交，联网后需重新操作。
- 文章与任务跟踪缓存只保留在本次 App 会话内；退出 App 后不持久化未完成任务记录。
- 模拟器构建使用无签名配置不代表真机签名或真实服务闭环已完成，具体实际验收范围见验证记录。
- 2026-11-03 本轮已实测 Mac 文件版冷启动及两次退出重启无密码框，且真实订阅和文章已恢复。后续重编译后桌面锁屏，最新阅读列边界和设置 / sheet 拖动仍待代理在活动桌面继续验收，不能仅依据编译成功认定布局问题已解决。
