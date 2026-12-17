import Foundation
import Testing
@testable import MyRSSKit
#if os(macOS)
import AppKit
@testable import MyRSSMacUI
#endif

@MainActor
@Suite(.serialized)
struct ArticleSearchTests {
    @Test func authenticatedRequestAndLockedResponse() async throws {
        let fixture = HTTPFixture { _ in
            json(200, """
            {"query":"中文 + Swift","mode":"hybrid","total":37,"has_more":true,"items":[{
            "article":\(articleJSON()),"snippet":"中文 + Swift","highlights":["中文","Swift"],"match_source":"body","score":1.25}]}
            """)
        }
        defer { fixture.close() }

        let page = try await fixture.client.searchArticles(query: "  中文 + Swift\n", limit: 50, offset: 20,
                                                          subscriptionID: "sub-1", groupID: "g1",
                                                          isRead: false, isStarred: true, sort: .latest)
        let request = try #require(fixture.requests.first)
        let url = try #require(request.url)
        #expect(url.path == "/api/v1/articles/search")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.value ?? "") }) == [
            "q": "中文 + Swift", "limit": "50", "offset": "20", "sort": "latest", "subscription_id": "sub-1",
            "group_id": "g1", "is_read": "false", "is_starred": "true"
        ])
        #expect(page.query == "中文 + Swift")
        #expect(page.mode == .hybrid)
        #expect(page.total == 37 && page.hasMore)
        let hit = try #require(page.items.first)
        #expect(hit.article == (try article()))
        #expect(hit.snippet == "中文 + Swift" && hit.highlights == ["中文", "Swift"])
        #expect(hit.matchSource == .body && hit.score == 1.25)

        _ = try await fixture.client.searchArticles(query: "test")
        let defaults = try #require(URLComponents(url: fixture.requests[1].url!, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(Dictionary(uniqueKeysWithValues: defaults.map { ($0.name, $0.value ?? "") }) == [
            "q": "test", "limit": "20", "offset": "0", "sort": "relevance"
        ])
    }

    @Test func invalidArgumentsAreRejectedLocally() async {
        let fixture = HTTPFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        for (query, limit, offset) in [(" \n", 20, 0), (String(repeating: "中", count: 201), 20, 0),
                                       ("x", 0, 0), ("x", 51, 0), ("x", 20, -1)] {
            await #expect(throws: APIError.self) {
                try await fixture.client.searchArticles(query: query, limit: limit, offset: offset)
            }
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func debounceAndImmediateSubmit() async throws {
        var queries: [String] = []
        let model = model { request in
            queries.append(request.query)
            return self.page(request.query)
        }
        model.updateQuery("s") { true }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        model.updateQuery("swift") { true }
        try await Task.sleep(for: .milliseconds(300))
        #expect(queries.isEmpty)
        await waitForArticleRequest { !queries.isEmpty }
        #expect(started.duration(to: .now) >= .milliseconds(400))
        #expect(queries == ["swift"])
        model.updateQuery("立即") { true }
        model.submit()
        await waitForArticleRequest(timeout: .milliseconds(250)) { queries.count == 2 }
        #expect(queries == ["swift", "立即"])
    }

    @Test func ignoresAStaleResponseFromTransportThatDoesNotCancel() async throws {
        let gate = ArticleRequestGate()
        var requested: [String] = []
        let old = hit(try article(id: "old"))
        let current = hit(try article(id: "current"))
        let model = model { request in
            requested.append(request.query)
            if request.query == "old" {
                await gate.wait()
                return self.page(request.query, [old])
            }
            return self.page(request.query, [current])
        }
        model.rerun("old")
        await waitForArticleRequest { requested == ["old"] }
        model.rerun("current")
        await waitForArticleRequest { model.hits.map(\.id) == ["current"] }
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.hits.map(\.id) == ["current"])
        #expect(model.articles.knownArticles["old"] == nil)
    }

    @Test func marksStartingAfterDebounceWasScheduledBlockSearchAndSubmit() async throws {
        var requested: [String] = []
        let model = model { request in
            requested.append(request.query)
            return self.page(request.query)
        }
        let input = Input()
        model.updateQuery("前") { !input.marked }
        input.marked = true
        model.submit()
        try await Task.sleep(for: .milliseconds(520))
        #expect(requested.isEmpty && model.recentQueries.isEmpty)
        model.updateQuery("前缀") { !input.marked }
        input.marked = false
        model.submit()
        await waitForArticleRequest { requested.count == 1 }
        #expect(requested == ["前缀"])
    }

    @Test func rerunIgnoresUnsyncedEditorAndUnchangedCompositionCommitRunsSearch() async throws {
        var requested: [String] = []
        let input = Input()
        let model = model { request in
            requested.append(request.query)
            return self.page(request.query)
        }

        model.updateQuery("history query") { false }
        model.rerun("history query")
        await waitForArticleRequest { requested == ["history query"] }

        input.marked = true
        model.updateQuery(" same text ") { !input.marked }
        try await Task.sleep(for: .milliseconds(500))
        #expect(requested == ["history query"])

        input.marked = false
        model.updateQuery(" same text ") { !input.marked }
        await waitForArticleRequest { requested.count == 2 }
        #expect(requested == ["history query", "same text"])
    }

    @Test func clearingQueryCancelsPaginationAndReleasesSearchArticles() async throws {
        let first = hit(try article(id: "first"))
        let late = hit(try article(id: "late"))
        let gate = ArticleRequestGate()
        var requested: [ArticleSearchModel.Request] = []
        let model = model { request in
            requested.append(request)
            if request.offset == 0 { return self.page(request.query, [first], total: 2, more: true) }
            await gate.wait()
            return self.page(request.query, [late], total: 2)
        }
        model.rerun("term")
        await waitForArticleRequest { !model.isLoading }
        #expect(model.articles.knownArticles[first.id] != nil)
        model.loadMore()
        await waitForArticleRequest { requested.count == 2 }
        model.updateQuery(" \n") { true }
        #expect(model.trimmedQuery.isEmpty && model.hits.isEmpty)
        #expect(!model.isLoading && !model.hasMore && model.total == 0)
        #expect(model.articles.knownArticles[first.id] == nil)
        await gate.release()
        model.rerun("next")
        await waitForArticleRequest { !model.isLoading }
        #expect(requested == [.init(query: "term", offset: 0), .init(query: "term", offset: 1),
                              .init(query: "next", offset: 0)])
        #expect(model.hits.map(\.id) == [first.id])
        #expect(model.articles.knownArticles[late.id] == nil)
    }

    @Test func historyKeepsEightUniqueQueriesAndClearPersists() async {
        let name = "ArticleSearchTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = model(defaults: defaults) { request in self.page(request.query) }
        for index in 1...10 {
            model.rerun("Term \(index)")
            await waitForArticleRequest { !model.isLoading }
        }
        model.rerun("term 6")
        await waitForArticleRequest { !model.isLoading }
        #expect(model.recentQueries == ["term 6", "Term 10", "Term 9", "Term 8", "Term 7", "Term 5", "Term 4", "Term 3"])
        let reopened = self.model(defaults: defaults) { request in self.page(request.query) }
        #expect(reopened.recentQueries == model.recentQueries)
        reopened.clearHistory()
        model.begin()
        #expect(model.recentQueries.isEmpty)
    }

    @Test func fallbackCombinesDiskAndMemoryInRelevanceOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ArticleDiskCache(directory: directory)
        let raw = Data((String(articleDetailJSON(id: "disk", subscription: "s2").dropLast()) + """
        ,"ai_summary_html":"<p>In the local <strong>Swift</strong> cache &amp; index.</p>"}
        """).utf8)
        let stored = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
        await cache.save(raw: raw, detail: stored)

        let articles = ArticlesModel(client: APIClient(endpoint: testEndpoint, token: "test", articleCache: cache))
        let memory = try article(id: "memory", title: "Daily update", titleZh: "Swift cache",
                                 read: true, subscription: "s1", published: "2026-11-01T08:00:00Z")
        articles.retainSearchArticles([memory], appending: true, stateSnapshot: [:])
        var attempts = 0
        let model = model(articles: articles) { _ in
            attempts += 1
            throw APIError.transport("fixture")
        }
        model.rerun("SWIFT cAcHe")
        await waitForArticleRequest { !model.isLoading }
        #expect(model.isOffline)
        #expect(model.hits.map(\.id) == ["memory", "disk"])
        let diskHit = try #require(model.hits.last)
        #expect(diskHit.matchSource == .body)
        #expect(diskHit.snippet == "In the local Swift cache & index.")
        #expect(diskHit.highlights == ["SWIFT cAcHe", "SWIFT", "cAcHe"])

        articles.client.requests.isOnline = false
        model.connectivityChanged()
        await waitForArticleRequest { !model.isLoading }
        #expect(model.hits.map(\.id) == ["memory", "disk"])
        #expect(attempts == 1)
    }

    @Test func paginationDeduplicatesTriggersAndOverlappingPages() async throws {
        let a = hit(try article(id: "a"))
        let b = hit(try article(id: "b"))
        let c = hit(try article(id: "c"))
        let gate = ArticleRequestGate()
        var offsets: [Int] = []
        let model = model { request in
            offsets.append(request.offset)
            switch request.offset {
            case 0: return self.page(request.query, [a, b], total: 3, more: true)
            case 2:
                await gate.wait()
                return self.page(request.query, [b, c], total: 3, more: true)
            default: return self.page(request.query, [], total: 3, more: true)
            }
        }
        model.rerun("term")
        await waitForArticleRequest { !model.isLoading }
        model.loadMoreIfNeeded(visibleID: "b")
        model.loadMoreIfNeeded(visibleID: "b")
        model.loadMore()
        await waitForArticleRequest { offsets.count == 2 }
        #expect(offsets == [0, 2])
        await gate.release()
        await waitForArticleRequest { !model.isLoading }
        #expect(model.hits.map(\.id) == ["a", "b", "c"])
        model.loadMore()
        await waitForArticleRequest { !model.isLoading }
        #expect(offsets == [0, 2, 4])
        #expect(!model.hasMore && model.total == 3)
    }

    @Test func searchOnlyArticleUsesReaderAndListStateMutations() async throws {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                let isStarred = String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("is_starred")
                return json(200, articleStateJSON(read: true, starred: isStarred))
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let searchHit = hit(try article())
        let model = model(articles: articles) { request in self.page(request.query, [searchHit]) }
        model.rerun("term")
        await waitForArticleRequest { !model.isLoading }
        #expect(articles.articles.isEmpty)
        let detail = ArticleDetailModel(id: searchHit.id, articles: articles)
        #expect(detail.article?.isRead == false)
        #expect(await articles.setRead(id: searchHit.id, isRead: true))
        #expect(detail.article?.isRead == true && model.hits.first?.article.isRead == true)
        await articles.reload()
        #expect(await articles.setStarred(id: searchHit.id, isStarred: true))
        #expect(articles.articles.first?.isStarred == true)
        #expect(detail.article?.isStarred == true && model.hits.first?.article.isStarred == true)
    }

    #if os(macOS)
    @Test func appKitEscapeRespectsMarkedTextAndClearsCommittedQuery() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 48),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.close() }
        window.isReleasedWhenClosed = false
        let field = MacArticleSearchField.Field(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        let model = model { request in self.page(request.query) }
        field.model = model
        var didClose = false
        field.close = { [weak field] in
            didClose = true
            model.end()
            field?.removeFromSuperview()
        }
        field.delegate = field
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let escape = #selector(NSResponder.cancelOperation(_:))
        editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(field.hasMarkedText)
        #expect(!field.control(field, textView: editor, doCommandBy: escape))
        #expect(field.currentEditor() === editor)
        #expect(!didClose)
        editor.unmarkText()
        #expect(!field.hasMarkedText)
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(model.query == "中文")
        editor.doCommand(by: escape)
        #expect(didClose)
        #expect(model.query.isEmpty && !model.isLoading)
        #expect(field.superview == nil && field.currentEditor() == nil)
    }
    #endif

    private final class Input {
        var marked = false
    }

    private func article(id: String = "a1", title: String = "测试文章", titleZh: String? = nil,
                         read: Bool = false, subscription: String = "sub-1", published: String? = nil) throws -> Article {
        var value = try #require(JSONSerialization.jsonObject(with: Data(articleJSON(id: id, read: read,
            subscription: subscription, published: published).utf8)) as? [String: Any])
        value["title"] = title
        value["title_zh"] = titleZh
        return try JSONCoding.decoder().decode(Article.self, from: JSONSerialization.data(withJSONObject: value))
    }

    private func hit(_ article: Article) -> ArticleSearchHit {
        ArticleSearchHit(article: article, snippet: "example", highlights: ["example"], matchSource: .title, score: 1)
    }

    private func page(_ query: String, _ hits: [ArticleSearchHit] = [], total: Int? = nil,
                      more: Bool = false) -> ArticleSearchResponse {
        ArticleSearchResponse(query: query, mode: .lexical, total: total ?? hits.count, hasMore: more, items: hits)
    }

    private func model(articles: ArticlesModel? = nil, defaults: UserDefaults? = nil,
                       fetch: @escaping (ArticleSearchModel.Request) async throws -> ArticleSearchResponse) -> ArticleSearchModel {
        let articles = articles ?? ArticlesModel(client: APIClient(endpoint: testEndpoint, token: "test"))
        return ArticleSearchModel(articles: articles, defaults: defaults ?? UserDefaults(suiteName: "ArticleSearch.\(UUID())")!,
                                  fetch: fetch)
    }
}
