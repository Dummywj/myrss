# myrss Apple 客户端

阶段 3 包含 macOS 14+ / iOS 17+ 工程骨架、HTTP 网络层、连接设置与 Keychain、订阅与分组管理、OPML 导入、刷新任务进度、文章分页、阅读与已读 / 收藏同步。调度界面将在后续阶段实现。

## Xcode

使用 Xcode 16 或更新版本打开 `MyRSS.xcodeproj`，选择共享 scheme `MyRSS`，再选择 My Mac 或 iPhone Simulator。工程引用当前目录中的本地 Swift package，App 源码位于 `App/`，共享代码位于 `Sources/MyRSSKit/` 与 `Sources/MyRSSUI/`。

macOS 使用 Sign to Run Locally，工程不指定开发团队。iPhone 真机需要在本机 Xcode 中配置自己的开发团队与签名。

完整 Xcode 可执行以下构建命令；本机 Xcode 27.2 已验证 macOS 与 iOS Simulator 构建，已安装 iOS 27.2 运行时：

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

该脚本仅验证核心库，不验证 MyRSSUI、App、签名、沙盒运行或 iOS Simulator。完整 Xcode 环境优先使用 `swift test` 与上面的 `xcodebuild`；本次证据见 [VALIDATION.md](VALIDATION.md)。

## 订阅与分组（阶段 2）

Mac 侧栏显示全部订阅、分组树与各源未读数；iPhone 使用列表导航。工具栏可刷新全部订阅，添加菜单可新增订阅、分组、导入 OPML 和重新加载列表。右键 / 长按菜单可改名、移动、暂停或恢复、刷新此源与退订；iPhone 同时提供滑动操作。退订与删除分组需要确认，非空分组不能删除。订阅分页读取全部完成后显示完整列表，后续页失败会保留已收到的内容并提供重试。

OPML 使用系统文件选择器，接受 XML / OPML，客户端限制为 5 MiB。导入使用合并模式，不删除已有订阅；任务面板显示新增、已有、重复、无效统计及逐项错误。首次刷新是独立任务，客户端会继续跟踪。

“刷新全部”只刷新未暂停订阅；“刷新此源”也可刷新暂停订阅。每次新的导入 / 刷新使用新的幂等键，网络重试与错误提示中的“重试”复用原请求及键；429 的重试遵循 Retry-After。

任务面板保留最近进度，按服务端间隔轮询；未知状态显示“处理中 / 未知状态”，继续查询。网络故障指数退避，401 转到连接设置，404 提示任务已过期。“后台继续”仅隐藏面板并继续跟踪；“关闭”或“停止跟踪”停止本机查询，服务端任务仍继续，可通过“继续跟踪”恢复。关闭整个订阅界面时停止轮询；当前任务跟踪记录只保存在本次 App 会话内。

## 文章与阅读（阶段 3）

Mac 使用侧栏、文章列表和阅读详情三栏；iPhone 按侧栏 → 文章列表 → 详情导航。侧栏的“全部订阅”查询全部文章，“收藏”包含已退订来源的收藏；选择分组时包含后代分组。工具栏“仅未读”可与各范围组合。列表按服务端收录顺序显示，不按发布时间重排；发布日期缺失时显示带“首次收录”标注的收录时间。

滚动到底自动读取下一页，也可按“加载更多”；翻页失败保留文章并显示“重试”，失效游标会重新查询第一页。下拉刷新、工具栏重新查询和回到前台也从第一页开始。切换范围或未读筛选时清空旧列表及游标；离开列表取消正在进行的读取。

打开详情自动标记已读；列表右键 / 长按菜单和 iPhone 滑动操作、详情按钮均可设置已读与收藏。界面先更新，失败恢复并显示可重试的错误；同一文章按顺序提交绝对状态，网络结果不确定时重新查询核对。未读筛选中的文章标记已读后保留在当前列表，下次刷新才移除。未读数同步本地增减，已退订来源不调整订阅计数。

正文 HTML 在禁用 JavaScript 的独立 WKWebView 中显示，使用空 baseURL、限制性 CSP 和非持久存储；仅允许初始空白文档导航，点击 http / https 链接交给系统浏览器。没有 HTML 时显示纯文本；两者皆空明确提示“此文章没有正文”。“打开原文”在链接缺失或不是网页链接时禁用。阅读字号随系统动态字体调整，并适配深浅色。

当前自动化验证与两端编译结果见 [VALIDATION.md](VALIDATION.md)。本阶段未启动 App、未访问已保存的真实连接或钥匙串令牌，界面交互与真实服务闭环仍待人工验收；正常运行不使用 Preview / 测试数据回退。
