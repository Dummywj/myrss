import Foundation
import Testing
@testable import MyRSSKit

private func offlineArticle(_ id: String, day: Int = 2, read: Bool = false, starred: Bool = false,
                            subscription: String = "sub-1") -> String {
    articleJSON(id: id, read: read, starred: starred, subscription: subscription,
                published: String(format: "2026-11-%02dT08:00:00Z", day))
}

private func offlineDetail(_ id: String, html: String = "", cover: String? = nil) throws -> Data {
    var fields = try #require(JSONSerialization.jsonObject(with: Data(offlineArticle(id).utf8)) as? [String: Any])
    fields["content_html"] = html
    fields["content_source"] = "rss"
    fields["cover_image_url"] = cover
    return try JSONSerialization.data(withJSONObject: fields)
}

private func decodedArticle(_ value: String) throws -> Article {
    try JSONCoding.decoder().decode(Article.self, from: Data(value.utf8))
}

private func query(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
        .queryItems?.first(where: { $0.name == name })?.value
}

private func imageResponse(_ request: URLRequest) -> (Int, [String: String], Data) {
    (200, ["Content-Type": "image/png"], Data((query(request, "w") ?? "original").utf8))
}

@MainActor
private final class OfflineFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-offline-\(UUID().uuidString)")
    let suite = "app.myrss.offline-tests.\(UUID().uuidString)"
    let session: URLSession
    let sessionID: String
    let defaults: UserDefaults
    let store: OfflineStore
    let disk: ArticleDiskCache
    let client: APIClient
    let library: LibraryModel
    let articles: ArticlesModel
    let manager: OfflineCacheManager
    var imageDirectory: URL { directory.appendingPathComponent("images") }
    var requests: [URLRequest] { ArticleStubURLProtocol.requests(sessionID) }
    var imageFiles: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: imageDirectory.path)) ?? [])
    }

    init(limit: Int = 2, handler: @escaping ArticleStubURLProtocol.Handler) {
        (session, sessionID) = ArticleStubURLProtocol.session(handler)
        defaults = UserDefaults(suiteName: suite)!
        store = OfflineStore(directory: directory.appendingPathComponent("offline"))
        disk = ArticleDiskCache(directory: directory.appendingPathComponent("articles"))
        client = APIClient(endpoint: testEndpoint, token: "test-token", session: session, maxNetworkRetries: 0,
                           articleCache: disk, imageCacheDirectory: directory.appendingPathComponent("images"), offlineStore: store)
        library = LibraryModel(client: client, offlineStore: store)
        articles = ArticlesModel(client: client, library: library, offlineStore: store)
        manager = OfflineCacheManager(client: client, offlineStore: store, articles: articles, library: library,
                                      defaults: defaults, articleLimit: limit)
    }

    func seedBody(_ id: String) async throws {
        let data = try offlineDetail(id)
        await disk.save(raw: data, detail: try JSONCoding.decoder().decode(ArticleDetail.self, from: data))
    }

    func close() {
        session.finishTasksAndInvalidate()
        ArticleStubURLProtocol.remove(sessionID)
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
struct OfflineCacheTests {
    @Test func proxyOutagePreservesCachedReadingSearchAndImageVariants() async throws {
        let fixture = OfflineFixture { request in
            if request.url?.query == "w=960" { return imageResponse(request) }
            return (503, ["Content-Type": "text/html"], Data("<h1>Service Unavailable</h1>".utf8))
        }
        defer { fixture.close() }
        let source = "/api/v1/images/a"
        _ = try await fixture.client.imageData(for: source + "?w=960")
        #expect(try await fixture.client.imageData(for: source).0 == Data("960".utf8))
        #expect(await fixture.client.cachedImageData(for: source) == nil, "Online reads can upgrade the fallback")
        #expect(!fixture.client.requests.prefersCachedContent, "An isolated image failure is not an API outage")
        try await fixture.seedBody("cached")
        let cached = try decodedArticle(offlineArticle("cached", starred: true))
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [cached]))
        await fixture.articles.hydrateFromOfflineStore()
        let search = ArticleSearchModel(articles: fixture.articles, defaults: fixture.defaults)
        search.rerun("测试文章")
        await waitForArticleRequest { !search.isLoading }
        #expect(search.isOffline && search.message == nil && search.hits.map(\.id) == ["cached"])
        #expect(fixture.client.requests.isOnline && fixture.client.requests.prefersCachedContent)
        let count = fixture.requests.count
        await fixture.articles.setFilter(ArticleFilter(scope: .starred))
        #expect(fixture.articles.articles.map(\.id) == ["cached"] && fixture.articles.message == nil)
        let reader = ArticleDetailModel(id: "cached", articles: fixture.articles)
        await reader.load()
        #expect(reader.detail != nil && reader.message == nil)
        let missing = ArticleDetailModel(id: "missing", articles: fixture.articles)
        await missing.load()
        #expect(missing.isMissingOffline && !missing.isLoading)
        #expect(try await fixture.client.imageData(for: source + "?w=1600").0 == Data("960".utf8))
        #expect(fixture.requests.count == count)
    }

    @Test func failedWriteQueuesWithoutLosingRowsNewerThanOfflineIndex() async throws {
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" { return json(503, "{}") }
            return json(200, articlePage([offlineArticle("a1"), offlineArticle("fresh")]))
        }
        defer { fixture.close() }
        await fixture.articles.setFilter(ArticleFilter(unreadOnly: true))
        #expect(await fixture.articles.setRead(id: "a1", isRead: true))
        #expect(await fixture.articles.setStarred(id: "fresh", isStarred: true))
        #expect(fixture.articles.articles.map(\.id) == ["fresh"])
        #expect(fixture.articles.articles.first?.isStarred == true)
        #expect(fixture.articles.stateMessages.isEmpty && fixture.articles.pendingMutationCount == 2)
        #expect(fixture.requests.map(\.httpMethod) == ["GET", "PATCH"])
        #expect(await fixture.store.loadOutbox().count == 2)
    }

    @Test func concurrentProxyFailuresShareOneRecoveryAndReplayQueuedEditsWithoutPathChange() async throws {
        let failures = ArticleRequestGate()
        let retry = ArticleRequestGate()
        let health = RequestCounter()
        let groups = RequestCounter()
        let subscriptions = RequestCounter()
        let pages = RequestCounter()
        let fixture = OfflineFixture { request in
            switch request.url!.path {
            case "/health/live" where health.next() != 2, "/health/ready":
                return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"test-user"}"#)
            case "/api/v1/groups" where groups.next() > 1: return json(200, testGroupsJSON)
            case "/api/v1/subscriptions" where subscriptions.next() > 1:
                return json(200, articlePage([subscriptionJSON()]))
            case "/api/v1/articles" where pages.next() > 1:
                return json(200, articlePage([offlineArticle("a1", read: true, starred: true)]))
            case "/api/v1/articles/a1/state" where request.httpMethod == "PATCH":
                return json(200, articleStateJSON(read: true, starred: true))
            default:
                await failures.wait()
                return (503, ["Content-Type": "text/html"], Data("proxy offline".utf8))
            }
        }
        defer { fixture.close() }
        let session = fixture.session
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: fixture.defaults, makeSession: { session })
        #expect(await connection.save(serverURL: "https://rss.test", token: "test-token"))
        let client = try #require(connection.client)
        let library = LibraryModel(client: client, offlineStore: fixture.store)
        let articles = ArticlesModel(client: client, library: library, connection: connection, offlineStore: fixture.store)
        let jobs = JobsModel(client: client, library: library)
        let recovery = RecoveryModel(connection: connection, library: library, articles: articles, jobs: jobs, monitor: nil)
        defer { recovery.stop() }
        let retries = RequestCounter()
        recovery.sleep = { delay in
            #expect(delay == .seconds(5) && retries.next() == 1)
            await retry.wait()
        }
        let subscription = try JSONCoding.decoder().decode(Subscription.self, from: Data(subscriptionJSON().utf8))
        await fixture.store.saveLibrarySnapshot(LibrarySnapshot(groups: [], subscriptions: [subscription]))
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await library.hydrateFromOfflineStore()
        await articles.hydrateFromOfflineStore()
        let before = fixture.requests.count
        recovery.setActive(true)
        await waitForArticleRequest { fixture.requests.count >= before + 3 }
        await failures.release()
        await recovery.waitForRecovery()
        #expect(client.requests.isOnline && client.requests.prefersCachedContent)
        #expect(connection.state == .unavailable && library.message == nil && articles.message == nil)
        #expect(library.subscriptions == [subscription] && articles.articles.map(\.id) == ["a1"])
        #expect(!articles.isLoading && !library.isLoading && jobs.message == nil)
        #expect(await articles.setRead(id: "a1", isRead: true))
        #expect(await articles.setStarred(id: "a1", isStarred: true))
        #expect(articles.stateMessages.isEmpty && articles.pendingMutationCount == 1)
        #expect(!fixture.requests.contains { $0.httpMethod == "PATCH" })
        await retry.release()
        await waitForArticleRequest { !client.requests.prefersCachedContent }
        await recovery.waitForRecovery()
        #expect(articles.pendingMutationCount == 0 && !library.isIncomplete)
        #expect(await fixture.store.loadOutbox().isEmpty)
        #expect(articles.articles.first?.isRead == true && articles.articles.first?.isStarred == true)
        #expect(fixture.requests.filter { $0.httpMethod == "PATCH" }.count == 1)
        #expect(fixture.requests.filter { $0.url?.path == "/health/live" }.count == 3)
    }

    @Test func listRefreshLetsOfflineDownloadCompleteAndVisibleReaderFetchFreshBody() async throws {
        let response = ArticleRequestGate()
        let details = RequestCounter()
        let fixture = OfflineFixture { request in
            if request.url!.lastPathComponent == "articles" { return json(200, articlePage([offlineArticle("a1")])) }
            let count = details.next()
            if count == 1 { await response.wait() }
            return (200, ["Content-Type": "application/json"], try offlineDetail("a1", html: "<p>body \(count)</p>"))
        }
        defer { fixture.close() }
        let download = Task { await fixture.manager.syncNow() }
        await waitForArticleRequest { fixture.client.detailReads.waiterCount(for: "a1") == 1 }
        await fixture.articles.reload()
        #expect(fixture.manager.isSyncing)
        let reader = ArticleDetailModel(id: "a1", articles: fixture.articles)
        let open = Task { await reader.load() }
        await waitForArticleRequest { fixture.client.detailReads.waiterCount(for: "a1") == 2 }
        #expect(fixture.requests.filter { $0.url?.lastPathComponent == "a1" }.count == 1)
        await response.release()
        await download.value
        await open.value
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(reader.detail?.contentHtml == "<p>body 2</p>")
        #expect(await fixture.disk.load(id: "a1")?.detail.contentHtml == "<p>body 2</p>")
    }

    @Test func readerDeadlineDoesNotCancelSharedOfflineDownload() async throws {
        let response = ArticleRequestGate()
        let fixture = OfflineFixture { request in
            if request.url!.lastPathComponent == "articles" { return json(200, articlePage([offlineArticle("a1")])) }
            await response.wait()
            return (200, ["Content-Type": "application/json"], try offlineDetail("a1", html: "<p>retained</p>"))
        }
        defer { fixture.close() }
        let download = Task { await fixture.manager.syncNow() }
        await waitForArticleRequest { fixture.client.detailReads.waiterCount(for: "a1") == 1 }
        await #expect(throws: APIError.timedOut) {
            try await fixture.client.readerArticleWithRaw(id: "a1", timeout: .milliseconds(50))
        }
        #expect(fixture.manager.isSyncing)
        #expect(fixture.client.detailReads.waiterCount(for: "a1") == 1)
        await response.release()
        await download.value
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(fixture.requests.filter { $0.url?.lastPathComponent == "a1" }.count == 1)
        #expect(await fixture.disk.load(id: "a1")?.detail.contentHtml == "<p>retained</p>")
    }

    @Test func offlineStoreCoalescesCleansCorruptFilesAndPreservesOutbox() async throws {
        let fixture = OfflineFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        let store = fixture.store
        let now = Date(timeIntervalSince1970: 100)
        await store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: false), now: now)
        await store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isStarred: true), now: now)
        await store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true), now: now.addingTimeInterval(1))
        let expected = [PendingArticleStateMutation(articleId: "a1", isRead: true, isStarred: true, updatedAt: now.addingTimeInterval(1))]
        #expect(await store.loadOutbox() == expected)
        let corrupted = await store.directory.appendingPathComponent("articles-index.json")
        try Data("bad".utf8).write(to: corrupted)
        #expect(await store.loadArticleIndex() == nil)
        #expect(!FileManager.default.fileExists(atPath: corrupted.path))
        await store.saveArticleIndex(OfflineArticleIndex(articles: []))
        await store.saveLibrarySnapshot(LibrarySnapshot(groups: [], subscriptions: []))
        await store.clearCachedContent()
        #expect(await store.loadArticleIndex() == nil)
        #expect(await store.loadLibrarySnapshot() == nil)
        #expect(await store.loadOutbox() == expected)
    }

    @Test func chronologicalTopMergesReadAndUnreadDeduplicatesAndCaps() async throws {
        let fixture = OfflineFixture { request in
            if query(request, "is_read") == "true" {
                return json(200, articlePage([offlineArticle("overlap", day: 9, read: true), offlineArticle("recent-read", day: 8, read: true)]))
            }
            return json(200, articlePage([offlineArticle("overlap", day: 9), offlineArticle("older-unread", day: 4)]))
        }
        defer { fixture.close() }
        let merged = try await fixture.client.latestArticlesChronological(limit: 3)
        #expect(merged.map(\.id) == ["overlap", "recent-read", "older-unread"])
        #expect(merged.prefix(2).map(\.isRead) == [true, true])
        let capped = try await fixture.client.latestArticlesChronological(limit: 2)
        #expect(capped.map(\.id) == ["overlap", "recent-read"])
        #expect(fixture.requests.count == 4)
        #expect(Set(fixture.requests.compactMap { query($0, "limit") }) == ["2", "3"])
    }

    @Test func articleDiskCacheEnforcesCountAndPrunesByID() async throws {
        let fixture = OfflineFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        let clock = TestClock()
        let cache = ArticleDiskCache(directory: fixture.directory.appendingPathComponent("bounded"), limitCount: 2, now: clock.now)
        for id in ["a", "b", "c"] {
            let raw = try offlineDetail(id)
            await cache.save(raw: raw, detail: try JSONCoding.decoder().decode(ArticleDetail.self, from: raw))
            clock.advance(1)
        }
        #expect(await cache.count == 2)
        #expect(await cache.load(id: "a") == nil)
        #expect(await cache.load(id: "b")?.detail.article.id == "b")
        await cache.prune(keeping: ["c"])
        #expect(await cache.count == 1)
        #expect(await cache.load(id: "c")?.detail.article.id == "c")
    }

    @Test func largeImageServesEverySmallerWidthFromOneDiskEntry() async throws {
        let fixture = OfflineFixture(handler: imageResponse)
        defer { fixture.close() }
        let source = "/api/v1/images/a"
        _ = try await fixture.client.imageData(for: source + "?w=1600")
        for width in [480, 800, 1440, 1600] {
            let (data, mime) = try await fixture.client.imageData(for: source + "?w=\(width)")
            #expect(data == Data("1600".utf8))
            #expect(mime == "image/png")
        }
        #expect(fixture.requests.count == 1)
        #expect(fixture.imageFiles == [DiskLRUCache.fileName(for: source)])
    }

    @Test(arguments: [960, 1600]) func zoomUsesCachedWidthWhileOffline(width: Int) async throws {
        let fixture = OfflineFixture(handler: imageResponse)
        defer { fixture.close() }
        let source = "/api/v1/images/a"
        _ = try await fixture.client.imageData(for: source + "?w=\(width)")
        // A fresh API client has no in-memory image entries.
        let cold = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                             imageCacheDirectory: fixture.imageDirectory)
        cold.requests.isOnline = false
        #expect(try await cold.imageData(for: source).0 == Data(String(width).utf8))
        #expect(fixture.requests.count == 1)
    }

    @Test func imageUpgradeReplacesCanonicalEntryAndPruneRemovesLegacyDuplicates() async throws {
        let fixture = OfflineFixture(handler: imageResponse)
        defer { fixture.close() }
        let source = "/api/v1/images/a"
        let old = source + "?w=480"
        let other = "/api/v1/images/orphan"
        let seed = DiskLRUCache(directory: fixture.imageDirectory, limitBytes: 4096)
        await seed.insert(Data([1]), tag: "image/png|800", forKey: source + "?w=800")
        await seed.insert(Data([2]), tag: "image/png|480", forKey: other)
        _ = try await fixture.client.imageData(for: old)
        #expect(fixture.imageFiles.count == 3)
        _ = try await fixture.client.imageData(for: source + "?w=1600")
        #expect(fixture.imageFiles.count == 3)
        let disk = DiskLRUCache(directory: fixture.imageDirectory, limitBytes: 4096)
        #expect(await disk.value(forKey: source)?.tag == "image/png|1600")
        await fixture.client.pruneImages(keeping: [source])
        #expect(fixture.imageFiles == [DiskLRUCache.fileName(for: source)])
        #expect(fixture.requests.compactMap { query($0, "w") } == ["480", "1600"])
    }

    @Test func extractionReadsCoverAndImageAttributesOnly() throws {
        let raw = try offlineDetail("a", html: """
            <iframe src="https://youtube.test/embed/a"></iframe><video src="https://video.test/a"></video>
            <img src="/api/v1/images/a?w=480"><IMG DATA-SRC='https://cdn.test/lazy?a=1&amp;b=2'>
            <img data-original=../orig.jpg src="data:image/png;base64,x"><img src='ftp://cdn.test/a'>
            <img data-src="/api/v1/images/a?w=1600">
            """, cover: "/api/v1/images/cover?w=800")
        let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
        #expect(ImageVariants.extractImageSources(from: detail, baseURL: ArticleHTML.browserURL(detail.article.url)) == [
            "/api/v1/images/cover", "/api/v1/images/a", "https://cdn.test/lazy?a=1&b=2", "https://article.test/orig.jpg"
        ])
    }

    @Test func precacheCapsPrunesAndReusesBodiesAndImagesWithThreeInFlight() async throws {
        let gates = (0..<5).map { _ in ArticleRequestGate() }
        let fixture = OfflineFixture { request in
            switch request.url!.lastPathComponent {
            case "articles":
                let read = query(request, "is_read") == "true"
                return json(200, articlePage(read ? [offlineArticle("second", day: 4, read: true)] : [offlineArticle("first", day: 5), offlineArticle("excluded", day: 3)]))
            case "first":
                let html = (0..<5).map { "<img src='/api/v1/images/i\($0)'>" }.joined()
                return (200, ["Content-Type": "application/json"], try offlineDetail("first", html: html))
            case "second": return (200, ["Content-Type": "application/json"], try offlineDetail("second"))
            case "orphan": return imageResponse(request)
            default:
                let name = request.url!.lastPathComponent
                if let index = Int(name.dropFirst()), gates.indices.contains(index) {
                    await gates[index].wait()
                    return imageResponse(request)
                }
                return json(500, "{}")
            }
        }
        defer { fixture.close() }
        try await fixture.seedBody("excluded")
        _ = try await fixture.client.imageData(for: "/api/v1/images/orphan")
        let work = Task { await fixture.manager.syncNow() }
        await waitForArticleRequest { fixture.requests.filter { $0.url!.lastPathComponent.hasPrefix("i") }.count >= 3 }
        let firstWave = fixture.requests.filter { $0.url!.lastPathComponent.hasPrefix("i") }
        #expect(firstWave.count == 3)
        // No response has been released, so a fourth request would exceed the cap.
        try await Task.sleep(for: .milliseconds(30))
        #expect(fixture.requests.filter { $0.url!.lastPathComponent.hasPrefix("i") }.count == 3)
        for gate in gates { await gate.release() }
        await work.value
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(fixture.manager.syncCompleted == 2)
        #expect(fixture.manager.cachedArticleCount == 2)
        #expect(await fixture.disk.load(id: "excluded") == nil)
        #expect(await fixture.store.loadArticleIndex()?.articles.map(\.id) == ["first", "second"])
        #expect(fixture.imageFiles == Set((0..<5).map { DiskLRUCache.fileName(for: "/api/v1/images/i\($0)") }))
        let before = fixture.requests.count
        await fixture.manager.syncNow()
        #expect(fixture.requests.dropFirst(before).map { $0.url!.path } == ["/api/v1/articles", "/api/v1/articles"])
        #expect(!fixture.manager.lastSyncIncomplete)
    }

    @Test func precacheUsesStoredImageRefsAndMarksFreshBodiesRevalidated() async throws {
        let fixture = OfflineFixture { request in
            switch request.url!.lastPathComponent {
            case "articles":
                let list = query(request, "is_read") == "false" ? [offlineArticle("cached"), offlineArticle("fresh")] : []
                return json(200, articlePage(list))
            case "fresh": return (200, ["Content-Type": "application/json"], try offlineDetail("fresh"))
            case "indexed-image", "unindexed-image": return imageResponse(request)
            default: return json(500, "{}")
            }
        }
        defer { fixture.close() }
        let raw = try offlineDetail("cached", html: "<img src='/api/v1/images/unindexed-image'>")
        await fixture.disk.save(raw: raw, detail: try JSONCoding.decoder().decode(ArticleDetail.self, from: raw))
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("cached"))],
            imageRefs: ["cached": ["/api/v1/images/indexed-image"]], lastSyncedAt: Date()))

        await fixture.manager.syncNow()
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(fixture.articles.refreshedDetails == ["fresh"])
        #expect(await fixture.store.loadArticleIndex()?.imageRefs["cached"] == ["/api/v1/images/indexed-image"])
        let paths = fixture.requests.map { $0.url!.lastPathComponent }
        #expect(paths.filter { $0 == "indexed-image" }.count == 1)
        #expect(!paths.contains("unindexed-image"))
        #expect(!paths.contains("cached"))
        #expect(paths.filter { $0 == "fresh" }.count == 1)
        await ArticleDetailModel(id: "fresh", articles: fixture.articles).load()
        #expect(fixture.requests.count == paths.count)
    }

    @Test func onlinePrecachePreservesPaginationAndSkipsDeletedArticle() async throws {
        let fixture = OfflineFixture(limit: 3) { request in
            switch request.url!.lastPathComponent {
            case "articles":
                if query(request, "is_read") == "false" {
                    return json(200, articlePage([offlineArticle("deleted", day: 6), offlineArticle("cached", day: 5)]))
                }
                if query(request, "is_read") == "true" { return json(200, articlePage([])) }
                if query(request, "cursor") != nil { return json(200, articlePage([offlineArticle("page2")])) }
                return json(200, articlePage([offlineArticle("page1")], cursor: "after-first"))
            case "deleted": return json(404, "{}")
            case "cached": return (200, ["Content-Type": "application/json"], try offlineDetail("cached"))
            default: return json(500, "{}")
            }
        }
        defer { fixture.close() }
        await fixture.articles.reload()
        await fixture.manager.syncNow()
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(await fixture.store.loadArticleIndex()?.articles.map(\.id) == ["cached"])
        #expect(fixture.articles.articles.map(\.id) == ["page1"])
        #expect(fixture.articles.nextCursor == "after-first")
        await fixture.articles.loadMore()
        #expect(Set(fixture.articles.articles.map(\.id)) == ["page1", "page2"])
    }

    @Test func precachePersistsPendingOutboxOverlayWhenReplayFails() async throws {
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" { return json(503, "{}") }
            if request.url!.lastPathComponent == "articles" {
                return json(200, articlePage(query(request, "is_read") == "false" ? [offlineArticle("a1")] : []))
            }
            return (200, ["Content-Type": "application/json"], try offlineDetail("a1"))
        }
        defer { fixture.close() }
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true, isStarred: true))
        await fixture.manager.syncNow()
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(fixture.articles.pendingMutationCount == 1)
        #expect(fixture.articles.articles.first?.isStarred == true)
        let index = await fixture.store.loadArticleIndex()
        #expect(index?.articles.first?.isRead == true)
        #expect(index?.articles.first?.isStarred == true)
    }

    @Test(arguments: [false, true]) func interruptedPrecacheKeepsPreviousContent(rateLimited: Bool) async throws {
        let gate = ArticleRequestGate()
        let fixture = OfflineFixture { request in
            switch request.url!.lastPathComponent {
            case "articles":
                return json(200, articlePage(query(request, "is_read") == "false" ? [offlineArticle("new")] : []))
            case "new":
                await gate.wait()
                if rateLimited { return json(429, "{}", headers: ["Retry-After": "60"]) }
                return (200, ["Content-Type": "application/json"], try offlineDetail("new"))
            default: return imageResponse(request)
            }
        }
        defer { fixture.close() }
        try await fixture.seedBody("old")
        let index = OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("old"))], imageRefs: ["old": ["/api/v1/images/old"]])
        await fixture.store.saveArticleIndex(index)
        _ = try await fixture.client.imageData(for: "/api/v1/images/old")
        let sync = Task { await fixture.manager.syncNow() }
        await waitForArticleRequest { fixture.requests.contains { $0.url!.lastPathComponent == "new" } }
        if !rateLimited { fixture.client.requests.isOnline = false }
        await gate.release()
        await sync.value
        #expect(fixture.manager.lastSyncIncomplete)
        #expect(await fixture.store.loadArticleIndex() == index)
        #expect(await fixture.disk.contains(id: "old"))
        #expect(fixture.imageFiles == [DiskLRUCache.fileName(for: "/api/v1/images/old")])
    }

    @Test func clearCancelsInFlightSyncAndPreservesOutboxFile() async throws {
        let gate = ArticleRequestGate()
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" { return json(503, "{}") }
            if request.url!.lastPathComponent == "articles" {
                return json(200, articlePage(query(request, "is_read") == "false" ? [offlineArticle("new")] : []))
            }
            if request.url!.lastPathComponent == "download" {
                await gate.wait()
                return imageResponse(request)
            }
            if request.url!.lastPathComponent == "new" {
                return (200, ["Content-Type": "application/json"], try offlineDetail("new", html: "<img src='/api/v1/images/download'>"))
            }
            return imageResponse(request)
        }
        defer { fixture.close() }
        try await fixture.seedBody("old")
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("old"))]))
        _ = try await fixture.client.imageData(for: "/api/v1/images/old")
        await fixture.store.enqueueMutation(articleId: "old", patch: ArticleStatePatch(isRead: true))
        let sync = Task { await fixture.manager.syncNow() }
        await waitForArticleRequest { fixture.requests.contains { $0.url!.lastPathComponent == "download" } }
        await fixture.manager.clearCache()
        await gate.release()
        await sync.value
        #expect(!fixture.manager.isSyncing)
        #expect(!fixture.manager.lastSyncIncomplete)
        #expect(await fixture.disk.count == 0)
        #expect(fixture.imageFiles.isEmpty)
        #expect(await fixture.store.loadArticleIndex() == nil)
        #expect(await fixture.store.loadOutbox().map(\.articleId) == ["old"])
        let outboxPath = await fixture.store.directory.appendingPathComponent("state-outbox.json").path
        #expect(FileManager.default.fileExists(atPath: outboxPath))
    }

    @Test func offlineColdLaunchLoadsLibraryAndFiltersNestedGroupsAndUnread() async throws {
        let fixture = OfflineFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        let groups = [FeedGroup(id: "parent", name: "Parent", parentId: nil), FeedGroup(id: "child", name: "Child", parentId: "parent")]
        let subscriptions = try [("sub-1", "child"), ("sub-2", "parent"), ("sub-3", nil)].map { id, group in
            try JSONCoding.decoder().decode(Subscription.self, from: Data(subscriptionJSON(id: id, group: group).utf8))
        }
        await fixture.store.saveLibrarySnapshot(LibrarySnapshot(groups: groups, subscriptions: subscriptions))
        let items = try [offlineArticle("child-unread", day: 5, starred: true),
                         offlineArticle("parent-read", day: 4, read: true, starred: true, subscription: "sub-2"),
                         offlineArticle("elsewhere", day: 3, subscription: "sub-3")].map(decodedArticle)
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: items))
        fixture.client.requests.isOnline = false
        await fixture.library.hydrateFromOfflineStore()
        await fixture.articles.hydrateFromOfflineStore()
        #expect(fixture.library.groups == groups)
        #expect(fixture.library.subscriptions == subscriptions)
        let cases: [(ArticleFilter, [String])] = [
            (.init(), ["child-unread", "parent-read", "elsewhere"]),
            (.init(scope: .starred), ["child-unread", "parent-read"]),
            (.init(scope: .group("parent")), ["child-unread", "parent-read"]),
            (.init(scope: .group("child")), ["child-unread"]),
            (.init(scope: .subscription("sub-2")), ["parent-read"]),
            (.init(unreadOnly: true), ["child-unread", "elsewhere"]),
            (.init(scope: .starred, unreadOnly: true), ["child-unread"])
        ]
        for (filter, expected) in cases {
            await fixture.articles.setFilter(filter)
            #expect(fixture.articles.articles.map(\.id) == expected)
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func offlineMutationsSurviveRestartAndUpdateLocalFiltersAndUnreadCount() async throws {
        let fixture = OfflineFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        let subscription = try JSONCoding.decoder().decode(Subscription.self, from: Data(subscriptionJSON().utf8))
        await fixture.store.saveLibrarySnapshot(LibrarySnapshot(groups: [], subscriptions: [subscription]))
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        fixture.client.requests.isOnline = false
        await fixture.library.hydrateFromOfflineStore()
        await fixture.articles.hydrateFromOfflineStore()
        await fixture.articles.setFilter(ArticleFilter(unreadOnly: true))
        #expect(await fixture.articles.setRead(id: "a1", isRead: true))
        #expect(fixture.articles.articles.isEmpty)
        #expect(fixture.library.unreadCount == subscription.unreadCount - 1)
        #expect(await fixture.articles.setStarred(id: "a1", isStarred: true))
        await fixture.articles.setFilter(ArticleFilter(scope: .starred))
        #expect(fixture.articles.articles.map(\.id) == ["a1"])
        let cold = ArticlesModel(client: fixture.client, library: fixture.library, offlineStore: fixture.store)
        await cold.hydrateFromOfflineStore()
        #expect(cold.pendingMutationCount == 1)
        #expect(cold.articles.first?.isRead == true)
        #expect(cold.articles.first?.isStarred == true)
        #expect(fixture.requests.isEmpty)
    }

    @Test func freshServerStateReplacesOfflineFlagsAndOnlineWritePersists() async throws {
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: false, starred: true)) }
            return json(200, articlePage([offlineArticle("a1", read: true, starred: true)]))
        }
        defer { fixture.close() }
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await fixture.articles.hydrateFromOfflineStore()
        await fixture.articles.reload()
        #expect(fixture.articles.articles.first?.isRead == true)
        #expect(fixture.articles.articles.first?.isStarred == true)
        fixture.client.requests.isOnline = false
        await fixture.articles.reload()
        #expect(fixture.articles.articles.first?.isRead == true)
        #expect(fixture.articles.articles.first?.isStarred == true)
        fixture.client.requests.isOnline = true
        #expect(await fixture.articles.setRead(id: "a1", isRead: false))
        let diskState = await fixture.store.loadArticleIndex()?.articles.first
        #expect(diskState?.isRead == false)
        #expect(diskState?.isStarred == true)
    }

    @Test func manualReloadReplaysOutboxBeforeLoadingPage() async throws {
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, articlePage([offlineArticle("a1", read: true)]))
        }
        defer { fixture.close() }
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true))
        await fixture.articles.hydrateFromOfflineStore()
        #expect(fixture.articles.pendingMutationCount == 1)
        await fixture.articles.reload(invalidateDetails: true)
        #expect(fixture.requests.map(\.httpMethod) == ["PATCH", "GET"])
        #expect(await fixture.store.loadOutbox().isEmpty)
    }

    @Test func refreshPublishesWhileOutboxIsStalledAndKeepsOptimisticUnreadMembership() async throws {
        let releasePatch = ArticleRequestGate()
        let fixture = OfflineFixture { request in
            if request.httpMethod == "PATCH" {
                await releasePatch.wait()
                return json(200, articleStateJSON(read: true))
            }
            return json(200, articlePage([offlineArticle("a1"), offlineArticle("new")], cursor: "more"))
        }
        defer { fixture.close() }
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true))
        fixture.client.requests.isOnline = false
        await fixture.articles.hydrateFromOfflineStore()
        await fixture.articles.setFilter(ArticleFilter(unreadOnly: true))
        fixture.client.requests.isOnline = true

        let canceledRefresh = Task { await fixture.articles.reload() }
        await waitForArticleRequest { fixture.requests.count == 1 }
        canceledRefresh.cancel()
        let refresh = Task { await fixture.articles.reload() }
        await waitForArticleRequest(timeout: .seconds(3)) { fixture.articles.nextCursor == "more" }
        #expect(fixture.articles.articles.map(\.id) == ["new"])
        #expect(fixture.articles.knownArticles["a1"]?.isRead == true)
        #expect(fixture.articles.pendingMutationCount == 1)
        #expect(await fixture.store.loadOutbox().count == 1)
        #expect(fixture.requests.map(\.httpMethod) == ["PATCH", "GET"])

        await releasePatch.release()
        await refresh.value
        await canceledRefresh.value
        await waitForArticleRequest { !fixture.articles.isSyncingPendingMutations }
        #expect(await fixture.store.loadOutbox().isEmpty)
        #expect(fixture.articles.articles.map(\.id) == ["new"])
        #expect(fixture.articles.knownArticles["a1"]?.isRead == true)
    }

    @Test func foregroundReadCanPublishAfterReplayBudgetAndRejectsStatePredatingConfirmation() async throws {
        let releasePatch = ArticleRequestGate()
        let releasePage = ArticleRequestGate()
        let fixture = OfflineFixture { request in
            switch request.url!.path {
            case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"test-user"}"#)
            case "/api/v1/articles/a1/state":
                await releasePatch.wait()
                return json(200, articleStateJSON(read: false, starred: true))
            case "/api/v1/articles":
                await releasePage.wait()
                return json(200, articlePage([offlineArticle("server-star", starred: true)]))
            case "/api/v1/groups": return json(200, testGroupsJSON)
            case "/api/v1/subscriptions": return json(200, articlePage([subscriptionJSON()]))
            default: return json(200, articlePage([]))
            }
        }
        defer { fixture.close() }
        let session = fixture.session
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: fixture.defaults, makeSession: { session })
        #expect(await connection.save(serverURL: "https://rss.test", token: "test-token"))
        let client = try #require(connection.client)
        let library = LibraryModel(client: client)
        let articles = ArticlesModel(client: client, library: library, offlineStore: fixture.store, initialScope: .starred)
        let recovery = RecoveryModel(connection: connection, library: library, articles: articles,
                                     jobs: JobsModel(client: client, library: library), monitor: nil)
        defer { recovery.stop() }
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isStarred: true))
        await articles.hydrateFromOfflineStore()
        recovery.setActive(true)

        await waitForArticleRequest(timeout: .seconds(3)) {
            fixture.requests.contains { $0.url?.path == "/api/v1/articles" }
        }
        #expect(articles.pendingMutationCount == 1)
        #expect(fixture.requests.filter { $0.httpMethod == "PATCH" }.count == 1)
        await releasePatch.release()
        await waitForArticleRequest { !articles.isSyncingPendingMutations }
        #expect(await fixture.store.loadOutbox().isEmpty)
        await releasePage.release()
        await recovery.waitForRecovery()
        #expect(Set(articles.articles.map(\.id)) == ["a1", "server-star"])
        #expect(articles.knownArticles["a1"]?.isStarred == true)
    }

    @Test func unauthorizedReplayClearsMemoryAndLeavesDiskOutbox() async throws {
        let fixture = OfflineFixture { _ in json(401, "{}") }
        defer { fixture.close() }
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true))
        await fixture.store.enqueueMutation(articleId: "second", patch: ArticleStatePatch(isRead: true))
        await fixture.articles.hydrateFromOfflineStore()
        #expect(fixture.articles.articles.count == 1)
        let revision = fixture.articles.cacheRevision
        await fixture.articles.syncPendingMutations()
        #expect(fixture.articles.cacheRevision != revision)
        #expect(fixture.articles.articles.isEmpty)
        #expect(fixture.articles.knownArticles.isEmpty)
        #expect(!fixture.articles.isSyncingPendingMutations)
        #expect(await fixture.store.loadOutbox().count == 2)
        #expect(fixture.requests.map(\.httpMethod) == ["PATCH"])
    }

    @Test func recoveryReplaysOutboxBeforeRefreshingLibraryAndListAndDrops404() async throws {
        let fixture = OfflineFixture { request in
            switch request.url!.path {
            case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"test-user"}"#)
            case "/api/v1/articles/a1/state": return json(200, articleStateJSON(read: true, starred: true))
            case "/api/v1/articles/gone/state": return json(404, "{}")
            case "/api/v1/articles": return json(200, articlePage([offlineArticle("a1", read: true, starred: true)]))
            case "/api/v1/groups": return json(200, testGroupsJSON)
            case "/api/v1/subscriptions": return json(200, articlePage([subscriptionJSON()]))
            case "/api/v1/settings": return json(200, settingsJSON)
            default: return json(200, articlePage([]))
            }
        }
        defer { fixture.close() }
        let session = fixture.session
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: fixture.defaults, makeSession: { session })
        #expect(await connection.save(serverURL: "https://rss.test", token: "test-token"))
        let client = try #require(connection.client)
        let library = LibraryModel(client: client, offlineStore: fixture.store)
        let articles = ArticlesModel(client: client, library: library, connection: connection, offlineStore: fixture.store)
        let jobs = JobsModel(client: client, library: library)
        let recovery = RecoveryModel(connection: connection, library: library, articles: articles, jobs: jobs, monitor: nil)
        defer { recovery.stop() }
        await fixture.store.saveArticleIndex(OfflineArticleIndex(articles: [try decodedArticle(offlineArticle("a1"))]))
        await fixture.store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true, isStarred: true))
        await fixture.store.enqueueMutation(articleId: "gone", patch: ArticleStatePatch(isRead: true))
        await articles.hydrateFromOfflineStore()
        let before = fixture.requests.count
        recovery.setActive(true)
        await recovery.waitForRecovery()
        let requests = Array(fixture.requests.dropFirst(before))
        let patches = requests.indices.filter { requests[$0].httpMethod == "PATCH" }
        let refreshes = requests.indices.filter { ["/api/v1/groups", "/api/v1/subscriptions", "/api/v1/articles"].contains(requests[$0].url!.path) }
        #expect(patches.count == 2)
        #expect(refreshes.count == 3)
        #expect(try #require(patches.last) < #require(refreshes.first))
        #expect(await fixture.store.loadOutbox().isEmpty)
        #expect(articles.pendingMutationCount == 0)
        #expect(await fixture.store.loadArticleIndex()?.articles.first?.isStarred == true)
        #expect(library.subscriptions.count == 1)
    }

    @Test func offlineArticleDetailReturnsDiskHitOrMissingMessageWithoutRequests() async throws {
        let fixture = OfflineFixture { _ in json(500, "{}") }
        defer { fixture.close() }
        try await fixture.seedBody("cached")
        fixture.client.requests.isOnline = false
        let hit = ArticleDetailModel(id: "cached", articles: fixture.articles)
        let miss = ArticleDetailModel(id: "missing", articles: fixture.articles)
        await hit.load()
        await miss.load()
        #expect(hit.detail?.article.id == "cached")
        #expect(hit.message == nil)
        #expect(miss.detail == nil)
        #expect(miss.message == "这篇文章还未缓存，联网后可查看。")
        #expect(fixture.requests.isEmpty)
    }
}
