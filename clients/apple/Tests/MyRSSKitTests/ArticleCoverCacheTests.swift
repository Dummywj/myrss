import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MyRSSKit
@testable import MyRSSSharedUI

@Suite("Article cover cache")
struct ArticleCoverCacheTests {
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
