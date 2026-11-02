# myrss Apple 客户端

阶段 1 包含 macOS 14+ / iOS 17+ 工程骨架、HTTP 模型与网络层、连接设置和 Keychain 令牌存储。主界面目前显示连接状态；订阅、文章、OPML、刷新任务与调度界面将在后续阶段实现。

## Xcode

使用 Xcode 16 或更新版本打开 `MyRSS.xcodeproj`，选择共享 scheme `MyRSS`，再选择 My Mac 或 iPhone Simulator。工程引用当前目录中的本地 Swift package，App 源码位于 `App/`，共享代码位于 `Sources/MyRSSKit/` 与 `Sources/MyRSSUI/`。

macOS 使用 Sign to Run Locally，工程不指定开发团队。iPhone 真机需要在本机 Xcode 中配置自己的开发团队与签名。

有完整 Xcode 时可执行以下构建命令；当前仅有 Command Line Tools 的环境尚未运行这些命令：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS' build
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

核心库测试属于 Swift package 的 `MyRSSKitTests` target；App scheme 暂无 App/UI 测试 target。完整工具链可在 `clients/apple` 中运行 `swift test`。

## 连接设置

填写服务端根地址（例如 `https://rss.example.com`）与管理员生成的令牌。地址会规范化，也接受末尾包含 `/api/v1/` 的输入及反向代理路径前缀。令牌输入框只填令牌本身，不加 `Bearer `。

“测试连接”查询 `/health/live`、`/health/ready`、`/api/v1/me`，不保存输入；“保存”把规范化地址存入 UserDefaults，把令牌存入 Keychain，并更新连接状态。留空令牌会复用已保存令牌；清除令牌会保留地址。连接失败仍保留已保存的设置，401 提示重新输入令牌，ready 返回 503 时显示就绪警告。

Mac 上可以通过 SSH 隧道调试：

```sh
ssh -L 8000:127.0.0.1:8000 your-user@your-server
```

Debug App 可填写 `http://127.0.0.1:8000`；仅 Debug 的 Info.plist 含 `NSAllowsLocalNetworking`，Release 保持 ATS 默认限制，两者均不启用 `NSAllowsArbitraryLoads`。非本机地址在客户端输入校验时必须使用 HTTPS。

iPhone 真机的 `127.0.0.1` 指向手机自身，不能访问 Mac 的隧道端口；请使用手机可达的 HTTPS 服务。macOS 沙盒仅开放出站网络和用户选择文件的只读访问。

## 仅验证核心库（无 Xcode）

在 macOS Command Line Tools 的 SwiftPM 无法链接 manifest 时，可从仓库根目录执行：

```sh
clients/apple/scripts/build.sh kit
clients/apple/scripts/build.sh test
```

脚本使用 `swiftc` 和 CLT 中的 swift-testing，每次先重建核心库，所有编译都将警告视为错误；产物默认放在 `/tmp/myrss-build/core/`。测试使用按会话隔离的 URLProtocol、独立 UserDefaults suite 和内存令牌存储，仅使用明显的假令牌，不访问真实服务或 Keychain。

该脚本不验证 MyRSSUI、App、Xcode 工程加载、签名、沙盒运行或 iOS Simulator。当前机器缺少 Xcode，CLT 中 SwiftUI `@State` 宏的插件也不可用，完整 App 验证待有 Xcode 的 Mac 完成。本次证据见 [VALIDATION.md](VALIDATION.md)。
