import Foundation
import Testing
@testable import MyRSSKit

@Suite("Article memory caches")
@MainActor
struct ArticleCacheTests {
    @Test func switchingBackRestoresCachedPagesWithoutRequestAndUnreadIsPartOfKey() async {
        let fixture = HTTPFixture { request in
            let query = articleQuery(request)
            return json(200, articlePage([articleJSON(id: query["subscription_id"] ?? "all")], cursor: "next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        let a = ArticleFilter(scope: .subscription("A"))
        let b = ArticleFilter(scope: .subscription("B"))
        await model.setFilter(a)
        await model.setFilter(b)
        await model.setFilter(a)
        #expect(model.articles.map(\.id) == ["A"] && model.nextCursor == "next")
        #expect(!model.isLoading && fixture.requests.count == 2)
        await model.setFilter(ArticleFilter(scope: .subscription("A"), unreadOnly: true))
        #expect(fixture.requests.count == 3 && articleQuery(fixture.requests.last!)["is_read"] == "false")
        await model.setFilter(a)
        #expect(fixture.requests.count == 3 && model.articles.map(\.id) == ["A"])
    }

    @Test func switchingBackRestoresEveryLoadedPage() async {
        let fixture = HTTPFixture { request in
            let query = articleQuery(request)
            if query["subscription_id"] != nil { return json(200, articlePage([])) }
            if query["cursor"] != nil { return json(200, articlePage([articleJSON(id: "a2")], cursor: "third")) }
            return json(200, articlePage([articleJSON()], cursor: "second"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.setFilter(ArticleFilter())
        await model.loadMore()
        await model.setFilter(ArticleFilter(scope: .subscription("B")))
        await model.setFilter(ArticleFilter())
        #expect(model.articles.map(\.id) == ["a1", "a2"] && model.nextCursor == "third")
        #expect(fixture.requests.count == 3)
    }

    @Test func returningToCachedFilterRejectsLateResponseFromOtherFilter() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if articleQuery(request)["subscription_id"] == "B" {
                await gate.wait()
                return json(200, articlePage([articleJSON(id: "late-B")], cursor: "B-next"))
            }
            return json(200, articlePage([articleJSON(id: "cached-A")], cursor: "A-next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.setFilter(ArticleFilter())
        let change = Task { await model.setFilter(ArticleFilter(scope: .subscription("B"))) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        await model.setFilter(ArticleFilter())
        #expect(model.articles.map(\.id) == ["cached-A"] && !model.isLoading)
        await gate.release(); await change.value
        #expect(fixture.requests.count == 2 && model.nextCursor == "A-next")
        #expect(model.knownArticles["late-B"] == nil)
    }

    @Test func staleCacheIsVisibleDuringRefreshAndNewPageReplacesRowsAndCursor() async {
        var time = Date(timeIntervalSince1970: 1_000)
        let gate = ArticleRequestGate()
        let firstPages = RequestCounter()
        let fixture = ArticleHTTPFixture { request in
            let query = articleQuery(request)
            if query["subscription_id"] == "B" { return json(200, articlePage([])) }
            if query["cursor"] == "new-next" { return json(200, articlePage([articleJSON(id: "new-page2")])) }
            if firstPages.next() == 1 { return json(200, articlePage([articleJSON(id: "old")], cursor: "old-next")) }
            await gate.wait()
            return json(200, articlePage([articleJSON(id: "new")], cursor: "new-next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, now: { time })
        await model.setFilter(ArticleFilter())
        await model.setFilter(ArticleFilter(scope: .subscription("B")))
        time.addTimeInterval(61)
        let change = Task { await model.setFilter(ArticleFilter()) }
        await waitForArticleRequest { fixture.requests.count == 3 }
        #expect(model.articles.map(\.id) == ["old"] && model.hasLoaded && model.isRefreshing)
        #expect(model.nextCursor == nil && articleQuery(fixture.requests.last!)["cursor"] == nil)
        await gate.release(); await change.value
        #expect(model.articles.map(\.id) == ["new"] && model.nextCursor == "new-next")
        await model.loadMore()
        #expect(articleQuery(fixture.requests.last!)["cursor"] == "new-next")
        #expect(model.articles.map(\.id) == ["new", "new-page2"])
    }

    @Test func manualRefreshFailureKeepsCacheAndRetryRequestsFirstPage() async {
        let gate = ArticleRequestGate()
        let calls = RequestCounter()
        let fixture = ArticleHTTPFixture { _ in
            switch calls.next() {
            case 1: return json(200, articlePage([articleJSON()], cursor: "old-next"))
            case 2: await gate.wait(); return json(503, problem(503, code: "unavailable", detail: "稍后重试"))
            default: return json(200, articlePage([articleJSON(id: "fresh")], cursor: "fresh-next"))
            }
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let refresh = Task { await model.reload() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        #expect(model.articles.count == 1 && model.hasLoaded && model.isRefreshing)
        await gate.release(); await refresh.value
        #expect(model.articles.map(\.id) == ["a1"] && model.message != nil && !model.isLoading)
        #expect(model.nextCursor == "old-next")
        await model.retryLoading()
        #expect(articleQuery(fixture.requests.last!)["cursor"] == nil)
        #expect(model.articles.map(\.id) == ["fresh"] && model.nextCursor == "fresh-next")
    }

    @Test func filterCacheEvictsLeastRecentlyUsedAndPrunesSharedArticleStore() async {
        let fixture = HTTPFixture { request in
            json(200, articlePage([articleJSON(id: articleQuery(request)["subscription_id"]!)]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, filterCacheLimit: 2)
        func select(_ id: String) async { await model.setFilter(ArticleFilter(scope: .subscription(id))) }
        await select("A"); await select("B"); await select("A"); await select("C")
        #expect(model.knownArticles["B"] == nil)
        await select("A")
        #expect(fixture.requests.count == 3)
        await select("B")
        #expect(fixture.requests.count == 4 && model.articles.map(\.id) == ["B"])
    }

    @Test func cancelledRefreshRestoresCachedCursorWhenReturningToSameScope() async {
        let gate = ArticleRequestGate()
        let calls = RequestCounter()
        let fixture = ArticleHTTPFixture { _ in
            if calls.next() > 1 { await gate.wait() }
            return json(200, articlePage([articleJSON()], cursor: "cached-next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let refresh = Task { await model.reload() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        model.cancelLoading()
        await gate.release(); await refresh.value
        await model.setFilter(ArticleFilter())
        #expect(model.articles.map(\.id) == ["a1"] && model.nextCursor == "cached-next")
        #expect(!model.isLoading && fixture.requests.count == 2)
    }

    @Test func perFilterArticleLimitStopsPagingAndBoundsSharedStore() async {
        let fixture = HTTPFixture { request in
            let second = articleQuery(request)["cursor"] != nil
            return json(200, articlePage(second ? [articleJSON(id: "a2"), articleJSON(id: "a3")] : [articleJSON()], cursor: "next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, articleLimit: 2)
        await model.reload(); await model.loadMore(); await model.loadMore()
        #expect(model.articles.map(\.id) == ["a1", "a2"] && model.nextCursor == nil)
        #expect(model.knownArticles.count == 2 && fixture.requests.count == 2)
    }

    @Test(arguments: [true, false])
    func optimisticStateAndRollbackPropagateAcrossFiltersAndDetail(read: Bool) async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" { await gate.wait(); return json(403, problem(403, code: "forbidden", detail: "拒绝")) }
            if request.url!.path == "/api/v1/articles/a1" { return json(200, articleDetailJSON(read: true)) }
            return json(200, articlePage([articleJSON(read: true)]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        let a = ArticleFilter()
        let b = ArticleFilter(scope: .starred)
        await model.setFilter(a); await model.setFilter(b)
        let detail = try! JSONCoding.decoder().decode(ArticleDetail.self, from: Data(articleDetailJSON(read: true).utf8))
        model.cacheDetail(detail, stateRevision: model.stateRevision(for: "a1"))
        let mutation = Task {
            if read { return await model.setRead(id: "a1", isRead: false) }
            return await model.setStarred(id: "a1", isStarred: true)
        }
        await waitForArticleRequest { fixture.requests.count == 3 }
        await model.setFilter(a)
        #expect(read ? model.articles[0].isRead == false : model.articles[0].isStarred)
        #expect(read ? model.detail(for: "a1")?.article.isRead == false : model.detail(for: "a1")?.article.isStarred == true)
        await model.setFilter(b)
        #expect(read ? model.articles[0].isRead == false : model.articles[0].isStarred)
        await gate.release()
        #expect(await mutation.value == false)
        await model.setFilter(a)
        #expect(model.articles[0].isRead && !model.articles[0].isStarred)
        await model.setFilter(b)
        #expect(model.articles[0].isRead && !model.articles[0].isStarred)
        #expect(model.detail(for: "a1")?.article.isRead == true && model.detail(for: "a1")?.article.isStarred == false)
        #expect(fixture.requests.count == 3)
    }

    @Test func successfulStateWritesStayConsistentInAllCachedViews() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true, starred: true)) }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        await model.setFilter(ArticleFilter(scope: .group("g1")))
        #expect(await model.setStarred(id: "a1", isStarred: true))
        await model.setFilter(ArticleFilter())
        #expect(model.articles[0].isRead && model.articles[0].isStarred)
        #expect(fixture.requests.count == 3)
    }

    @Test func detailCacheReopeningPreservesUnreadAndOnlyExplicitActionsWrite() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                let patch = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Bool]
                return json(200, articleStateJSON(read: patch["is_read"] ?? true, starred: patch["is_starred"] ?? false))
            }
            return json(200, articleDetailJSON())
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let first = ArticleDetailModel(id: "a1", articles: articles)
        await first.load()
        let reopened = ArticleDetailModel(id: "a1", articles: articles)
        #expect(reopened.detail != nil && reopened.article?.isRead == false && !reopened.isLoading)
        await reopened.load()
        #expect(reopened.article?.isRead == false && reopened.detail?.article.isRead == false)
        #expect(fixture.requests.filter { $0.httpMethod == "GET" }.count == 1)
        #expect(fixture.requests.count == 1)
        #expect(await articles.setRead(id: "a1", isRead: true))
        #expect(reopened.article?.isRead == true && first.detail?.article.isRead == true)
        #expect(await articles.setStarred(id: "a1", isStarred: true))
        #expect(first.detail?.article.isStarred == true && reopened.article?.isStarred == true)
    }

    @Test func detailCacheEvictsLeastRecentlyOpenedArticle() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, articleDetailJSON(id: request.url!.lastPathComponent))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client, detailCacheLimit: 2)
        func open(_ id: String) async { await ArticleDetailModel(id: id, articles: articles).load() }
        await open("A"); await open("B"); await open("A"); await open("C")
        #expect(articles.detail(for: "B") == nil && articles.knownArticles["B"] == nil)
        await open("A"); await open("B")
        #expect(fixture.requests.filter { $0.httpMethod == "GET" }.map { $0.url!.lastPathComponent } == ["A", "B", "C", "B"])
    }

    @Test(arguments: ["list", "detail", "write"])
    func unauthorizedClearsEveryCache(source: String) async {
        let fail = CacheFailureSwitch()
        let fixture = HTTPFixture { request in
            if fail.value { return json(401, problem(401, code: "unauthorized", detail: "过期")) }
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, request.url!.path == "/api/v1/articles" ? articlePage([articleJSON()]) : articleDetailJSON())
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        await articles.reload()
        let open = ArticleDetailModel(id: "a1", articles: articles)
        await open.load()
        fail.value = true
        switch source {
        case "list": await articles.reload()
        case "detail": await ArticleDetailModel(id: "other", articles: articles).load()
        default: _ = await articles.setStarred(id: "a1", isStarred: true)
        }
        #expect(articles.articles.isEmpty && articles.knownArticles.isEmpty && open.detail == nil)
        #expect(articles.nextCursor == nil && !articles.hasLoaded)
        fail.value = false
        let rejectedCount = fixture.requests.count
        await articles.setFilter(ArticleFilter())
        await ArticleDetailModel(id: "a1", articles: articles).load()
        #expect(fixture.requests.count == rejectedCount) // Rejected identity stays blocked until replaced.
        let replacement = APIClient(endpoint: testEndpoint, token: "test-replacement-token", session: fixture.session)
        let restored = ArticlesModel(client: replacement)
        await restored.setFilter(ArticleFilter())
        await ArticleDetailModel(id: "a1", articles: restored).load()
        #expect(fixture.requests.suffix(2).map { $0.url!.path } == ["/api/v1/articles", "/api/v1/articles/a1"])
    }

    @Test(arguments: ["address", "token", "clear", "unauthorized"])
    func connectionIdentityChangeClearsRegisteredCaches(change: String) async throws {
        let fixture = HTTPFixture { request in
            switch request.url!.path {
            case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"test-user"}"#)
            case "/api/v1/articles": return json(200, articlePage([articleJSON()]))
            case "/api/v1/articles/a1/state": return json(200, articleStateJSON(read: true))
            default: return json(200, articleDetailJSON())
            }
        }
        defer { fixture.close() }
        let suite = "ArticleCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: defaults, makeSession: { fixture.session })
        #expect(await connection.save(serverURL: "rss.test", token: "test-token"))
        let articles = ArticlesModel(client: try #require(connection.client), connection: connection)
        await articles.reload()
        let detail = ArticleDetailModel(id: "a1", articles: articles)
        await detail.load()
        switch change {
        case "address": _ = await connection.save(serverURL: "other.test", token: nil)
        case "token": _ = await connection.save(serverURL: "rss.test", token: "other-test-token")
        case "clear": await connection.clearToken()
        default: connection.reportUnauthorized()
        }
        #expect(articles.articles.isEmpty && articles.knownArticles.isEmpty && detail.detail == nil)
        #expect(!articles.hasLoaded && articles.nextCursor == nil)
    }

    @Test func clearedCachesRejectLateDetailAndWriteResponses() async {
        let detailGate = ArticleRequestGate()
        let writeGate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" { await writeGate.wait(); return json(200, articleStateJSON(read: true)) }
            if request.url!.lastPathComponent == "a2" { await detailGate.wait(); return json(200, articleDetailJSON(id: "a2")) }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        await articles.reload()
        let detail = ArticleDetailModel(id: "a2", articles: articles)
        let read = Task { await detail.load() }
        let write = Task { await articles.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.count == 3 }
        articles.clearCaches()
        await detailGate.release(); await writeGate.release()
        await read.value
        #expect(await write.value == false)
        #expect(articles.knownArticles.isEmpty && detail.detail == nil && articles.articles.isEmpty)
    }

    @Test func unauthorizedWriteAlsoReversesOptimisticUnreadCount() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(401, problem(401, code: "unauthorized", detail: "过期")) }
            if request.url!.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if request.url!.path == "/api/v1/subscriptions" {
                return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        await library.load()
        let articles = ArticlesModel(client: fixture.client, library: library)
        await articles.reload()
        #expect(library.unreadCount == 8)
        #expect(await articles.setRead(id: "a1", isRead: true) == false)
        #expect(library.unreadCount == 8 && articles.knownArticles.isEmpty)
    }
}

func articleQuery(_ request: URLRequest) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } })
}

private final class CacheFailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
