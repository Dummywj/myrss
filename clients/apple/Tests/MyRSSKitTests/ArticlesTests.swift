import Foundation
import Testing
@testable import MyRSSKit

@Suite("Articles: filters, pagination and optimistic state")
@MainActor
struct ArticlesTests {
    @Test(arguments: [ArticleScope.all, .subscription("sub-1"), .group("group-1"), .starred])
    func publicationSortUsesFirstSeenFallbackAndIgnoresReadState(scope: ArticleScope) async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, articlePage([
                articleJSON(id: "read-newest", read: true, published: "2026-11-03T08:00:00Z"),
                articleJSON(id: "unknown"),
                articleJSON(id: "unread-older", published: "2026-10-01T08:00:00Z"),
                articleJSON(published: "2026-11-02T08:00:00Z"),
            ]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.setFilter(ArticleFilter(scope: scope))
        #expect(model.articles.map(\.id) == ["read-newest", "a1", "unknown", "unread-older"])
        #expect(await model.setRead(id: "a1", isRead: true))
        #expect(model.articles.map(\.id) == ["read-newest", "a1", "unknown", "unread-older"])
    }

    @Test func readInAllArticlesPreservesCursorWithoutReloading() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, articlePage([articleJSON(id: articleQuery(request)["cursor"] == nil ? "a1" : "older")], cursor: articleQuery(request)["cursor"] == nil ? "old-boundary" : nil))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        #expect(model.nextCursor == "old-boundary")
        #expect(await model.setRead(id: "a1", isRead: true))
        #expect(model.nextCursor == "old-boundary" && model.hasMore)
        await model.loadMore()
        #expect(model.articles.map(\.id) == ["a1", "older"] && model.message == nil)
        #expect(articleQuery(fixture.requests.last!)["cursor"] == "old-boundary")
    }

    @Test(arguments: [ArticleScope.all, .subscription("sub +/="), .group("group-1"), .starred])
    func filterMapping(scope: ArticleScope) async throws {
        let fixture = HTTPFixture { _ in json(200, articlePage([])) }
        defer { fixture.close() }
        _ = try await fixture.client.articles(filter: ArticleFilter(scope: scope, unreadOnly: true), cursor: "opaque +/=", limit: 200)
        let request = try #require(fixture.requests.first)
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.contains(URLQueryItem(name: "is_read", value: "false")))
        #expect(query.contains(URLQueryItem(name: "cursor", value: "opaque +/=")))
        #expect(query.contains(URLQueryItem(name: "limit", value: "200")))
        #expect(!(query.contains { $0.name == "subscription_id" } && query.contains { $0.name == "group_id" }))
        switch scope {
        case .all: #expect(query.count == 3)
        case .subscription(let id): #expect(query.contains(URLQueryItem(name: "subscription_id", value: id)))
        case .group(let id): #expect(query.contains(URLQueryItem(name: "group_id", value: id)))
        case .starred: #expect(query.contains(URLQueryItem(name: "is_starred", value: "true")))
        }
    }

    @Test func defaultFilterOmitsAllStateFilters() async throws {
        let fixture = HTTPFixture { _ in json(200, articlePage([])) }
        defer { fixture.close() }
        _ = try await fixture.client.articles()
        let query = URLComponents(url: fixture.requests[0].url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query == [URLQueryItem(name: "limit", value: "100")])
    }

    @Test func followsCursorsUntilNullAndDeduplicatesLoadMore() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            let cursor = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems?.first { $0.name == "cursor" }?.value
            if cursor == "page2" { await gate.wait(); return json(200, articlePage([articleJSON(id: "a2")], cursor: "page3")) }
            if cursor == "page3" { return json(200, articlePage([articleJSON(id: "a3")])) }
            return json(200, articlePage([articleJSON()], cursor: "page2"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let first = Task { await model.loadMore() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        await model.loadMore()
        #expect(fixture.requests.count == 2)
        await gate.release()
        await first.value
        await model.loadMore()
        await model.loadMore()
        #expect(model.articles.map(\.id) == ["a1", "a2", "a3"])
        #expect(model.nextCursor == nil)
        #expect(fixture.requests.count == 3)
    }

    @Test func nearingListEndPrefetchesPageOnce() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if articleQuery(request)["cursor"] != nil {
                await gate.wait()
                return json(200, articlePage([articleJSON(id: "a21")]))
            }
            return json(200, articlePage((1...20).map { articleJSON(id: "a\($0)") }, cursor: "page2"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let prefetch = Task { await model.loadMoreIfNeeded(currentID: "a6") }
        await waitForArticleRequest { fixture.requests.count == 2 }
        await model.loadMoreIfNeeded(currentID: "a6")
        #expect(fixture.requests.count == 2)
        await gate.release()
        await prefetch.value
        #expect(model.articles.count == 21)
    }

    @Test func filterChangeCancelsOldPageAndRejectsItsLateCompletion() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if query.contains(where: { $0.name == "subscription_id" }) {
                return json(200, articlePage([articleJSON(id: "new")]))
            }
            if query.contains(where: { $0.name == "cursor" }) {
                await gate.wait()
                return json(200, articlePage([articleJSON(id: "old-late")], cursor: "stale"))
            }
            return json(200, articlePage([articleJSON()], cursor: "old"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let oldPage = Task { await model.loadMore() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        await model.setFilter(ArticleFilter(scope: .subscription("sub-2")))
        await gate.release()
        await oldPage.value
        #expect(model.articles.map(\.id) == ["new"])
        #expect(model.nextCursor == nil && model.message == nil && !model.isLoading)
        let lastQuery = URLComponents(url: fixture.requests.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(!lastQuery.contains { $0.name == "cursor" })
    }

    @Test func laterPageFailureKeepsContentAndRetryUsesSameCursor() async {
        let calls = RequestCounter()
        let fixture = HTTPFixture { _ in
            switch calls.next() {
            case 1: return json(200, articlePage([articleJSON()], cursor: "next"))
            case 2: return json(503, problem(503, code: "unavailable", detail: "稍后重试"))
            default: return json(200, articlePage([articleJSON(id: "a2")]))
            }
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload(); await model.loadMore()
        #expect(model.articles.count == 1 && model.nextCursor == "next")
        #expect(model.message == nil && !model.isLoading && !model.hasMore)
        await model.retryLoading()
        #expect(model.articles.count == 2 && model.message == nil)
        #expect(fixture.requests[1].url == fixture.requests[2].url)
    }

    @Test func changingScopeImmediatelyClearsRowsAndOldCursor() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if query.contains(where: { $0.name == "group_id" }) {
                await gate.wait()
                return json(200, articlePage([articleJSON(id: "group-article")], cursor: "group-next"))
            }
            return json(200, articlePage([articleJSON()], cursor: "all-next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let change = Task { await model.setFilter(ArticleFilter(scope: .group("group-1"), unreadOnly: true)) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        #expect(model.articles.isEmpty && model.nextCursor == nil && model.isLoading)
        await gate.release(); await change.value
        #expect(model.articles.map(\.id) == ["group-article"] && model.nextCursor == "group-next")
        let query = URLComponents(url: fixture.requests.last!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(!query.contains { $0.name == "cursor" || $0.name == "subscription_id" })
        #expect(query.contains(URLQueryItem(name: "is_read", value: "false")))
    }

    @Test func invalidCursorRestartsFromFirstPage() async {
        let calls = RequestCounter()
        let fixture = HTTPFixture { _ in
            switch calls.next() {
            case 1: return json(200, articlePage([articleJSON()], cursor: "expired"))
            case 2: return json(400, problem(400, code: "invalid_cursor", detail: "invalid"))
            default: return json(200, articlePage([articleJSON(id: "fresh")]))
            }
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload(); await model.loadMore()
        #expect(model.articles.map(\.id) == ["fresh"] && model.nextCursor == nil)
        #expect(fixture.requests.first!.url == fixture.requests.last!.url)
    }

    @Test func reloadDropsCursorAndKeepsExistingContentDuringRequest() async {
        let gate = ArticleRequestGate()
        let calls = RequestCounter()
        let fixture = ArticleHTTPFixture { _ in
            if calls.next() > 1 { await gate.wait(); return json(200, articlePage([])) }
            return json(200, articlePage([articleJSON()], cursor: "next"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let refresh = Task { await model.reload() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        #expect(model.articles.count == 1 && model.nextCursor == nil)
        await gate.release(); await refresh.value
        #expect(model.articles.isEmpty && model.hasLoaded)
        #expect(fixture.requests.first!.url == fixture.requests.last!.url)
    }

    @Test func optimisticReadConfirmsServerValuesAndAdjustsCounts() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" { await gate.wait(); return json(200, articleStateJSON(read: false, starred: true)) }
            if request.url!.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if request.url!.path == "/api/v1/subscriptions" { return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}") }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        await library.load()
        let model = ArticlesModel(client: fixture.client, library: library)
        await model.setFilter(ArticleFilter(unreadOnly: true))
        let mutation = Task { await model.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.contains { $0.httpMethod == "PATCH" } }
        #expect(model.articles.first?.isRead == true && library.unreadCount == 7)
        #expect(model.articles.count == 1)
        await gate.release()
        #expect(await mutation.value)
        #expect(model.articles.first?.isRead == false && model.articles.first?.isStarred == true)
        #expect(library.unreadCount == 8)
        #expect(String(data: fixture.requests.last!.httpBody!, encoding: .utf8) == #"{"is_read":true}"#)
    }

    @Test func failedWriteRollsBackAndRetryOnlySendsModifiedField() async {
        let patches = RequestCounter()
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" {
                if patches.next() == 1 { await gate.wait(); return json(403, problem(403, code: "forbidden", detail: "无权限")) }
                return json(200, articleStateJSON(read: true))
            }
            if request.url!.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if request.url!.path == "/api/v1/subscriptions" { return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}") }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        await library.load()
        let model = ArticlesModel(client: fixture.client, library: library)
        await model.reload()
        let mutation = Task { await model.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.contains { $0.httpMethod == "PATCH" } }
        #expect(library.unreadCount == 7)
        await gate.release()
        #expect(await mutation.value == false)
        #expect(model.articles[0].isRead == false && library.unreadCount == 8)
        #expect(model.stateMessages["a1"] != nil)
        #expect(await model.retryState(id: "a1"))
        #expect(model.articles[0].isRead && library.unreadCount == 7)
        #expect(model.stateMessages["a1"] == nil)
        #expect(fixture.requests.filter { $0.httpMethod == "PATCH" }.allSatisfy {
            String(data: $0.httpBody!, encoding: .utf8) == #"{"is_read":true}"#
        })
    }

    @Test func concurrentWritesAreSerializedAndLastResponseWins() async {
        let gate = ArticleRequestGate()
        let patches = RequestCounter()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" {
                if patches.next() == 1 { await gate.wait(); return json(200, articleStateJSON(read: true)) }
                return json(200, articleStateJSON(read: true, starred: true))
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let first = Task { await model.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        let second = Task { await model.setStarred(id: "a1", isStarred: true) }
        await waitForArticleRequest { model.articles.first?.isStarred == true }
        #expect(fixture.requests.count == 2)
        await gate.release()
        #expect(await first.value)
        #expect(await second.value)
        #expect(model.articles[0].isRead && model.articles[0].isStarred)
        #expect(String(data: fixture.requests.last!.httpBody!, encoding: .utf8) == #"{"is_starred":true}"#)
    }

    @Test func ambiguousFailureRequeriesArticleAndAdoptsCommittedState() async {
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" { throw URLError(.timedOut) }
            if request.url!.path == "/api/v1/articles/a1" { return json(200, articleDetailJSON(read: true)) }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        #expect(await model.setRead(id: "a1", isRead: true) == false)
        #expect(model.articles[0].isRead)
        #expect(model.stateMessages["a1"]?.contains("超时") == true)
        #expect(fixture.requests.map { $0.httpMethod! } == ["GET", "PATCH", "GET"])
    }

    @Test func unreadScopeRetainsReadRowUntilRefreshAndUnreadCountsAreReversible() async {
        let loads = RequestCounter()
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                let body = String(data: request.httpBody!, encoding: .utf8)!
                return json(200, articleStateJSON(read: body.contains("true")))
            }
            if request.url!.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if request.url!.path == "/api/v1/subscriptions" { return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}") }
            return json(200, articlePage(loads.next() == 1 ? [articleJSON()] : []))
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        await library.load()
        let model = ArticlesModel(client: fixture.client, library: library)
        await model.setFilter(ArticleFilter(unreadOnly: true))
        #expect(await model.setRead(id: "a1", isRead: true))
        #expect(model.articles.count == 1 && model.articles[0].isRead && library.unreadCount == 7)
        #expect(await model.setRead(id: "a1", isRead: true))
        #expect(library.unreadCount == 7)
        #expect(await model.setRead(id: "a1", isRead: false))
        #expect(library.unreadCount == 8)
        #expect(await model.setRead(id: "a1", isRead: true))
        await model.reload()
        #expect(model.articles.isEmpty && library.unreadCount == 7)
    }

    @Test func sameFieldQueuedFailureRestoresLastConfirmedValue() async {
        let firstGate = ArticleRequestGate()
        let secondGate = ArticleRequestGate()
        let writes = RequestCounter()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" {
                if writes.next() == 1 { await firstGate.wait(); return json(200, articleStateJSON(read: true)) }
                await secondGate.wait()
                return json(403, problem(403, code: "forbidden", detail: "失败"))
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let first = Task { await model.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        let second = Task { await model.setRead(id: "a1", isRead: false) }
        await waitForArticleRequest { model.articles.first?.isRead == false }
        await firstGate.release()
        #expect(await first.value)
        await waitForArticleRequest { fixture.requests.count == 3 }
        #expect(!model.articles[0].isRead)
        await secondGate.release()
        #expect(await second.value == false)
        #expect(model.articles[0].isRead)
    }

    @Test func queuedWritesRespectRetryAfter() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" {
                await gate.wait()
                return json(429, problem(429, code: "rate_limited", detail: "rate"), headers: ["Retry-After": "30"])
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        let first = Task { await model.setRead(id: "a1", isRead: true) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        let second = Task { await model.setStarred(id: "a1", isStarred: true) }
        await waitForArticleRequest { model.articles.first?.isStarred == true }
        await gate.release()
        #expect(await first.value == false)
        #expect(await second.value == false)
        #expect(fixture.requests.count == 2)
        #expect(!model.articles[0].isRead && !model.articles[0].isStarred)
        #expect(model.stateMessages["a1"]?.contains("秒后重试") == true)
    }

    @Test func unsubscribedStarredArticleDoesNotAdjustUnreadCount() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            if request.url!.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if request.url!.path == "/api/v1/subscriptions" { return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}") }
            return json(200, articlePage([articleJSON(subscription: nil)]))
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        await library.load()
        let model = ArticlesModel(client: fixture.client, library: library)
        await model.reload()
        #expect(await model.setRead(id: "a1", isRead: true))
        #expect(library.unreadCount == 8)
    }

    @Test func rateLimitShowsRetryAfterAndPreventsEarlyRetry() async {
        let fixture = HTTPFixture { _ in json(429, problem(429, code: "rate_limited", detail: "rate"), headers: ["Retry-After": "30"]) }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload(); await model.retryLoading()
        #expect(model.message?.contains("30 秒") == true)
        #expect(fixture.requests.count == 1 && !model.isLoading)
    }

    @Test(arguments: [401, 404, 408])
    func explicitLoadErrors(status: Int) async {
        let fixture = ArticleHTTPFixture { _ in
            if status == 408 { throw URLError(.timedOut) }
            return json(status, problem(status, code: "not_found", detail: "opaque"))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        await model.reload()
        #expect(!model.isLoading && model.articles.isEmpty)
        if status == 408 {
            #expect(model.message == nil && fixture.client.requests.prefersCachedContent)
        } else {
            #expect(model.message?.contains(status == 401 ? "令牌" : "文章不存在或已无权访问") == true)
        }
    }
}
