# 当前文章 AI 对话

阅读工具栏的“问 AI”随时可用，Mac 支持 ⌘J。Mac 在正文右侧打开 360 点宽的面板，不覆盖正文；iOS 使用中 / 大两档 sheet，中档时可以继续操作背后的文章。为了保留随时可用的入口，iOS 阅读导航栏不再随滚动整体隐藏。

面板读取当前用户、当前文章的服务端历史；AI 内容用 `AttributedString(markdown:)` 显示，消息可选择复制。输入最多 2000 字，Mac Return 发送，Shift+Return 换行；发送等待时显示问题、进度和“取消等待”。429 额度、503 不可用、504 超时均有中文提示，失败保留问题并可显式重试；5xx 后重新读取历史以显示服务端已保存的问题。写请求不自动重发。清空对话须确认，失败保留消息。

发送后立即显示 AI“思考中…”气泡和动画指示器；完整响应到达后，仅对新回答按约每秒 60 字渐进展示 Markdown，长回答加速至最多四秒结束，并随内容增长滚动到底部。点击回答气泡或发送下一条问题会立即显示完整回答；系统“减少动态效果”开启时直接完整显示（等待状态也不播放动画），加载历史从不播放渐进展示。

取消仅停止客户端等待，服务端可能仍完成或保存问题；重新打开面板会重新读取历史，最后一条未回答的问题可以重试。契约没有幂等重试接口，显式重试会发送新的 POST，可能在服务端保留两条相同问题。每个面板模型绑定不可变 article ID，取消时使旧响应失效；不修改正文、注释或阅读位置实现。

## 验证（2026-11-09）

- `swift test --package-path clients/apple`：228 tests / 45 suites passed；已有需要显式开启的 live / screenshot suites 保持跳过。
- `xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/myrss-dd CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build`：BUILD SUCCEEDED。
- `xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/myrss-ios CODE_SIGNING_ALLOWED=NO build`：BUILD SUCCEEDED。

新增测试覆盖 GET / POST / DELETE、认证和问题 JSON、长请求超时设置、429 / 503 / 504 不自动重发、输入限制、5xx 历史核对和重试、清空失败保留原消息、取消后迟到响应不污染当前或其他文章模型，以及 Unicode 字符完整性、渐进速度 / 时长上限、即时完成、历史不动画、Reduce Motion 和新消息完成上一条展示。

按任务要求未运行 Computer Use、未安装或启动 App；真实服务端联调、窄窗口 / 动态字体布局、Mac Return / Shift+Return 、iOS detent 和渐进展示 / 自动滚动交互仍需运行验收。
