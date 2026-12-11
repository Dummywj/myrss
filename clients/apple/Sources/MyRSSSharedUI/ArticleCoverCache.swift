import CoreGraphics
import Foundation
import ImageIO
import MyRSSKit

private final class CachedCover: NSObject {
    let image: CGImage

    init(image: CGImage) { self.image = image }
}

/// NSCache supports concurrent reads and writes, including synchronous row rendering.
private final class DecodedCoverCache: @unchecked Sendable {
    let images = NSCache<NSString, CachedCover>()

    init() {
        images.countLimit = 300
        images.totalCostLimit = 36 * 1024 * 1024
    }
}

/// Synchronous lookup for already decoded list thumbnails with asynchronous loading on misses.
public actor ArticleCoverCache {
    public static let shared = ArticleCoverCache()

    private nonisolated let cache = DecodedCoverCache()
    private let limiter: ListImageLoadLimiter
    private var flights: [String: Flight] = [:]

    private struct Flight {
        let id: UUID
        let request: ListImageLoadLimiter.Request
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Bool, Never>]
    }

    public init(limiter: ListImageLoadLimiter = .shared) {
        self.limiter = limiter
    }

    public nonisolated func image(for url: String) -> CGImage? {
        cache.images.object(forKey: url as NSString)?.image
    }

    @discardableResult
    public func load(
        _ url: String, using client: APIClient, priority: ListImageLoadLimiter.Priority = .visible
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if image(for: url) != nil { return true }
        let waiterID = UUID()
        let loaded: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if var flight = flights[url] {
                    if priority == .visible { flight.request.promoteToVisible() }
                    flight.waiters[waiterID] = continuation
                    flights[url] = flight
                    return
                }
                let id = UUID()
                let request = ListImageLoadLimiter.Request(priority: priority)
                let limiter = self.limiter
                let task = Task.detached(priority: priority == .visible ? .userInitiated : .utility) {
                    let data = await Self.imageData(for: url, using: client, limiter: limiter, request: request)
                    let decoded = Task.isCancelled ? nil : data.flatMap(Self.decode)
                    await self.finish(url: url, id: id, image: decoded)
                }
                flights[url] = Flight(id: id, request: request, task: task, waiters: [waiterID: continuation])
            }
        } onCancel: {
            Task { await self.cancelWaiter(url: url, id: waiterID) }
        }
        return loaded && !Task.isCancelled
    }

    private static func imageData(
        for url: String, using client: APIClient, limiter: ListImageLoadLimiter, request: ListImageLoadLimiter.Request
    ) async -> Data? {
        if let cached = await client.cachedImageData(for: url) { return cached.0 }
        guard await limiter.acquire(request) else { return nil }
        // Recheck through imageData in case another API caller populated the cache while queued.
        let data = try? await client.imageData(for: url).0
        await limiter.release()
        return data
    }

    private func finish(url: String, id: UUID, image: CGImage?) {
        guard let flight = flights[url], flight.id == id else { return }
        if let image {
            let cost = image.bytesPerRow * image.height
            cache.images.setObject(CachedCover(image: image), forKey: url as NSString, cost: cost)
        }
        flights[url] = nil
        for waiter in flight.waiters.values { waiter.resume(returning: image != nil) }
    }

    private func cancelWaiter(url: String, id: UUID) {
        guard var flight = flights[url], let waiter = flight.waiters.removeValue(forKey: id) else { return }
        if flight.waiters.isEmpty {
            flights[url] = nil
            flight.task.cancel()
        } else {
            flights[url] = flight
        }
        waiter.resume(returning: false)
    }

    func waiterCount(for url: String) -> Int { flights[url]?.waiters.count ?? 0 }

    /// Select a fresh window of unique uncached covers starting at the scroll position.
    func prefetchCandidates(in articles: [Article], from startIndex: Int) -> [String] {
        var seen: Set<String> = []
        var candidates: [String] = []
        for article in articles.dropFirst(max(0, startIndex)) {
            guard let url = ArticlePresentation.coverThumbnailURL(for: article),
                  image(for: url) == nil, flights[url] == nil, seen.insert(url).inserted else { continue }
            candidates.append(url)
            if candidates.count == 16 { break }
        }
        return candidates
    }

    public func prefetch(_ articles: [Article], from startIndex: Int, using client: APIClient) async {
        let candidates = prefetchCandidates(in: articles, from: startIndex)
        await withTaskGroup(of: Void.self) { group in
            for (index, url) in candidates.enumerated() {
                if index >= 4 { await group.next() }
                guard !Task.isCancelled else { break }
                group.addTask { await self.prefetch(url, using: client) }
            }
        }
    }

    private func prefetch(_ url: String, using client: APIClient) async {
        guard flights[url] == nil else { return }
        await load(url, using: client, priority: .prefetch)
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

/// Coarsen scroll updates so adjacent row appearances keep the current prefetch batch alive.
public struct ArticleCoverPrefetchPosition: Equatable {
    private let filter: ArticleFilter
    private let firstID: String?
    private let startIndex: Int

    public init(rowIndex: Int, filter: ArticleFilter, firstID: String?) {
        self.filter = filter
        self.firstID = firstID
        self.startIndex = max(0, rowIndex) / 4 * 4
    }

    public func startIndex(for filter: ArticleFilter, firstID: String?) -> Int {
        self.filter == filter && self.firstID == firstID ? startIndex : 0
    }
}
