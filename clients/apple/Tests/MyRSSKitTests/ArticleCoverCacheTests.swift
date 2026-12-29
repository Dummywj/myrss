import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MyRSSKit
@testable import MyRSSSharedUI
#if os(macOS)
@testable import MyRSSMacUI
#endif

@Suite("Article cover cache")
struct ArticleCoverCacheTests {
    #if os(macOS)
    @Test @MainActor func macPrefetchRestartsAfterRemountAndClientChange() async throws {
        let gate = ArticleRequestGate()
        let png = try makePNG()
        let first = ArticleHTTPFixture { _ in
            await gate.wait()
            return (200, ["Content-Type": "image/png"], png)
        }
        let second = ArticleHTTPFixture { _ in (200, ["Content-Type": "image/png"], png) }
        defer { first.close(); second.close() }
        let url = "https://covers.test/\(UUID().uuidString).png"
        let article = try JSONCoding.decoder().decode(Article.self, from: Data(
            (String(articleJSON().dropLast()) + ", \"cover_image_url\":\"\(url)\"}").utf8))
        let cache = ArticleCoverCache()
        let prefetch = ArticleListView.CoverPrefetch(cache: cache)
        func trigger(_ client: APIClient) -> ArticleListView.CoverPrewarmTrigger {
            .init(first: article.id, last: article.id, count: 1, filter: ArticleFilter(scope: .all),
                  clientID: ObjectIdentifier(client))
        }
        prefetch.update(trigger(first.client), rows: [article], client: first.client)
        await waitForArticleRequest { first.requests.count == 1 }
        prefetch.cancel()
        prefetch.update(trigger(first.client), rows: [article], client: first.client)
        await waitForArticleRequest { first.requests.count == 2 }
        prefetch.update(trigger(second.client), rows: [article], client: second.client)
        await waitForArticleRequest { second.requests.count == 1 }
        await gate.release()
        for _ in 0..<100 where cache.image(for: url) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(cache.image(for: url) != nil)
        prefetch.cancel()
    }
    #endif

    @Test func coverURLUsesSizeAppropriateVariants() throws {
        func decode(_ extras: String) throws -> Article {
            try JSONCoding.decoder().decode(Article.self, from: Data((String(articleJSON().dropLast()) + extras + "}").utf8))
        }
        let regular = try decode(#", "cover_image_url":"/api/v1/images/regular.jpg""#)
        let video = try decode(#", "media_kind":"video", "cover_image_url":"https://rss.test/api/v1/images/video.jpg""#)
        let external = try decode(#", "cover_image_url":"https://cdn.test/cover.jpg?x=1""#)
        #expect(ArticlePresentation.coverThumbnailURL(for: regular) == "/api/v1/images/regular.jpg?w=240")
        #expect(ArticlePresentation.coverThumbnailURL(for: video) == "https://rss.test/api/v1/images/video.jpg?w=480")
        #expect(ArticlePresentation.coverThumbnailURL(for: external) == "https://cdn.test/cover.jpg?x=1")
    }

    @Test func loadsAndCachesDecodedThumbnail() async throws {
        let png = try makePNG()
        let fixture = HTTPFixture { _ in (200, ["Content-Type": "image/png"], png) }
        defer { fixture.close() }
        let url = "https://covers.test/\(UUID().uuidString).png"

        #expect(ArticleCoverCache.shared.image(for: url) == nil)
        #expect(await ArticleCoverCache.shared.load(url, using: fixture.client))
        let image = try #require(ArticleCoverCache.shared.image(for: url))
        #expect(image.width == 2 && image.height == 2)
        #expect(await ArticleCoverCache.shared.load(url, using: fixture.client))
        #expect(fixture.requests.count == 1)
    }

    @Test func concurrentLoadsShareOneRequestAndDecode() async throws {
        let png = try makePNG()
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { _ in
            await gate.wait()
            return (200, ["Content-Type": "image/png"], png)
        }
        defer { fixture.close() }
        let cache = ArticleCoverCache()
        let url = "https://covers.test/\(UUID().uuidString).png"

        let first = Task { await cache.load(url, using: fixture.client) }
        for _ in 0..<1000 where await cache.waiterCount(for: url) == 0 { await Task.yield() }
        let rest = (0..<8).map { _ in Task { await cache.load(url, using: fixture.client) } }
        for _ in 0..<1000 where await cache.waiterCount(for: url) < 9 { await Task.yield() }
        #expect(await cache.waiterCount(for: url) == 9)
        await gate.release()

        #expect(await first.value)
        for task in rest { #expect(await task.value) }
        #expect(fixture.requests.count == 1)
        #expect(cache.image(for: url) != nil)
    }

    @Test func apiMemoryCacheHitLoadsWhileNetworkLimiterIsFull() async throws {
        let png = try makePNG()
        let fixture = ArticleHTTPFixture { _ in (200, ["Content-Type": "image/png"], png) }
        defer { fixture.close() }
        let url = "https://covers.test/\(UUID().uuidString).png"
        _ = try await fixture.client.imageData(for: url)
        let limiter = ListImageLoadLimiter(limit: 1)
        #expect(await limiter.acquire())
        let cache = ArticleCoverCache(limiter: limiter)

        #expect(await cache.load(url, using: fixture.client))
        #expect(cache.image(for: url) != nil)
        #expect(await limiter.activeCount == 1)
        await limiter.release()
        #expect(fixture.requests.count == 1)
    }

    @Test func diskCacheHitLoadsWhileNetworkLimiterIsFull() async throws {
        let png = try makePNG()
        let fixture = ArticleHTTPFixture { _ in (200, ["Content-Type": "image/png"], png) }
        defer { fixture.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cover-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = "https://covers.test/\(UUID().uuidString).png"
        let warmClient = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                                   imageCacheDirectory: directory)
        _ = try await warmClient.imageData(for: url)
        let coldClient = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                                   imageCacheDirectory: directory)
        let limiter = ListImageLoadLimiter(limit: 1)
        #expect(await limiter.acquire())
        let cache = ArticleCoverCache(limiter: limiter)

        #expect(await cache.load(url, using: coldClient))
        #expect(cache.image(for: url) != nil)
        #expect(await limiter.activeCount == 1)
        await limiter.release()
        #expect(fixture.requests.count == 1)
    }

    @Test func loadCancellationRaceDoesNotLeakFlight() async throws {
        let png = try makePNG()
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { _ in
            await gate.wait()
            return (200, ["Content-Type": "image/png"], png)
        }
        defer { fixture.close() }
        let cache = ArticleCoverCache()
        let url = "https://covers.test/cancel-race-\(UUID().uuidString).png"

        // Stress immediate cancellation around actor registration.
        for _ in 0..<25 {
            let task = Task { await cache.load(url, using: fixture.client) }
            task.cancel()
            #expect(await task.value == false)
        }
        for _ in 0..<100 where await cache.flightCount() != 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await cache.flightCount() == 0)
        #expect(await cache.waiterCount(for: url) == 0)

        // Cancel a waiter while a flight is active and verify cleanup.
        let active = Task { await cache.load(url, using: fixture.client) }
        for _ in 0..<1000 where await cache.waiterCount(for: url) == 0 { await Task.yield() }
        #expect(await cache.waiterCount(for: url) == 1)
        active.cancel()
        #expect(await active.value == false)
        for _ in 0..<100 where await cache.flightCount() != 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await cache.flightCount() == 0)
        #expect(await cache.waiterCount(for: url) == 0)

        // Subsequent load succeeds cleanly with no leaked state.
        await gate.release()
        #expect(await cache.load(url, using: fixture.client))
        #expect(cache.image(for: url) != nil)
    }

    @Test func permanentFailuresAreNotSpunByLoadWithRecovery() async throws {
        let fixture404 = ArticleHTTPFixture { _ in json(404, problem(404, code: "not_found", detail: "missing")) }
        let fixtureBadBytes = ArticleHTTPFixture { _ in (200, ["Content-Type": "image/png"], Data("not-an-image".utf8)) }
        defer { fixture404.close(); fixtureBadBytes.close() }
        let cache = ArticleCoverCache()
        let url404 = "https://covers.test/404-\(UUID().uuidString).png"
        let urlBad = "https://covers.test/bad-\(UUID().uuidString).png"

        #expect(await cache.loadWithOutcome(url404, using: fixture404.client) == .permanentFailure)
        #expect(await cache.isPermanentFailure(url404, client: fixture404.client))
        #expect(await cache.loadWithOutcome(url404, using: fixture404.client) == .permanentFailure)
        #expect(fixture404.requests.count == 1)

        #expect(await cache.loadWithOutcome(urlBad, using: fixtureBadBytes.client) == .permanentFailure)
        #expect(await cache.isPermanentFailure(urlBad, client: fixtureBadBytes.client))
        #expect(await cache.loadWithOutcome(urlBad, using: fixtureBadBytes.client) == .permanentFailure)
        #expect(fixtureBadBytes.requests.count == 1)
    }

    @Test func transientFailureRetriesAndRecoversInLoadWithRecovery() async throws {
        let png = try makePNG()
        let attempts = RequestCounter()
        let fixture = ArticleHTTPFixture { _ in
            if attempts.next() == 1 {
                return json(503, problem(503, code: "unavailable", detail: "retry"))
            }
            return (200, ["Content-Type": "image/png"], png)
        }
        defer { fixture.close() }
        let cache = ArticleCoverCache()
        let url = "https://covers.test/recover-\(UUID().uuidString).png"

        let painted = LockedImageBox()
        await cache.loadWithRecovery(
            url,
            using: fixture.client,
            isOnline: true,
            maxTransientRetries: 2,
            retryBaseDelay: .milliseconds(10)
        ) { image in
            painted.set(image)
        }
        #expect(painted.get() != nil)
        #expect(fixture.requests.count == 2)
    }

    @Test func canonicalImageStoreWakesWaitingLoadWithRecoveryWithoutNetwork() async throws {
        let png = try makePNG()
        let canonical = "/api/v1/images/wake-\(UUID().uuidString).png"
        let thumbnail = "\(canonical)?w=240"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cover-wake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = ArticleHTTPFixture { request in
            if request.url?.query == "w=240" {
                return json(404, problem(404, code: "not_found", detail: "no thumb"))
            }
            return (200, ["Content-Type": "image/png"], png)
        }
        defer { fixture.close() }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                               imageCacheDirectory: directory)
        let cache = ArticleCoverCache()

        // Start a mounted waiter offline so it skips network and waits passively for cache/canonical updates.
        let painted = LockedImageBox()
        let waiter = Task {
            await cache.loadWithRecovery(
                thumbnail,
                using: client,
                isOnline: false
            ) { image in
                painted.set(image)
            }
        }
        // Wait briefly so the waiter subscribes before the reader stores the canonical image.
        try await Task.sleep(for: .milliseconds(40))
        #expect(fixture.requests.isEmpty)

        // Reader fetches and stores the canonical image (without ?w=240).
        _ = try await client.imageData(for: canonical)
        #expect(fixture.requests.count == 1)

        await waiter.value
        #expect(painted.get() != nil)
        #expect(cache.image(for: thumbnail) != nil)
        // Still only the reader's canonical fetch — row painted purely from the stored canonical cache.
        #expect(fixture.requests.count == 1)
    }

    @Test func permanentFailureRecoversWhenCanonicalImageIsStored() async throws {
        let png = try makePNG()
        let canonical = "/api/v1/images/perm-wake-\(UUID().uuidString).png"
        let thumbnail = "\(canonical)?w=240"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cover-perm-wake-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = BoolFlag()
        let fixture = ArticleHTTPFixture { _ in
            if gate.get() {
                return (200, ["Content-Type": "image/png"], png)
            }
            return json(404, problem(404, code: "not_found", detail: "missing"))
        }
        defer { fixture.close() }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                               imageCacheDirectory: directory)
        let cache = ArticleCoverCache()

        let painted = LockedImageBox()
        let waiter = Task {
            await cache.loadWithRecovery(
                thumbnail,
                using: client,
                isOnline: true,
                maxTransientRetries: 2,
                retryBaseDelay: .milliseconds(10)
            ) { image in
                painted.set(image)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline, !(await cache.isPermanentFailure(thumbnail, client: client)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await cache.isPermanentFailure(thumbnail, client: client))
        // Now the reader successfully fetches the canonical image (e.g. after server finishes localizing).
        gate.set(true)
        _ = try await client.imageData(for: canonical)
        await waiter.value
        #expect(painted.get() != nil)
        #expect(!(await cache.isPermanentFailure(thumbnail, client: client)))
    }

    @Test func cachePopulationWakesWaitingLoadWithRecovery() async throws {
        let png = try makePNG()
        let fixture = ArticleHTTPFixture { _ in (200, ["Content-Type": "image/png"], png) }
        defer { fixture.close() }
        let cache = ArticleCoverCache()
        let url = "https://covers.test/cache-wake-\(UUID().uuidString).png"

        let painted = LockedImageBox()
        let waiter = Task {
            await cache.loadWithRecovery(url, using: fixture.client, isOnline: false) { image in
                painted.set(image)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(await cache.load(url, using: fixture.client))
        await waiter.value
        #expect(painted.get() != nil)
        #expect(fixture.requests.count == 1)
    }

    private func makePNG() throws -> Data {
        let pixel = Data(repeating: 0xFF, count: 2 * 2 * 4)
        let provider = try #require(CGDataProvider(data: pixel as CFData))
        let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
}

private final class LockedImageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?

    func set(_ value: CGImage) { lock.withLock { image = value } }
    func get() -> CGImage? { lock.withLock { image } }
}

private final class BoolFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
}
