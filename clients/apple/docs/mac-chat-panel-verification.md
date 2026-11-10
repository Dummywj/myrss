# Mac 问 AI：不显示窗口的验证

2026-11-10，基线 `a552d07d8c92b88a20f195068fe9cede1e821efe`，分支 `test/apple-mac-chat-panel`。初次测试提交为 `50bb1f7`；本报告包含后续键盘映射诊断、最小修复与测试隔离修正。

四个自动化测试位于 `Tests/MyRSSKitTests/MacChatPanelTests.swift`。真实 `ArticleReaderView` / `ArticleChatPanel` 由 `NSHostingController` 的 `NSHostingView` 承载，窗口不调用任何 order / makeKey / activation 方法；每张截图前断言窗口不可见、不是 key 或 main window。正文和聊天均通过隔离 URLProtocol stub 返回，没有真实服务器写入，不读取凭据。键盘输入通过 `NSWindow.sendEvent` 交给真实输入框；测试不调用聊天模型的方法，不设置其 draft、pending 或 reveal，也不直接执行插入换行命令。

完整测试原有 `ColumnWidthsTests` 会调用 `orderFront`，初次提交将其改为隐藏布局，保留宽度恢复与拖动持久化断言。续验的产品改动仅处理 macOS 的 Shift+Return 换行；没有增加快捷键、替换 SwiftUI 输入框或按钮、安装或启动应用，也没有修改全局配置。

## Shift+Return 诊断与修复

对照实验均在从未显示、从未成为 key 的窗口中通过真实 `window.sendEvent` 发送合成键盘事件，证据位于 `/tmp/mac-chat-panel-verify/followup/`：

| 对照 | 实际结果 | 日志 |
| --- | --- | --- |
| 原生 NSTextView，Shift+Return | 映射为 `insertNewline:`，`abcd` 在 caret 2 处变为 `ab\ncd`，selection `{3,0}` | `native-key-probe.log`，探针源代码 `native-key-probe.swift` |
| 无自定义处理的 SwiftUI 纵向 TextField，Shift+Return | `abcd` 不变，selection 变为 `{0,4}` | `plain-vertical-probe.log`，探针源代码 `plain-vertical-probe.swift` |
| 同一个 SwiftUI 纵向 TextField，Option+Return | `ab\ncd`，selection `{3,0}` | 同上 |
| 原产品实现及新的真实键盘断言 | `Shift+Return inserts newline at the caret` 失败，exit 1 | `shift-return-before-fix.log` |

因此，原产品把 Shift+Return 返回 `.ignored` 并不能得到预期换行：它继续执行纵向 TextField 的默认提交处理。隐藏 responder chain 能处理换行事件，对照支持这是产品键位映射问题，而不能继续归因于离屏窗口本身。

最小修复在原 TextField 后放置一个零尺寸、隐藏于可访问性树的原生窗口锚点。Shift+Return 从该输入框自己的 window 取得当前 NSTextView field editor，执行其原生换行 action 并返回 `.handled`，保留 caret / selection；Return 仍走原发送逻辑。没有依赖全局 keyWindow，也没有替换控件或 delegate。所有 AppKit 代码限制在 `#if os(macOS)` 内。

保留的回归测试只设置文本选择区并发送键盘事件，断言真实输入框、AX 状态及 stub 收到的请求。原先测试内直接调用 `insertNewlineIgnoringFieldEditor` 的替代检查已移除。

## 逐项结果

PNG 和同名 `.ax.txt` 位于 `/tmp/mac-chat-panel-verify/`，PNG 由 `cacheDisplay(in:to:)` 生成，AX 文件记录真实控件内容和坐标。

| 检查 | 结果 | 证据与边界 |
| --- | --- | --- |
| 1. 读者与右侧面板布局；关闭无面板 | 通过 | `01-closed.png`、`02-side-panel-360.png`；reader frame `(0,0,739,800)`，聊天滚动区宽 360pt、在 reader 右侧，正文仍存在。关闭后 reader 宽度回到 1100pt。 |
| 2. 工具栏开关、真实关闭按钮 | AX 控件操作通过；**鼠标事件路径未验证通过** | `03-toolbar-closed.png`、`04-real-close-button.png`；实际工具栏控件和原 SwiftUI 关闭按钮的 `accessibilityPerformPress` action，无替代按钮。隐藏窗口合成 mouseDown/up 未可靠激活工具栏，不能声称真实鼠标命中或前台点击路径通过。 |
| 3a. Return 发送、清空 draft、问题出现、思考、渐进回答及完成 | 通过 | `05-return-thinking.png` 至 `08-answer-complete.png`；真实 Return 触发一条 stub POST，gate 挂起回答后观察思考状态，释放后观察部分文本增长及完整 300 字。未手动推进 reveal。 |
| 3b. Shift+Return 不发送、在 caret 插入换行 | 通过 | `09-shift-return-cursor.png`；仅发送 Shift+Return 后实际输入为 `ab\ncd`、selection `{3,0}`，无 POST 或思考状态。 |
| 3c. Shift+Return 替换选区 | 通过 | `09b-shift-return-selection.png`；从 `ab\ncd` 中选中 UTF-16 range `{1,3}`，真实按键后得到 `a\nd`，selection `{2,0}`，无 POST。 |
| 3d. 空问题和超过 2000 字不能发送 | 通过 | 空输入 Return 无 POST；2001 字时真实发送按钮 disabled，Return 以及其 AX action 均无 POST，draft 保留，见 `10-too-long-cannot-send.png`。 |
| 4. 切换文章重置至对应会话 | 通过（reader 路由边界） | `11-second-article-conversation.png`、`12-first-article-restored.png`；使用 MainView 同样的 `.id(articleSelection)` 替换真实 reader，第二篇请求并显示第二篇 history，输入清空且无第一篇内容，切回显示第一篇 history。未测试 MainView 列表选择的鼠标路径。 |

## 全套测试失败的根因与隔离修正

续验第一次完整运行发现既有 `ReadingPositionRestoreTests.positionSurvivesSwitchingArticles` 保存的 fraction 为 0，最终汇总为 `240 tests in 48 suites failed after 29.089 seconds with 1 issue`，日志 `followup/swift-test-full.log`。不能将其解释为单纯构建负载或忽略。

具体干扰来自新测试 fixture：`MacChatHost.make()` 调用 `ReaderWebHost.isolatedForTests()`，后者实际返回 **ReaderWebHost.shared** 并替换 `positions`，但新测试原先未参与已有的 `SharedHostGate`。其他 reader 测试等待滚动保存期间，chat 测试可将保存目标换为另一 store；真实 reader 的 `onDisappear` 也会 flush 该共享 host。

单独诊断在已有 `withSharedHost` 锁持有期间放置 sentinel store，再创建原 chat fixture，观察到 `existing gate held; original store preserved: false`，且 `shared.positions === sentinel` 断言失败，见 `followup/shared-host-before-isolation.log`。这确定了未遵守共享 host 所有权的路径；没有改动阅读位置产品逻辑或原 reader 测试。

修正后的四个 chat 测试通过 `withMacChatHost` 持有已有共享锁，覆盖 store 隔离、整个测试与 **awaited teardown**。退出前恢复先前 store，初始化等待失败也先 await close 再 rethrow。涉及的两个 suite 联合验证通过：

```text
✔ Test run with 8 tests in 2 suites passed after 25.751 seconds.
```

日志 `followup/chat-and-reader-isolated.log`，原失败测试保存 fraction 恢复为 `0.5999597545024651`。

## 破坏 / 恢复验证

四个产品变更分别单独施加，目标测试均以 exit 1 和一条实际 issue 失败，随后 `finally` 逐字节恢复当前产品源码。当前记录位于 `followup/mutations/`，每项有 `.patch`、`.log` 和 `.reverted.txt`：

| 临时破坏 | 必须失败的真实检查 | 记录名 |
| --- | --- | --- |
| 工具栏 `chatPresented.toggle()` 改为空 action | `toolbar changes panel visibility` | `toolbar-noop` |
| 传给原关闭按钮的 `chatPresented = false` 改为空 callback | `real close button removes panel` | `close-noop` |
| `.onKeyPress(.return)` 改为 `.escape` | `Return clears draft and shows pending question` | `return-handler-wrong-key` |
| Shift+Return 将换行固定插在开头 | `Shift+Return inserts newline at the caret` | `shift-newline-wrong-caret` |

初次提交的三项变异记录仍保存在 `mutations/`；续验记录验证了包含本次修复和测试隔离的版本。

## 最终验证

最终未加 filter 的 `swift test --package-path clients/apple` 完整运行汇总：

```text
✔ Test run with 240 tests in 48 suites passed after 25.908 seconds.
```

日志 `followup/swift-test-final.log`。原失败的阅读位置测试保存 fraction 为 `0.5999597545024651`，四个 chat 测试与所有默认启用的原有测试均实际执行通过；原有 live/image/snapshot opt-in 项维持默认 skipped，没有配置生产 token 或跳过新断言。没有在同一未解释失败上反复重跑：先复现 store 所有权破坏、修正隔离并联合验证相关两个 suite，再完成本次最终全套验证。

macOS 和 iOS Simulator 应用构建均完成，仅 build，未启动应用、模拟器或任何测试 UI：

```text
macOS: ** BUILD SUCCEEDED **
iOS Simulator: ** BUILD SUCCEEDED **
```

日志：`followup/macos-build.log`、`followup/ios-build.log`。命令为文档约定的 `xcodebuild ... -scheme MyRSS -configuration Debug`，分别使用 `-destination 'platform=macOS,arch=arm64'` 和 `-destination 'generic/platform=iOS Simulator'`；macOS 使用 ad-hoc 签名，iOS `CODE_SIGNING_ALLOWED=NO`。

会话健康核对记录在 `followup/session-health.json`：本轮 dispatch 后的恢复会话未记录结构化 provider error、`configuration_update` error 或 HTTP 400 error。此核对范围为当前恢复的 Codex rollout；没有另行启动 Codex 子进程，也没有改动任何全局配置。

合并建议：**不要单独合入初次 `50bb1f7`**，它缺少已证明必要的共享 host 隔离。包含本次键盘修复和完整隔离、通过最终检查的分支可合入；验收范围仍保留明确的鼠标路径限制。前台鼠标命中、用户输入法交互与 MainView 列表选择没有通过前台 App 补验；用户运行中的 MyRSS 未被启动、退出或操作。
