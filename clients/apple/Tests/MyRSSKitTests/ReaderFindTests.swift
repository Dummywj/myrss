import Foundation
import Testing
import WebKit
import MyRSSSharedUI
#if os(macOS)
import AppKit
@testable import MyRSSMacUI
#elseif os(iOS)
@testable import MyRSSiOSUI
#endif

@Suite("In-article find", .serialized)
@MainActor
struct ReaderFindTests {
    @Test func searchesLiterallyAndRestoresTheDOM() async throws {
        let host = makeHost()
        defer { host.web.configuration.userContentController.removeAllScriptMessageHandlers() }
        let body = """
        <p id="first">中文 C++ c++ 202.97.* (BGP) Alpha alpha</p>
        <p id="skip"><script>C++</script><style>/* C++ */</style><noscript>C++</noscript><math><mtext>C++</mtext></math></p>
        <p>202.97.example BGP <mark>Existing mark</mark></p>
        """
        host.apply(content(id: "literal", html: body, lead: "中文 ALPHA"), paneWidth: 600)
        try await waitUntil { try await self.evaluate("!!document.querySelector('#first')", host) as? Bool == true }
        let before = try await evaluate("document.body.textContent", host) as? String

        let session = UUID()
        var result: ReaderFindResult?
        for (query, total) in [("中文", 2), ("aLpHa", 3), ("C++", 2), ("202.97.*", 1), ("(BGP)", 1), ("absent", 0)] {
            result = nil
            let request = ReaderFindRequest(session: session, articleID: "literal", query: query)
            host.updateFind(request) { result = $0 }
            let expected = ReaderFindResult(current: total == 0 ? 0 : 1, total: total)
            try await waitUntil { result == expected }
            let marks = try await evaluate("document.querySelectorAll('mark[data-myrss-find]').length", host) as? Int
            #expect(marks == total)
        }

        let request = ReaderFindRequest(session: session, articleID: "literal", query: "C++")
        host.updateFind(request) { result = $0 }
        try await waitUntil { result == ReaderFindResult(current: 1, total: 2) }
        host.updateFind(.init(session: session, articleID: "literal", query: "")) { result = $0 }
        try await waitUntil { result == .empty }
        try await expectRestoredDOM(host, original: before)
        host.updateFind(request) { result = $0 }
        try await waitUntil { result == ReaderFindResult(current: 1, total: 2) }
        host.clearFind(session: session)
        try await expectRestoredDOM(host, original: before)
        let normalized = try await evaluate("document.querySelector('#first').childNodes.length", host) as? Int
        #expect(normalized == 1)
        let existingMark = try await evaluate("document.querySelector('mark').textContent", host) as? String
        #expect(existingMark == "Existing mark")
        let pageWorld = try await host.web.evaluateJavaScript("typeof myrssFind") as? String
        #expect(pageWorld == "undefined")
        #expect(!host.web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
    }

    @Test func wrapsInBothDirectionsAndRevealsTheActiveMark() async throws {
        let host = makeHost()
        defer { host.web.configuration.userContentController.removeAllScriptMessageHandlers() }
        let gap = String(repeating: "<p>A filler paragraph.</p>", count: 40)
        host.apply(content(id: "scroll", html: "<p>Target one</p>" + gap + "<p>target two</p>" + gap), paneWidth: 600)
        let request = ReaderFindRequest(session: UUID(), articleID: "scroll", query: "target")
        var result: ReaderFindResult?
        host.updateFind(request) { result = $0 }
        try await waitUntil { result == ReaderFindResult(current: 1, total: 2) }
        for (direction, current) in [(-1, 2), (1, 1), (1, 2), (-1, 1)] {
            host.moveFind(request, by: direction)
            try await waitUntil {
                guard result == ReaderFindResult(current: current, total: 2) else { return false }
                return try await self.evaluate("""
                (() => {
                    const active = document.querySelectorAll('mark[data-myrss-find-active]');
                    const match = document.querySelectorAll('mark[data-myrss-find]')[\(current - 1)];
                    if (active.length !== 1 || active[0] !== match) return false;
                    const rect = match.getBoundingClientRect();
                    return rect.top >= 0 && rect.bottom <= window.innerHeight;
                })()
                """, host) as? Bool == true
            }
        }
        // The second match is already onscreen but sits behind the floating card.
        #if os(macOS)
        let cardBottom = ArticleReaderView.compactFindTopPadding + ReaderFindBarLayout.height
        #else
        let cardBottom = ArticleReaderView.findTopPadding + ReaderFindBarLayout.height
        #endif
        let underCard = try await evaluate("""
        (() => {
            const match = document.querySelectorAll('mark[data-myrss-find]')[1];
            window.scrollBy(0, match.getBoundingClientRect().top - \(cardBottom - 12));
            const rect = match.getBoundingClientRect();
            return rect.top > 0 && rect.top < \(cardBottom) && rect.bottom <= window.innerHeight;
        })()
        """, host) as? Bool
        #expect(underCard == true)
        host.moveFind(request, by: 1)
        try await waitUntil {
            guard result == ReaderFindResult(current: 2, total: 2) else { return false }
            return try await self.evaluate("""
            document.querySelector('mark[data-myrss-find-active]').getBoundingClientRect().top >= \(cardBottom)
            """, host) as? Bool == true
        }
    }

    @Test func searchesSwappedBodyAndClearsOnArticleChange() async throws {
        let host = makeHost()
        defer { host.web.configuration.userContentController.removeAllScriptMessageHandlers() }
        let request = ReaderFindRequest(session: UUID(), articleID: "first", query: "C++")
        var result: ReaderFindResult?
        host.apply(content(id: "first", html: "<p>译文 C++ C++</p>"), paneWidth: 600)
        host.updateFind(request) { result = $0 }
        try await waitUntil { result == ReaderFindResult(current: 1, total: 2) }
        for (html, count) in [("<p>Original c++</p>", 1), ("<p>译文 C++ C++</p>", 2)] {
            host.apply(content(id: "first", html: html), paneWidth: 600)
            try await waitUntil { result == ReaderFindResult(current: 1, total: count) }
        }
        host.apply(content(id: "second", html: "<p>New article with C++</p>"), paneWidth: 600)
        try await waitUntil {
            try await self.evaluate("document.querySelector('#content')?.textContent", host) as? String == "New article with C++"
        }
        try await expectRestoredDOM(host, original: "New article with C++")
        result = nil
        host.moveFind(request, by: 1)
        let count = try await evaluate("document.querySelectorAll('mark[data-myrss-find]').length", host) as? Int
        #expect(count == 0)
        #expect(result == nil)
    }

    @Test func plainTextFindCountsBothSectionsAndWraps() {
        let find = ReaderPlainFind(sections: ["中文 C++", "中文 c++ and c++"], query: "C++")
        #expect(find.total == 3)
        #expect(ReaderPlainFind(sections: ["中文", "中文"], query: "中文").total == 2)
        #expect(ReaderPlainFind(sections: ["literal .*", "other"], query: ".*").total == 1)
        _ = find.highlight("中文 c++ and c++", section: 1, active: 3)
        var result = ReaderFindResult(current: 1, total: find.total)
        result.move(by: -1)
        #expect(result.current == 3)
        result.move(by: 1)
        #expect(result.current == 1)
    }

    #if os(macOS)
    @Test func findFieldTakesFocusSelectsQueryAndRoutesShortcuts() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 420, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = MacReaderFindField.Field(frame: .init(x: 0, y: 0, width: 220, height: 28))
        let otherResponder = NSTextField(frame: .init(x: 0, y: 30, width: 220, height: 28))
        let librarySearch = MacArticleSearchField.Field(frame: .init(x: 0, y: 60, width: 220, height: 28))
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(otherResponder)
        window.contentView?.addSubview(librarySearch)
        defer {
            field.stopMonitoring()
            window.contentView = nil
        }
        field.stringValue = "C++"
        #expect(window.makeFirstResponder(otherResponder))
        field.requestFocus(1)
        try await waitUntil {
            let editor = field.currentEditor() as? NSTextView
            return window.firstResponder === editor && editor?.selectedRange() == NSRange(location: 0, length: 3)
        }
        var direction = 0
        var didClose = false
        field.move = { direction = $0 }
        field.close = { didClose = true }
        func event(key: String, modifiers: NSEvent.ModifierFlags = [], keyCode: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: keyCode))
        }
        #expect(field.handleShortcut(try event(key: "g", modifiers: .command, keyCode: 5)))
        #expect(direction == 1)
        #expect(field.handleShortcut(try event(key: "G", modifiers: [.command, .shift], keyCode: 5)))
        #expect(direction == -1)
        let escape = try event(key: "\u{1b}", keyCode: 53)
        #expect(window.makeFirstResponder(librarySearch))
        #expect(!field.handleShortcut(escape))
        #expect(!didClose)
        #expect(window.makeFirstResponder(field))
        #expect(field.handleShortcut(escape))
        #expect(didClose)
    }
    #endif

    private func makeHost() -> ReaderWebHost {
        let host = ReaderWebHost()
        host.web.frame = CGRect(x: 0, y: 0, width: 600, height: 420)
        host.positions = nil
        return host
    }

    private func content(id: String, html: String, lead: String? = nil) -> ReaderWebContent {
        ReaderWebContent(id: id, html: html, lead: lead, fontSize: 17, theme: .original)
    }

    private func evaluate(_ script: String, _ host: ReaderWebHost) async throws -> Any? {
        try await host.web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    private func expectRestoredDOM(_ host: ReaderWebHost, original: String?) async throws {
        try await waitUntil {
            try await self.evaluate("document.querySelectorAll('mark[data-myrss-find]').length", host) as? Int == 0
        }
        let text = try await evaluate("document.body.textContent", host) as? String
        #expect(text == original)
    }

    private func waitUntil(_ predicate: () async throws -> Bool, source: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if try await predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Timed out waiting for reader find", sourceLocation: source)
        throw CocoaError(.userCancelled)
    }
}
