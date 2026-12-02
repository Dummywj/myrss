import AppKit
import Foundation
import Testing
import WebKit
@testable import MyRSSKit
@testable import MyRSSUI

@Suite
@MainActor
struct ReaderPaginationTests {
    @Test func preferenceDefaultsToScrollAndPersistsLocally() {
        let suite = "myrss.pagination.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ClientPreferences(defaults: defaults)
        #expect(preferences.readingMode == .scroll)
        preferences.readingMode = .paged
        #expect(ClientPreferences(defaults: defaults).readingMode == .paged)
        defaults.set("unknown", forKey: "myrss.prefs.readingMode")
        #expect(ClientPreferences(defaults: defaults).readingMode == .scroll)
    }

    @Test func spreadsClampAndRoundTrip() {
        let first = ReaderPagination(totalPages: 10, columnsPerSpread: 2, spreadIndex: -1)
        #expect(first.pageLabel == "1–2 / 10")
        #expect(first.totalSpreads == 5)
        #expect(first.spreadIndex(for: .nan) == 0)
        #expect(first.spreadIndex(for: 3) == 4)
        let last = ReaderPagination(totalPages: 9, columnsPerSpread: 2, spreadIndex: 100)
        #expect(last.pageLabel == "9 / 9")
        #expect(last.progress == 1)
        let single = ReaderPagination(totalPages: 12, columnsPerSpread: 1, spreadIndex: 2)
        #expect(single.pageLabel == "3 / 12")
        #expect(single.totalSpreads == 12)
        for columns in [1, 2] {
            for index in 0..<ReaderPagination(totalPages: 17, columnsPerSpread: columns, spreadIndex: 0).totalSpreads {
                let page = ReaderPagination(totalPages: 17, columnsPerSpread: columns, spreadIndex: index)
                #expect(page.spreadIndex(for: page.progress) == index)
            }
        }
        #expect(ReaderPagination(totalPages: 0, columnsPerSpread: 2, spreadIndex: 17).progress == 1)
    }

    @Test func onlyLandscapeIPadWithAnOpenArticleUsesAnImmersiveSpread() {
        let immersive = ReaderPagination.isImmersive(isPad: true, width: 1180, height: 820, hasArticle: true)
        #expect(immersive)
        #expect(ReaderPagination.columnsPerSpread(immersive: immersive, mode: .paged) == 2)
        #expect(ReaderPagination.columnsPerSpread(immersive: immersive, mode: .scroll) == 1)
        #expect(ReaderPagination.columnsPerSpread(immersive: false, mode: .paged) == 1)
        #expect(!ReaderPagination.isImmersive(isPad: true, width: 820, height: 1180, hasArticle: true))
        #expect(!ReaderPagination.isImmersive(isPad: true, width: 1180, height: 820, hasArticle: false))
        #expect(!ReaderPagination.isImmersive(isPad: false, width: 852, height: 393, hasArticle: true))
    }

    @Test func generatesColumnLayoutOnlyForPagedDocuments() throws {
        let scroll = ArticleHTML.document(body: "<p>Body</p>", fontSize: 17, dark: false)
        #expect(!scroll.contains("column-count"))
        #expect(scroll.contains(#"<body><div id="content"><p>Body</p>"#))
        let paged = ArticleHTML.document(body: "<p>Body</p>", fontSize: 17, dark: true, readingMode: .paged,
                                         columnsPerSpread: 2, pagedTitle: "A < B", pagedMeta: "Source · Author")
        #expect(paged.contains("column-fill: auto"))
        #expect(paged.contains("column-count: 2"))
        #expect(paged.contains("break-inside: avoid; max-height"))
        #expect(paged.contains("break-after: avoid"))
        #expect(paged.contains(#"<header class="reader-page-header"><h1>A &lt; B</h1><p>Source · Author</p>"#))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let fixture = try decoder.decode(ArticleDetail.self, from: Data("""
        {"id":"share","feed_id":"feed","title":"Share","summary":"Full vertical text","is_read":false,"is_starred":false,
         "first_seen_at":"2026-12-02T12:00:00Z","content_source":"feed"}
        """.utf8))
        let header = ReaderHeaderView.Model(title: "Share", meta: "", badge: nil, isRead: false,
                                            isStarred: false, canOpen: false, translationLabel: nil)
        let share = try #require(MacArticleShareDocument(
            detail: fixture, showingTranslation: false, showingTranslatedTitle: false, header: header,
            fontSize: 17, titleSize: 24, dark: false, locale: Locale(identifier: "en_GB")))
        #expect(!share.html.contains("column-count"))
        #expect(share.html.contains("Full vertical text"))
    }

    @Test func webKitAlignsTwoPageSpreadsAndRevealsAFindMatch() async throws {
        let host = ReaderWebHost()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-pages-\(UUID()).json")
        let store = ReadingPositionStore(fileURL: file)
        await store.warmUp()
        host.positions = store
        defer { try? FileManager.default.removeItem(at: file) }
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 900, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host.web
        host.web.frame.size = CGSize(width: 900, height: 500)
        defer { window.contentView = nil }
        let prose = String(repeating: "<p>A paragraph of realistic fixture prose with multiple lines of text.</p>", count: 120)
        let content = ReaderWebContent(id: "paged-find", html: prose + "<p>needle</p>", fontSize: 17, dark: false,
                                       readingMode: .paged, columnsPerSpread: 2, pagedTitle: "Page one")
        host.apply(content, paneWidth: 900)
        for _ in 0..<100 where host.pages.pagination == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        if host.pages.pagination == nil {
            let diagnostic = try await host.web.evaluateJavaScript("""
            [typeof myrssPages, document.readyState, innerWidth, innerHeight,
             document.querySelector('#reader-page-viewport')?.clientWidth ?? -1];
            """, in: nil, contentWorld: .defaultClient)
            Issue.record("Paged document did not report its layout. WebKit state: \(String(describing: diagnostic))")
        }
        let first = try #require(host.pages.pagination)
        #expect(first.totalPages > 4)
        #expect(first.spreadIndex == 0)
        let geometry = try await host.web.evaluateJavaScript("""
        const flow = document.getElementById('reader-page-flow');
        const width = document.getElementById('reader-page-viewport').clientWidth;
        const first = flow.getBoundingClientRect().left;
        myrssPages.go(1);
        [first - flow.getBoundingClientRect().left, width, window.scrollY];
        """, in: nil, contentWorld: .defaultClient) as? [Double]
        let measured = try #require(geometry)
        #expect(abs(measured[0] - measured[1]) < 0.01)
        #expect(measured[2] == 0)

        let findSession = UUID()
        host.updateFind(.init(session: findSession, articleID: content.id, query: "needle")) { _ in }
        for _ in 0..<100 where host.pages.pagination?.progress != 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(host.pages.pagination?.progress == 1)
        let matchIsVisible = try await host.web.evaluateJavaScript("""
        (() => {
            const match = document.querySelector('[data-myrss-find-active]')?.getBoundingClientRect();
            return !!match && match.left >= 0 && match.right <= innerWidth && match.bottom <= innerHeight;
        })()
        """) as? Bool
        #expect(matchIsVisible == true)

        await withCheckedContinuation { continuation in
            host.flushPosition { continuation.resume() }
        }
        let saved = await store.position(for: content.id)
        #expect(saved?.fraction == 1)

        host.clearFind(session: findSession)
        var scrolling = content
        scrolling.readingMode = .scroll
        host.apply(scrolling, paneWidth: 900)
        var scrollFraction = 0.0
        for _ in 0..<100 {
            if let value = try? await host.web.evaluateJavaScript(
                "window.scrollY / Math.max(1, document.documentElement.scrollHeight - innerHeight)"
            ) as? Double {
                scrollFraction = value
                if value > 0.95 { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(scrollFraction > 0.95)

        host.apply(content, paneWidth: 900)
        for _ in 0..<100 where host.pages.pagination?.progress != 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(host.pages.pagination?.progress == 1)
    }
}
