import Foundation
import Testing
@testable import MyRSSKit

private let switchIDs = ["switch-alpha", "switch-beta", "switch-gamma"]

private func switchListArticle(_ id: String) -> String {
    let index = switchIDs.firstIndex(of: id)!
    return articleJSON(id: id, published: "2026-11-0\(5 - index)T08:00:00Z")
}

private func switchArticlePage() -> String { articlePage(switchIDs.map(switchListArticle)) }

private func switchDetail(_ id: String) throws -> (Data, ArticleDetail) {
    let raw = Data(switchListArticle(id).dropLast().appending(
        #", "content_html": "<p>Reader body for \#(id)</p>", "content_source": "rss"}"#).utf8)
    return (raw, try JSONCoding.decoder().decode(ArticleDetail.self, from: raw))
}

@MainActor
struct ArticleSwitchPerformanceTests {
    @Test func speculativeTopReadJoinsOpeningReaderAndDoesNotWarmOtherRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let network = ArticleRequestGate()
        let (session, sessionID) = ArticleStubURLProtocol.session { request in
            let id = request.url!.lastPathComponent
            if id == "articles" { return json(200, switchArticlePage()) }
            await network.wait()
            return (200, ["Content-Type": "application/json"], try switchDetail(id).0)
        }
        defer { session.invalidateAndCancel(); ArticleStubURLProtocol.remove(sessionID) }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: session,
                               maxNetworkRetries: 0, articleCache: ArticleDiskCache(directory: dir))
        let articles = ArticlesModel(client: client)
        await articles.reload()
        articles.scheduleDetailWarmup()
        articles.scheduleDetailWarmup(after: switchIDs[0])
        await waitForArticleRequest { ArticleStubURLProtocol.requests(sessionID).count == 2 }
        let reader = ArticleDetailModel(id: switchIDs[0], articles: articles)
        let load = Task { await reader.load() }
        await waitForArticleRequest { client.detailReads.waiterCount(for: switchIDs[0]) == 2 }
        await network.release()
        await load.value
        #expect(reader.detail?.contentHtml?.contains(switchIDs[0]) == true)
        #expect(ArticleStubURLProtocol.requests(sessionID).map { $0.url!.lastPathComponent } == ["articles", switchIDs[0]])
        #expect(await client.articleCache?.contains(id: switchIDs[0]) == true)
    }

    @Test(arguments: ["scope", "identity", "offline"])
    func cancelledWarmupCannotPublishLateDetail(change: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let network = ArticleRequestGate()
        let (session, sessionID) = ArticleStubURLProtocol.session { request in
            let id = request.url!.lastPathComponent
            if id == "articles" { return json(200, switchArticlePage()) }
            await network.wait()
            return (200, ["Content-Type": "application/json"], try switchDetail(id).0)
        }
        defer { session.invalidateAndCancel(); ArticleStubURLProtocol.remove(sessionID) }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: session,
                               maxNetworkRetries: 0, articleCache: ArticleDiskCache(directory: dir))
        let articles = ArticlesModel(client: client)
        await articles.reload()
        if change == "offline" { client.requests.isOnline = false }
        articles.scheduleDetailWarmup()
        if change == "offline" {
            try await Task.sleep(for: .milliseconds(400))
            #expect(ArticleStubURLProtocol.requests(sessionID).count == 1)
        } else {
            await waitForArticleRequest { ArticleStubURLProtocol.requests(sessionID).count == 2 }
            if change == "identity" { articles.clearCaches() }
            else { await articles.setFilter(ArticleFilter(scope: .starred)) }
            await waitForArticleRequest { client.detailReads.waiterCount(for: switchIDs[0]) == 0 }
        }
        await network.release()
        #expect(articles.detail(for: switchIDs[0]) == nil)
        #expect(await client.articleCache?.contains(id: switchIDs[0]) == false)
    }

    @Test(arguments: [true, false])
    func completedSpeculationOpensImmediatelyAndRevalidatesPendingTranslation(complete: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reads = RequestCounter()
        let (session, sessionID) = ArticleStubURLProtocol.session { request in
            let id = request.url!.lastPathComponent
            if id == "articles" { return json(200, switchArticlePage()) }
            let attempt = reads.next()
            let raw = try switchDetail(id).0
            let status = complete || attempt > 1 ? "done" : "pending"
            let body = String(String(decoding: raw, as: UTF8.self).dropLast())
                + #", "translation":{"lang":"zh","status":"\#(status)","blocks":[]}}"#
            return json(200, body)
        }
        defer { session.invalidateAndCancel(); ArticleStubURLProtocol.remove(sessionID) }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: session,
                               maxNetworkRetries: 0, articleCache: ArticleDiskCache(directory: dir))
        let articles = ArticlesModel(client: client)
        await articles.reload()
        articles.scheduleDetailWarmup(after: switchIDs[0])
        await waitForArticleRequest { articles.detail(for: switchIDs[1]) != nil }
        let reader = ArticleDetailModel(id: switchIDs[1], articles: articles)
        #expect(reader.detail?.translation?.status == (complete ? .done : .pending))
        await reader.load()
        #expect(reader.detail?.translation?.status == .done)
        #expect(ArticleStubURLProtocol.requests(sessionID).filter { $0.url?.lastPathComponent == switchIDs[1] }.count == (complete ? 1 : 2))
    }

    @Test func prewarmMakesDiskBodiesAvailableBeforeReaderLoadWithoutHTTP() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = ArticleDiskCache(directory: dir)
        let (session, sessionID) = ArticleStubURLProtocol.session { request in
            request.url?.lastPathComponent == "articles" ? json(200, switchArticlePage()) : json(500, "{}")
        }
        defer { session.invalidateAndCancel(); ArticleStubURLProtocol.remove(sessionID) }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: session,
                               maxNetworkRetries: 0, articleCache: disk)
        let articles = ArticlesModel(client: client)
        for id in switchIDs {
            let (raw, detail) = try switchDetail(id)
            await disk.save(raw: raw, detail: detail)
        }
        await articles.reload()
        let initialRequests = ArticleStubURLProtocol.requests(sessionID).count
        try #require(initialRequests == 1)
        await articles.prewarmCachedDetails(radius: 1)
        #expect(articles.detail(for: switchIDs[0]) != nil)
        #expect(articles.detail(for: switchIDs[1]) == nil)
        await articles.prewarmCachedDetails(around: switchIDs[1], radius: 1)
        try #require(switchIDs.allSatisfy { articles.detail(for: $0) != nil })
        #expect(ArticleStubURLProtocol.requests(sessionID).count == initialRequests)

        // The disk can disappear after warming. A session-fresh body is still usable on frame zero.
        await disk.removeAll()
        let id = switchIDs[1]
        articles.refreshedDetails.insert(id)
        let detail = ArticleDetailModel(id: id, articles: articles)
        #expect(detail.detail?.contentHtml?.contains(id) == true)
        await detail.load()
        #expect(!detail.isLoading)
        #expect(detail.message == nil)
        #expect(ArticleStubURLProtocol.requests(sessionID).count == initialRequests)
    }
}

#if os(macOS)
import AppKit
import SwiftUI
import WebKit
@testable import MyRSSMacUI

// Treat the offscreen fixture as key so AppKit routes clicks to its content view.
private final class SwitchTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor @Observable
private final class SwitchSelection {
    var id: String?
}

@MainActor
private struct SwitchTestRoot: View {
    @Bindable var selection: SwitchSelection
    let articles: ArticlesModel
    let library: LibraryModel

    var body: some View {
        HStack(spacing: 0) {
            ArticleListView(model: articles, library: library, scope: .all, selection: $selection.id)
                .frame(width: 330)
            if let id = selection.id {
                ArticleReaderView(id: id, articles: articles, library: library)
            }
        }
    }
}

extension ArticleSwitchPerformanceTests {
    @Test func mouseDownAloneSelectsRowAndSwapsBodyWhileWebViewStaysMounted() async throws {
        try await withSharedHost {
            _ = NSApplication.shared
            let network = ArticleRequestGate()
            let fixture = ArticleHTTPFixture { request in
                switch request.url?.lastPathComponent {
                case "articles": return json(200, switchArticlePage())
                case switchIDs[2]:
                    await network.wait()
                    return (200, ["Content-Type": "application/json"], try switchDetail(switchIDs[2]).0)
                default: return json(500, "{}")
                }
            }
            defer { fixture.close(); Task { await network.release() } }
            let articles = ArticlesModel(client: fixture.client)
            let library = LibraryModel(client: fixture.client)
            await articles.reload()
            for id in switchIDs.prefix(2) {
                articles.cacheStoredDetail(try switchDetail(id).1)
            }
            try #require(articles.articles.map(\.id) == switchIDs)
            let selection = SwitchSelection()
            let root = SwitchTestRoot(selection: selection, articles: articles, library: library)
                .environment(ConnectionModel(tokenStore: InMemoryTokenStore()))
            let window = SwitchTestWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1050, height: 700),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hosting = NSHostingView(rootView: root)
            window.contentView = hosting
            let host = ReaderWebHost.isolatedForTests()
            let positionStore = ReadingPositionStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            await positionStore.warmUp()
            host.positions = positionStore
            defer {
                window.contentView = nil
                window.close()
                host.positions = nil
            }
            try #require(await waitForSwitch { findTable(in: hosting)?.numberOfRows == switchIDs.count })
            let table = try #require(findTable(in: hosting))
            selection.id = switchIDs[0]
            try #require(await waitForSwitch { await showsBody(switchIDs[0], in: host) && host.web.window === window })
            let webContainer = try #require(host.web.superview)
            let documentURL = host.web.url
            let before = host.documentMutationCount
            _ = try await host.web.evaluateJavaScript("document.documentElement.dataset.switchTest = 'same-document'",
                                                     in: nil, contentWorld: .defaultClient)

            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let row = table.rect(ofRow: 1)
            let point = table.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
            let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
            let start = ContinuousClock.now
            NSApp.sendEvent(down)
            try #require(selection.id == switchIDs[1], "The selection binding must change before mouse-up")
            let selectionTime = start.duration(to: .now)
            #expect(!host.web.isHidden)
            try #require(await waitForSwitch {
                #expect(host.web.window === window)
                #expect(host.web.superview === webContainer)
                #expect(!host.web.isHidden)
                return await showsBody(switchIDs[1], in: host)
            })
            print("Article switch measurement: mouseDown to selection \(selectionTime), mouseDown to new DOM \(start.duration(to: .now))")
            #expect(host.documentMutationCount == before + 1)
            #expect(host.web.url == documentURL)
            let marker = try await host.web.evaluateJavaScript("document.documentElement.dataset.switchTest",
                                                               in: nil, contentWorld: .defaultClient)
            #expect(marker as? String == "same-document")
            #expect(fixture.requests.count == 1)

            try #require(await waitForSwitch { table.selectedRow == 1 })
            #expect(window.firstResponder === table)
            let arrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)
            let downArrow = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: 125))
            // The offscreen window has no WindowServer key dispatch. Drive its verified first responder.
            let missStart = ContinuousClock.now
            table.keyDown(with: downArrow)
            try #require(await waitForSwitch {
                selection.id == switchIDs[2] && fixture.requests.count == 2
            })
            #expect(articles.detail(for: switchIDs[2]) == nil)
            #expect(host.web.superview === webContainer)
            #expect(host.web.window === window)
            #expect(host.documentMutationCount == before + 1)
            let responseRelease = ContinuousClock.now
            await network.release()
            try #require(await waitForSwitch { await showsBody(switchIDs[2], in: host) })
            print("Article miss measurement: arrow to pending request \(missStart.duration(to: responseRelease)), response release to visible DOM \(responseRelease.duration(to: .now))")
            #expect(host.web.superview === webContainer)
            #expect(host.documentMutationCount == before + 2)
        }
    }
}

@MainActor private func findTable(in root: NSView) -> NSTableView? {
    if let table = root as? NSTableView { return table }
    return root.subviews.lazy.compactMap(findTable).first
}

@MainActor private func waitForSwitch(_ ready: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
        if await ready() { return true }
        try? await Task.sleep(for: .milliseconds(3))
    } while ContinuousClock.now < deadline
    return false
}

@MainActor private func showsBody(_ id: String, in host: ReaderWebHost) async -> Bool {
    guard !host.web.isHidden else { return false }
    let body = try? await host.web.evaluateJavaScript("document.getElementById('content')?.textContent || ''",
                                                      in: nil, contentWorld: .defaultClient)
    return (body as? String)?.contains("Reader body for \(id)") == true
}
#endif
