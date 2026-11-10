# 阅读器交互与注释功能移除

2026-11-10：Apple 客户端移除注释功能，包括全局与文章工具栏入口、文字选择动作条、编辑器、笔记列表、笔记定位、模型与 API 请求、DOM 绘制、文字选择监听及相关状态。没有替代接口，不读取、迁移或删除历史笔记，也不改动凭据。

文字由 WebKit 原生选择与复制；普通正文链接继续交给系统浏览器。图片点击使用隔离世界中的 `ReaderImageInteraction`，通过仅接收图片 URL 的 `readerImage` 消息打开原有图片查看器；带链接的图片仍优先放大。代理图片、认证与缓存、全尺寸加载、缩放、关闭和各平台呈现方式保持原有路径。图片事件委托跟随共享文档，正文替换后仍生效；文档重载时重新安装。

Haiku 总结仍属于文章正文；原文 / 译文切换、阅读位置恢复和当前文章 AI 对话继续使用原有实现。本文替代已删除的 `ANNOTATIONS.md`；旧文档中的注释操作不再适用。

## 验证范围

移除四项 Swift 注释专用测试（三项模型 / API 测试、一项 DOM 渲染测试）及一项 live UI 注释写入 / 删除测试，并删除 Mac 对话测试中已不需要的注释接口桩。新增两项真实离屏 WebKit 回归，覆盖图片点击在正文替换及颜色模板重载后仍只发送一次、带链接图片不会打开外链，以及中文 / emoji 文字选择、Haiku 总结和普通链接导航。

live UI 的 `testSummaryAndImage` 与 `testChat` 保留，分别覆盖译文 / 原文、Haiku 总结、图片查看 / 双击缩放 / 关闭及 AI 等待 / 渐进回答 / 清空。本次不运行会安装 App 或操作前台的验收，不访问真实凭据；真实触摸 / 轨迹板与安装后验收由协调者完成。签名 Release 产物将在两端分支合入后，从协调者指定的最终 `main` SHA 构建。

## 本次结果（2026-11-10）

- `swift test --package-path clients/apple`：238 tests / 47 suites passed，0 failures（28.196 秒）；默认关闭的 live / screenshot suites 仍按原有开关跳过。原来 240 项测试，删除四项、增加两项后为 238 项；live UI 另由三项减为保留的两项。
- macOS Debug：`xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/myrss-remove-annotations-mac CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY='Apple Development' DEVELOPMENT_TEAM=M7FNUMRM94 build`，BUILD SUCCEEDED；`codesign --verify --deep --strict` 通过，TeamIdentifier 为 `M7FNUMRM94`。这是编译验证产物，最终安装用 Release 待整合后构建。
- iOS Simulator：`xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/myrss-remove-annotations-ios CODE_SIGNING_ALLOWED=NO build`，BUILD SUCCEEDED；同参数 `build-for-testing`，TEST BUILD SUCCEEDED，验证保留的 live UI 测试可编译，没有启动 Simulator 或安装 App。
- 编译日志只有 Xcode 的 AppIntents 元数据提取跳过提示（应用没有依赖该框架）与现有 build-info 脚本每次执行提示，没有 Swift 源码警告。
- `git diff --check` 通过；扫描 `Sources/`、`App/`、`Tests/`、`UITests/`，无注释模型、接口、操作 UI 或旧 JavaScript 桥接。`ANNOTATIONS.md` 与注释专用文件均删除，仅当前移除说明保留功能名称。

本地完整日志：`/tmp/myrss-remove-annotations-swift.log`、`/tmp/myrss-remove-annotations-mac.log`、`/tmp/myrss-remove-annotations-ios.log`、`/tmp/myrss-remove-annotations-uitest-build.log`。未运行真实服务 live UI、系统复制菜单、轨迹板 / 触摸缩放或安装后验收；离屏回归验证文字选择，未改动用户剪贴板。
