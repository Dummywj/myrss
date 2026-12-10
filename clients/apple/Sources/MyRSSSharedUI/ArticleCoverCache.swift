import CoreGraphics
import Foundation
import ImageIO
import MyRSSKit

private final class CachedCover: NSObject {
    let image: CGImage

    init(image: CGImage) { self.image = image }
}

/// Synchronous lookup for already decoded list thumbnails with asynchronous loading on misses.
public final class ArticleCoverCache: @unchecked Sendable {
    public static let shared = ArticleCoverCache()

    private let cache = NSCache<NSString, CachedCover>()

    public init() {
        cache.countLimit = 200
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    public func image(for url: String) -> CGImage? {
        cache.object(forKey: url as NSString)?.image
    }

    @discardableResult
    public func load(_ url: String, using client: APIClient) async -> Bool {
        if image(for: url) != nil { return true }
        guard !Task.isCancelled,
              let data = try? await client.imageData(for: url).0,
              !Task.isCancelled else { return false }
        let decoded = await Task.detached(priority: .utility) {
            Self.decode(data)
        }.value
        guard !Task.isCancelled, let decoded else { return false }
        let cost = decoded.bytesPerRow * decoded.height
        cache.setObject(CachedCover(image: decoded), forKey: url as NSString, cost: cost)
        return true
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ] as CFDictionary)
    }
}
