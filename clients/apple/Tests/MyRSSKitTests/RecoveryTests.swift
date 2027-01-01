import Foundation
import Testing
@testable import MyRSSKit

private func recoveryResponse(_ request: URLRequest) -> (Int, [String: String], Data) {
    switch request.url!.path {
    case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
    case "/api/v1/me": return json(200, #"{"id":"test-user"}"#)
    case "/api/v1/groups": return json(200, testGroupsJSON)
    case "/api/v1/subscriptions": return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
    case "/api/v1/articles": return json(200, articlePage([articleJSON()]))
    case "/api/v1/settings": return json(200, settingsJSON)
    default: return json(200, #"{"items":[],"next_cursor":null}"#)
    }
}

@MainActor
private final class RecoveryFixture {
    let suite = "app.myrss.recovery-tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let http: HTTPFixture
    let connection: ConnectionModel

    init(handler: @escaping StubURLProtocol.Handler = recoveryResponse) {
        defaults = UserDefaults(suiteName: suite)!
        http = HTTPFixture(handler: handler)
        let session = http.session
        connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: defaults, makeSession: { session })
    }
    func connect() async -> APIClient {
        #expect(await connection.save(serverURL: "https://rss.test", token: "test-token"))
        return connection.client!
    }
    func close() { http.close(); defaults.removePersistentDomain(forName: suite) }
}

@Suite("Foreground, connectivity and authentication recovery")
@MainActor
struct RecoveryTests {
    @Test func delayedSuccessCannotClearAnotherRequestsOutage() throws {
        let control = RequestControl()
        control.serviceUnavailable()
        let first = try #require(control.outageID)
        control.serviceUnavailable()
        control.serviceRestored(after: first)
        #expect(control.prefersCachedContent)
        let current = try #require(control.outageID)
        control.serviceRestored(after: current)
        #expect(!control.prefersCachedContent)
    }

    @Test(arguments: [401, 422])
    func actionableErrorsStillSurfaceDuringServiceOutage(status: Int) async {
        let fixture = RecoveryFixture { request in
            if request.url?.path == "/api/v1/articles" { return json(503, "{}") }
            if request.httpMethod == "POST" { return json(status, problem(status, code: "rejected", detail: "输入有误")) }
            return recoveryResponse(request)
        }
        defer { fixture.close() }
        let client = await fixture.connect()
        await ArticlesModel(client: client).reload()
        #expect(client.requests.prefersCachedContent)
        let library = LibraryModel(client: client)
        _ = await library.addSubscription(feedURL: "https://example.test/feed", title: "", groupId: nil)
        if status == 401 {
            #expect(fixture.connection.state == .unauthorized && !client.requests.isAuthorized)
        } else {
            #expect(library.message == "输入有误" && client.requests.isAuthorized)
        }
    }

    @Test func foregroundArticleReadDoesNotWaitForHealthCheck() async throws {
        let healthChecks = RequestCounter()
        let releaseHealthCheck = ArticleRequestGate()
        let http = ArticleHTTPFixture { request in
            if request.url?.path == "/health/live", healthChecks.next() > 1 {
                await releaseHealthCheck.wait()
            }
            return recoveryResponse(request)
        }
        let suite = "app.myrss.recovery-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { http.close(); defaults.removePersistentDomain(forName: suite) }
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: defaults,
                                         makeSession: { http.session })
        #expect(await connection.save(serverURL: "https://rss.test", token: "test-token"))
        let client = try #require(connection.client)
        let library = LibraryModel(client: client)
        let articles = ArticlesModel(client: client)
        let recovery = RecoveryModel(connection: connection, library: library, articles: articles,
                                     jobs: JobsModel(client: client, library: library), monitor: nil)
        recovery.setActive(true)
        await waitForArticleRequest { articles.hasLoaded }
        #expect(articles.articles.map(\.id) == ["a1"])
        await releaseHealthCheck.release()
        await recovery.waitForRecovery()
        recovery.stop()
    }

    @Test func foregroundAndNetworkRecoveryCheckConnectionReloadLibraryAndOnlyStaleCurrentFilter() async throws {
        let fixture = RecoveryFixture()
        defer { fixture.close() }
        let client = await fixture.connect()
        let clock = TestClock()
        let library = LibraryModel(client: client)
        let articles = ArticlesModel(client: client, cacheLifetime: 60, now: { clock.now() })
        await articles.setFilter(ArticleFilter(scope: .group("g1"), unreadOnly: true))
        let jobs = JobsModel(client: client, library: library)
        let recovery = RecoveryModel(connection: fixture.connection, library: library, articles: articles, jobs: jobs, monitor: nil)
        defer { recovery.stop() }
        let initial = fixture.http.requests.count
        recovery.setActive(true)
        recovery.recover() // Duplicate signals join one recovery.
        await recovery.waitForRecovery()
        let fresh = Array(fixture.http.requests.dropFirst(initial))
        #expect(fresh.filter { $0.url?.path == "/api/v1/me" }.count == 1)
        #expect(fresh.contains { $0.url?.path == "/api/v1/subscriptions" })
        #expect(!fresh.contains { $0.url?.path == "/api/v1/articles" })
        #expect(library.subscriptions.count == 1)

        let readerRevision = articles.detailRevision
        recovery.setActive(false)
        clock.advance(61)
        let beforeForeground = fixture.http.requests.count
        recovery.setActive(true)
        await recovery.waitForRecovery()
        #expect(articles.detailRevision == readerRevision, "foreground freshness must not restart the reader")
        let restored = Array(fixture.http.requests.dropFirst(beforeForeground))
        #expect(restored.contains { $0.url?.path == "/health/live" })
        #expect(restored.contains { $0.url?.path == "/api/v1/subscriptions" })
        let articleRequest = try #require(restored.first { $0.url?.path == "/api/v1/articles" })
        let query = URLComponents(url: articleRequest.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.contains(URLQueryItem(name: "group_id", value: "g1")))
        #expect(query.contains(URLQueryItem(name: "is_read", value: "false")))

        recovery.setOnline(false)
        let beforeOffline = fixture.http.requests.count
        await library.load()
        await articles.reload()
        await fixture.connection.recheckNow()
        recovery.recover()
        #expect(fixture.http.requests.count == beforeOffline)
        #expect(articles.articles.count == 1 && !articles.isLoading && !library.isLoading)
        clock.advance(61)
        recovery.setOnline(true)
        await recovery.waitForRecovery()
        let online = fixture.http.requests.dropFirst(beforeOffline)
        #expect(online.contains { $0.url?.path == "/api/v1/me" })
        #expect(online.contains { $0.url?.path == "/api/v1/subscriptions" })
        #expect(online.contains { $0.url?.path == "/api/v1/articles" })
        #expect(!recovery.isRecovering && articles.message == nil)
        #expect(fixture.http.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func backgroundAndOfflineSuspendPollingAndResumeUnfinishedJobs() async {
        let polls = RequestCounter()
        let sleeps = RequestCounter()
        let fixture = RecoveryFixture { request in
            if request.url?.path == "/api/v1/jobs/job-1" {
                return json(200, jobJSON(status: polls.next() >= 2 ? "succeeded" : "running"))
            }
            return recoveryResponse(request)
        }
        defer { fixture.close() }
        let client = await fixture.connect()
        let library = LibraryModel(client: client)
        let articles = ArticlesModel(client: client)
        let poller = JobPoller(client: client, sleep: { _ in
            // The second sleep holds an unfinished job across background and offline transitions.
            if sleeps.next() == 2 { try await Task.sleep(for: .seconds(600)) }
            try Task.checkCancellation()
        })
        let jobs = JobsModel(client: client, library: library, poller: poller)
        let recovery = RecoveryModel(connection: fixture.connection, library: library, articles: articles, jobs: jobs, monitor: nil)
        defer { recovery.stop(); jobs.stopAll() }
        jobs.track(JobRef(id: "job-1", type: .refresh)) // Submitted while polling is suspended.
        let suspendedRequests = fixture.http.requests.filter { $0.url?.path == "/api/v1/jobs/job-1" }
        #expect(suspendedRequests.isEmpty)
        recovery.setActive(true)
        await recovery.waitForRecovery()
        await waitForArticleRequest { poller.states["job-1"]?.job?.status == .running }
        recovery.setActive(false)
        #expect(poller.states["job-1"]?.isPolling == false)
        let before = fixture.http.requests.count
        recovery.setOnline(false)
        recovery.setActive(true)
        await recovery.waitForRecovery()
        #expect(fixture.http.requests.count == before)
        #expect(poller.states["job-1"]?.isPolling == false)
        recovery.setOnline(true)
        await recovery.waitForRecovery()
        await waitForArticleRequest { poller.states["job-1"]?.isTerminal == true && poller.states["job-1"]?.isPolling == false }
        #expect(fixture.http.requests.filter { $0.url?.path == "/api/v1/jobs/job-1" }.count == 2)
        #expect(poller.states["job-1"]?.isPolling == false)
    }

    @Test(arguments: ["settings", "library", "articles", "detail", "submission", "poll", "items"])
    func everyFeature401InvalidatesConnectionAndNewTokenRestoresLoading(_ feature: String) async {
        let fixture = RecoveryFixture { request in
            let path = request.url!.path
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token",
               path != "/api/v1/me", !path.hasPrefix("/health/") {
                return json(401, problem(401, code: "invalid_token", detail: "test rejection"))
            }
            return recoveryResponse(request)
        }
        defer { fixture.close() }
        let client = await fixture.connect()
        let library = LibraryModel(client: client)
        let articles = ArticlesModel(client: client, connection: fixture.connection)
        let poller = JobPoller(client: client, sleep: { _ in try Task.checkCancellation() })
        let jobs = JobsModel(client: client, library: library, poller: poller)
        defer { jobs.stopAll() }
        switch feature {
        case "settings": await SettingsModel(client: client).load()
        case "library": await library.load()
        case "articles": await articles.reload()
        case "detail": await ArticleDetailModel(id: "a1", articles: articles).load()
        case "submission": _ = await jobs.importOPML(data: Data("<opml/>".utf8), filename: "test.opml")
        case "poll": await jobs.track(JobRef(id: "job-1", type: .refresh)).value
        default:
            poller.retain(JobRef(id: "job-1", type: .refresh))
            await jobs.loadItems(id: "job-1")
        }
        #expect(fixture.connection.state == .unauthorized)
        #expect(!client.requests.canRequest)
        #expect(await fixture.connection.save(serverURL: "https://rss.test", token: "test-replacement-token"))
        let newClient = fixture.connection.client!
        #expect(newClient !== client && newClient.requests.canRequest)
        let restored = LibraryModel(client: newClient)
        await restored.load()
        #expect(restored.subscriptions.count == 1 && restored.message == nil)
    }

    @Test func cooldownBlocksOtherModelsAndAllowsRetryAtDeadline() async {
        let clock = TestClock()
        let control = RequestControl(now: { clock.now() })
        let attempts = RequestCounter()
        let fixture = HTTPFixture(requests: control) { _ in
            if attempts.next() == 1 {
                return json(429, problem(429, code: "rate_limited", detail: "wait"), headers: ["Retry-After": "7"])
            }
            return json(200, settingsJSON)
        }
        defer { fixture.close() }
        let model = SettingsModel(client: fixture.client)
        await model.load()
        #expect(!control.canRequest && control.remainingSeconds == 7)
        await model.load()
        await LibraryModel(client: fixture.client).load()
        #expect(fixture.requests.count == 1 && !model.isLoading)
        clock.advance(6.1)
        #expect(control.remainingSeconds == 1 && !control.canRequest)
        clock.advance(0.9)
        #expect(control.remainingSeconds == 0 && control.canRequest)
        await model.load()
        #expect(model.saved != nil && model.message == nil && fixture.requests.count == 2)
    }
}
