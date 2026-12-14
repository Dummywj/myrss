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
