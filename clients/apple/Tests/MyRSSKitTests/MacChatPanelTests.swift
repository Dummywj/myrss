#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Testing
@testable import MyRSSKit
@testable import MyRSSUI

/// No app launch, window ordering, global events, credentials, or network connection.
/// Key events travel through NSWindow.sendEvent to the real SwiftUI text field.
/// Hidden AppKit toolbar mouse routing is unavailable: buttons use their own AXPress action.
@Suite("Mac chat panel offscreen", .serialized)
@MainActor
struct MacChatPanelTests {
    @Test func readerLayoutToolbarToggleAndRealCloseButton() async throws {
        try await withMacChatHost { host in
            #expect(host.field == nil)
            let closedReader = try #require(host.scrollFrames.first)
            #expect(abs(closedReader.width - 1100) < 1)
            try host.capture("01-closed")

            try await host.toggleChat()
            let frames = host.scrollFrames.sorted { $0.minX < $1.minX }
            #expect(frames.count == 2)
            let reader = try #require(frames.first)
            let panel = try #require(frames.last)
            #expect(abs(panel.width - 360) < 1)
            #expect(reader.width > 700)
            #expect(abs(reader.maxX + 1 - panel.minX) < 1)
            #expect(abs(panel.maxX - 1100) < 1)
            #expect(host.hasText("第一篇正文，读者与对话同时存在。"))
            #expect(host.hasText("第一篇旧对话"))
            print("MAC_CHAT layout reader=\(reader) panel=\(panel)")
            try host.capture("02-side-panel-360")

            try await host.toggleChat()
            #expect(host.field == nil)
            #expect(host.scrollFrames.count == 1)
            #expect(abs(host.scrollFrames[0].width - 1100) < 1)
            try host.capture("03-toolbar-closed")
            try await host.toggleChat()
            try host.pressButton("关闭对话") // The existing SwiftUI close button, never a substitute.
            try await host.wait("real close button removes panel") { host.field == nil }
            #expect(host.scrollFrames.count == 1)
            try host.capture("04-real-close-button")
        }
    }

    @Test func returnSendsThinkingAndProgressiveAnswer() async throws {
        try await withMacChatHost { host in
            try await host.toggleChat()
            let question = "用三句话概括本文的主要发现。"
            try await host.type(question)
            #expect(try host.buttonEnabled("发送"))
            try host.key("\r", code: 36)
            try await host.wait("Return clears draft and shows pending question") {
                host.field?.stringValue == "" && host.hasText("思考中…") && host.hasText(question)
            }
            #expect(await host.backend.questions == [MacChatBackend.Question(article: "mac-a", text: question)])
            try host.capture("05-return-thinking")
            await host.backend.releaseAnswers()
            try await host.wait("answer starts revealing") {
                let answer = host.answer
                return answer != nil && !answer!.isEmpty && answer!.count < MacChatBackend.answer.count
            }
            let first = try #require(host.answer)
            #expect(!host.hasText("思考中…"))
            #expect(host.hasText(question))
            try host.capture("06-answer-revealing")
            try await host.wait("visible answer grows") { (host.answer?.count ?? 0) > first.count + 15 }
            let next = try #require(host.answer)
            #expect(next.hasPrefix(first))
            #expect(next.count < MacChatBackend.answer.count)
            try host.capture("07-answer-more")
            try await host.wait("reveal completes", seconds: 6) { host.answer == MacChatBackend.answer }
            #expect(host.field?.stringValue == "")
            #expect(await host.backend.questions.count == 1)
            try host.capture("08-answer-complete")
            print("MAC_CHAT reveal initial=\(first.count) next=\(next.count) complete=\(host.answer?.count ?? 0)")
        }
    }

    @Test func shiftReturnInsertsAtCursorWithoutSending() async throws {
        try await withMacChatHost { host in
            try await host.toggleChat()
            #expect(try !host.buttonEnabled("发送"))
            try host.focusDraft()
            try host.key("\r", code: 36)
            try await host.pump()
            #expect(host.field?.stringValue == "")
            #expect(await host.backend.questions.isEmpty)

            try await host.type("abcd")
            let editor = try #require(host.field?.currentEditor() as? NSTextView)
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            try host.key("\r", code: 36, modifiers: .shift)
            try await host.wait("Shift+Return inserts newline at the caret") { host.field?.stringValue == "ab\ncd" }
            #expect(editor.selectedRange() == NSRange(location: 3, length: 0))
            #expect(await host.backend.questions.isEmpty)
            #expect(!host.hasText("思考中…"))
            try host.capture("09-shift-return-cursor")

            editor.setSelectedRange(NSRange(location: 1, length: 3))
            try host.key("\r", code: 36, modifiers: .shift)
            try await host.wait("Shift+Return replaces the selection with a newline") { host.field?.stringValue == "a\nd" }
            #expect(editor.selectedRange() == NSRange(location: 2, length: 0))
            #expect(await host.backend.questions.isEmpty)
            try host.capture("09b-shift-return-selection")

            try host.focusDraft()
            host.field?.currentEditor()?.selectAll(nil)
            try host.key(String(repeating: "字", count: 2001), code: 0)
            try await host.wait("2001 characters reach the real binding") { host.field?.stringValue.count == 2001 }
            #expect(try !host.buttonEnabled("发送"))
            try host.key("\r", code: 36)
            try host.pressButton("发送") // A disabled real control must not bypass validation either.
            try await host.pump()
            #expect(host.field?.stringValue.count == 2001)
            #expect(await host.backend.questions.isEmpty)
            #expect(!host.hasText("思考中…"))
            try host.capture("10-too-long-cannot-send")
        }
    }

    @Test func switchingArticleLoadsItsConversationAndDropsDraft() async throws {
        try await withMacChatHost { host in
            try await host.toggleChat()
            #expect(host.hasText("第一篇旧对话"))
            try await host.type("不应带到另一篇的草稿")
            // Same route identity boundary as MainView's ArticleReaderView(...).id(articleSelection).
            // Only navigation input changes; no chat model or state is accessed by the test.
            host.route.article = "mac-b"
            try await host.wait("second reader replaces first") { host.hasText("第二篇正文，拥有独立的对话。") }
            #expect(host.field == nil)
            try await host.toggleChat()
            #expect(host.field?.stringValue == "")
            #expect(host.hasText("第二篇专属对话"))
            #expect(!host.hasText("第一篇旧对话"))
            #expect(!host.hasText("不应带到另一篇的草稿"))
            #expect(await host.backend.historyReads.contains("mac-b"))
            try host.capture("11-second-article-conversation")
            host.route.article = "mac-a"
            try await host.wait("first reader returns") { host.hasText("第一篇正文，读者与对话同时存在。") }
            try await host.toggleChat()
            #expect(host.field?.stringValue == "")
            #expect(host.hasText("第一篇旧对话"))
            #expect(!host.hasText("第二篇专属对话"))
            #expect(await host.backend.questions.isEmpty)
            try host.capture("12-first-article-restored")
        }
    }
}

@MainActor @Observable private final class MacChatRoute {
    var article = "mac-a"
}

@MainActor private struct MacChatReaderRoot: View {
    let route: MacChatRoute
    let articles: ArticlesModel
    let library: LibraryModel
    var body: some View {
        NavigationStack {
            ArticleReaderView(id: route.article, articles: articles, library: library).id(route.article)
        }.environment(ConnectionModel()).frame(width: 1100, height: 800)
    }
}

private actor MacChatBackend {
    struct Question: Equatable, Sendable { let article: String; let text: String }
    static let answer = String(repeating: "本文主要发现：离屏测试通过真实视图验证输入、等待与逐字回答。", count: 10)
    private(set) var questions: [Question] = []
    private(set) var historyReads: [String] = []
    private var answersReleased = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func releaseAnswers() {
        answersReleased = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }

    func respond(_ request: URLRequest) async throws -> (Int, [String: String], Data) {
        let path = request.url!.path
        let id = path.contains("mac-b") ? "mac-b" : "mac-a"
        if path.hasSuffix("/chat") {
            if request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
                let question = body["question"]!
                questions.append(Question(article: id, text: question))
                if !answersReleased { await withCheckedContinuation { waiting.append($0) } }
                return try response(["question": message("u-new", role: "user", text: question),
                                     "answer": message("a-new", role: "assistant", text: Self.answer)])
            }
            historyReads.append(id)
            return try response(["messages": [message("history-\(id)", role: "user", text: id == "mac-a" ? "第一篇旧对话" : "第二篇专属对话")]])
        }
        if path == "/api/v1/annotations" { return json(200, #"{"items":[],"next_cursor":null}"#) }
        if path == "/api/v1/articles/\(id)" {
            var detail = try JSONSerialization.jsonObject(with: Data(articleDetailJSON(id: id).utf8)) as! [String: Any]
            detail["title"] = id == "mac-a" ? "第一篇测试文章" : "第二篇测试文章"
            detail["content_text"] = id == "mac-a" ? "第一篇正文，读者与对话同时存在。" : "第二篇正文，拥有独立的对话。"
            return try response(detail)
        }
        throw URLError(.unsupportedURL)
    }
    private func message(_ id: String, role: String, text: String) -> [String: Any] {
        ["id": id, "role": role, "content": text, "created_at": "2026-11-09T00:00:00Z"]
    }
    private func response(_ body: [String: Any]) throws -> (Int, [String: String], Data) {
        (200, ["Content-Type": "application/json"], try JSONSerialization.data(withJSONObject: body))
    }
}

@MainActor private final class MacChatHost {
    let backend: MacChatBackend
    let route: MacChatRoute
    let fixture: ArticleHTTPFixture
    let window: NSWindow
    let hosting: NSView
    private let output = URL(fileURLWithPath: "/tmp/mac-chat-panel-verify", isDirectory: true)

    private init() throws {
        _ = NSApplication.shared
        // Enable SwiftUI's local AX tree; this changes only this test runner, not the user's app.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        backend = MacChatBackend()
        let backend = backend
        fixture = ArticleHTTPFixture { try await backend.respond($0) }
        route = MacChatRoute()
        let route = route
        let articles = ArticlesModel(client: fixture.client)
        let library = LibraryModel(client: fixture.client)
        let root = MacChatReaderRoot(route: route, articles: articles, library: library)
        // A hosting controller installs the product toolbar into the actual NSWindow.
        let controller = NSHostingController(rootView: root)
        hosting = controller.view
        window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1100, height: 800),
                          styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1100, height: 800))
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    static func make() async throws -> MacChatHost {
        _ = ReaderWebHost.isolatedForTests()
        let host = try MacChatHost()
        do {
            try await host.wait("reader loads") { host.hasText("第一篇正文，读者与对话同时存在。") }
            #expect(!host.window.isVisible && !host.window.isKeyWindow && !host.window.isMainWindow)
            return host
        } catch {
            await host.close()
            throw error
        }
    }
    func close() async {
        window.contentViewController = nil
        window.close()
        // Complete teardown while the caller still owns SharedHostGate: the real
        // reader's onDisappear flushes ReaderWebHost.shared even for a text-only article.
        await backend.releaseAnswers()
        try? await pump()
        fixture.close()
    }

    var field: NSTextField? {
        views(hosting).compactMap { $0 as? NSTextField }.first { $0.isEditable }
    }
    var scrollFrames: [NSRect] {
        views(hosting).compactMap { view in
            guard view is NSScrollView else { return nil }
            return view.convert(view.bounds, to: hosting)
        }
    }
    var answer: String? {
        nodes(hosting).first { ax($0, "accessibilityIdentifier") as? String == "chatAnswer" }
            .flatMap { ax($0, "accessibilityValue") as? String }
    }
    func hasText(_ text: String) -> Bool {
        nodes(hosting).contains { ax($0, "accessibilityValue") as? String == text }
    }
    func button(_ label: String) throws -> NSObject {
        try #require(nodes(hosting).first {
            ax($0, "accessibilityRole") as? String == "AXButton" && ax($0, "accessibilityLabel") as? String == label
        }, "Missing real product button: \(label)")
    }
    func buttonEnabled(_ label: String) throws -> Bool {
        (ax(try button(label), "isAccessibilityEnabled") as? NSNumber)?.boolValue ?? false
    }
    func pressButton(_ label: String) throws { try press(button(label)) }
    func toggleChat() async throws {
        let wasOpen = field != nil
        let item = try #require(window.toolbar?.items.first { $0.label == "问 AI" })
        let realToolbarButton = try #require(item.view?.superview)
        try press(realToolbarButton)
        try await wait("toolbar changes panel visibility") { (self.field != nil) != wasOpen }
        if !wasOpen {
            try await wait("article chat history loaded") {
                self.hasText(self.route.article == "mac-a" ? "第一篇旧对话" : "第二篇专属对话")
            }
        }
    }
    func focusDraft() throws {
        let field = try #require(field)
        #expect(window.makeFirstResponder(field)) // Sets local responder only; never makes the window key.
        field.selectText(nil)
        #expect(field.currentEditor() != nil)
    }
    func type(_ text: String) async throws {
        try focusDraft()
        try key(text, code: 0)
        try await wait("typed characters update the real draft") { self.field?.stringValue == text }
    }
    func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        for type: NSEvent.EventType in [.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
    }
    func pump() async throws {
        for _ in 0..<5 {
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func wait(_ description: String, seconds: Double = 3, until predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        try capture("FAIL-\(description.replacingOccurrences(of: " ", with: "-"))")
        try #require(predicate(), Comment(rawValue: description))
    }
    func capture(_ name: String) throws {
        #expect(!window.isVisible && !window.isKeyWindow && !window.isMainWindow)
        hosting.layoutSubtreeIfNeeded()
        let view = try #require(hosting.superview) // Include the actual toolbar above NSHostingView.
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("\(name).png"))
        let tree = nodes(window).map {
            "\(ax($0, "accessibilityRole") ?? "") \(ax($0, "accessibilityIdentifier") ?? "") \(ax($0, "accessibilityLabel") ?? "") \(ax($0, "accessibilityValue") ?? "") \(ax($0, "accessibilityFrame") ?? "")"
        }.joined(separator: "\n")
        try tree.write(to: output.appendingPathComponent("\(name).ax.txt"), atomically: true, encoding: .utf8)
    }
}

/// ArticleReaderView also touches ReaderWebHost.shared in onDisappear. Its store
/// isolation and complete teardown must therefore coordinate with the existing reader suites.
@MainActor private func withMacChatHost(_ body: (MacChatHost) async throws -> Void) async throws {
    try await withSharedHost {
        let shared = ReaderWebHost.shared
        let previousPositions = shared.positions
        defer { shared.positions = previousPositions }
        let host = try await MacChatHost.make()
        do { try await body(host) }
        catch {
            await host.close()
            throw error
        }
        await host.close()
    }
}

/// SwiftUI's virtual AccessibilityNode implements these public selectors without declaring
/// NSAccessibilityProtocol conformance. Querying public AX selectors also covers native views.
@MainActor private func ax(_ object: NSObject, _ property: String) -> Any? {
    guard object.responds(to: NSSelectorFromString(property)) else { return nil }
    return object.value(forKey: property)
}
@MainActor private func nodes(_ object: NSObject) -> [NSObject] {
    [object] + ((ax(object, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(nodes)
}
@MainActor private func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
@MainActor private func press(_ object: NSObject) throws {
    let selector = NSSelectorFromString("accessibilityPerformPress")
    try #require(object.responds(to: selector))
    typealias Action = @convention(c) (AnyObject, Selector) -> Bool
    let action = unsafeBitCast(object.method(for: selector), to: Action.self)
    _ = action(object, selector) // NSToolbarItemViewer reports false even when it dispatches the button.
}
#endif
