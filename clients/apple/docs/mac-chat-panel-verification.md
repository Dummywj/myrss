# Mac 问 AI：不显示窗口的验证

2026-11-10，基线 `a552d07d8c92b88a20f195068fe9cede1e821efe`，分支 `test/apple-mac-chat-panel`。

新增 `Tests/MyRSSKitTests/MacChatPanelTests.swift` 的四个自动化测试。真实 `ArticleReaderView` / `ArticleChatPanel` 由 `NSHostingController` 的 `NSHostingView` 承载，窗口不调用任何 order / makeKey / activation 方法；每张截图前断言窗口不可见、不是 key 或 main window。正文和聊天均通过隔离的 URLProtocol stub 返回，没有真实服务器写入，不读取凭据。输入键通过 `NSWindow.sendEvent` 交给真实输入框；测试不调用聊天模型的方法、不设置其 draft、pending 或 reveal。

完整测试原有 `ColumnWidthsTests` 会调用 `orderFront`，本次将其改为隐藏布局，原来的宽度恢复与拖动持久化断言仍通过。产品实现和快捷键没有改动。

## 逐项结果

所有证据位于 `/tmp/mac-chat-panel-verify/`。PNG 由 `cacheDisplay(in:to:)` 生成，旁边的同名 `.ax.txt` 记录真实可访问性内容和坐标。

| 检查 | 结果 | 证据与边界 |
| --- | --- | --- |
| 1. 读者与右侧面板布局；关闭无面板 | 通过 | `01-closed.png`、`02-side-panel-360.png`；实际 reader frame `(0,0,739,800)`，聊天滚动区 `(740,57,360,597.5)`，右侧 360pt，reader 正文仍存在。关闭后 reader 宽度回到 1100pt。 |
| 2. 工具栏开关、真实关闭按钮 | AX 控件操作通过；**鼠标事件路径未验证通过** | `03-toolbar-closed.png`、`04-real-close-button.png`；调用的是实际工具栏控件和 SwiftUI 原关闭按钮的公开 `accessibilityPerformPress` action，没有替代按钮。隐藏窗口中直接合成的 mouseDown/up 未可靠激活工具栏，不能据此声称鼠标点击通过。 |
| 3a. Return 发送、清空 draft、问题出现、思考、渐进回答及完成 | 通过 | `05-return-thinking.png` 至 `08-answer-complete.png`；真实 Return 事件触发一条 stub POST，等待时 gate 挂起回答，之后显示内容从 2 字增长到 18 字，最终完整 300 字。断言来源为真实 AX 文本、输入框和 stub 收到的请求，未手动推进 reveal。 |
| 3b. Shift+Return 不发送 | 通过 | `09a-shift-return-routing-gap.png`；真实 Shift+Return 事件后无 POST、无思考状态。 |
| 3c. Shift+Return 在光标位置插入换行 | **离屏事件检查未通过，不能标为通过** | 在从未成为 key 的窗口中，该事件后真实 field editor 仍为 `abcd`，selection 从 `{2,0}` 变为 `{0,4}`。最接近的独立检查：对同一个真实 NSTextView 执行原生 `insertNewlineIgnoringFieldEditor`，得到 `ab\ncd`、selection `{3,0}`、绑定更新且无 POST，见 `09-shift-return-cursor.png`；这不等于验证 Shift+Return 到该原生命令的映射。不能由此判定前台 App 是否存在产品缺陷。 |
| 3d. 空问题和超过 2000 字不能发送 | 通过 | 空输入 Return 无 POST；2001 字时真实发送按钮 disabled，Return 以及其 AX action 均无 POST，draft 保留，见 `10-too-long-cannot-send.png`。 |
| 4. 切换文章重置至对应会话 | 通过（reader 路由边界） | `11-second-article-conversation.png`、`12-first-article-restored.png`；测试按 MainView 同样的 `.id(articleSelection)` 替换真实 reader，第二篇打开后请求第二篇 history、显示第二篇对话、输入清空且不含第一篇内容，切回显示第一篇 history。未测试 MainView 列表选择的鼠标路径。 |

保留下来的自动化测试对可验证部分做回归断言，测试名与输出明确区分 Shift+Return 的不发送检查和原生编辑命令检查。没有通过跳过失败断言、替换产品控件或修改产品行为来把以上两个事件路径缺口算作成功。

## 破坏 / 恢复验证

以下三个产品变更分别单独施加、运行目标测试并预期失败，然后在 `finally` 中逐字节恢复；产品文件最终与基线完全一致。相关 `.patch`、`.log` 和 `.reverted.txt` 位于证据目录的 `mutations/`。

| 临时破坏 | 测试真实失败 | 记录 |
| --- | --- | --- |
| 工具栏 `chatPresented.toggle()` 改为空 action | `toolbar changes panel visibility` 超时，exit 1 | `toolbar-noop.log` |
| 产品传给真实关闭按钮的 `chatPresented = false` 改为空 callback | `real close button removes panel` 超时，exit 1 | `close-noop.log` |
| 产品 `.onKeyPress(.return)` 改为 `.escape` | `Return clears draft and shows pending question` 超时，exit 1 | `return-handler-wrong-key.log` |

上述三次均以 `Test run with 1 test in 1 suite failed ... with 1 issue` 收尾，证明真实工具栏、真实关闭回调及 Return 处理程序发生回归时测试会失败。

## 完整验证

执行了未加 filter 的完整命令，日志：`/tmp/mac-chat-panel-verify/swift-test-full.log`。

```sh
swift test --package-path clients/apple
```

精确最终汇总：

```text
✔ Test run with 240 tests in 48 suites passed after 20.656 seconds.
```

默认关闭的已有 live/image/snapshot opt-in 测试维持原有 skipped 状态；没有为本任务设置生产 token 或开启真实服务器集成测试。四个新增测试与原有 column-width 测试全部实际执行通过。

macOS 应用仅构建，未启动；日志：`/tmp/mac-chat-panel-verify/macos-build.log`。

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/mac-chat-panel-verify/derived-data \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
```

最终汇总：`** BUILD SUCCEEDED **`。

剩余缺口仅能报告为未验证：隐藏窗口的真实鼠标事件激活，以及 Shift+Return 经 AppKit 默认处理插入换行；未启动或触碰用户正在运行的 MyRSS 来补验这些路径。
