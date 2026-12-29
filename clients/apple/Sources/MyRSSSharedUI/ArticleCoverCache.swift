import CoreGraphics
import Foundation
import ImageIO
import MyRSSKit
import os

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

/// Per-waiter cancellation flag so an `onCancel` that fires before actor registration never leaks a flight.
private final class WaiterState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func markCancelled() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

private final class NotificationObserverToken: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: (any NSObjectProtocol)?

    init(_ observer: any NSObjectProtocol) {
        self.observer = observer
    }

    func invalidate() {
        let token = lock.withLock { () -> (any NSObjectProtocol)? in
            defer { observer = nil }
            return observer
        }
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        invalidate()
    }
}

/// Keyed by canonical URL so only mounted rows matching a newly populated image wake up.
private final class CoverUpdateBroker: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]

    func subscribe(canonical: String) -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock {
                subscribers[canonical, default: [:]][id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.remove(canonical: canonical, id: id)
            }
        }
    }

    func notify(canonical: String) {
        let targets = lock.withLock { Array(subscribers[canonical]?.values ?? [:].values) }
        for target in targets { target.yield(()) }
    }

    private func remove(canonical: String, id: UUID) {
        lock.withLock {
            subscribers[canonical]?[id] = nil
            if subscribers[canonical]?.isEmpty == true {
                subscribers[canonical] = nil
            }
        }
    }
}

public enum CoverLoadResult: Sendable, Equatable {
    case loaded
    case transientFailure
    case permanentFailure
    case cancelled
}

/// Synchronous lookup for already decoded list thumbnails with asynchronous loading on misses.
public actor ArticleCoverCache {
    public static let shared = ArticleCoverCache()
    private nonisolated static let logger = Logger(subsystem: "app.myrss.client", category: "ArticleCoverCache")
    private static let maxPermanentFailures = 500

    private nonisolated let cache = DecodedCoverCache()
    private nonisolated let updateBroker = CoverUpdateBroker()
    private let limiter: ListImageLoadLimiter
    private var flights: [String: Flight] = [:]
    private var permanentFailures: Set<FailureKey> = []
    private var permanentFailureOrder: [FailureKey] = []

    private struct FailureKey: Hashable {
        let url: String
        let clientID: ObjectIdentifier
    }

    private struct Flight {
        let id: UUID
        let request: ListImageLoadLimiter.Request
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CoverLoadResult, Never>]
    }

    private enum FetchOutcome: Sendable {
        case success(Data, mime: String)
        case transientFailure
        case permanentFailure
        case cancelled
    }

    private enum FinishOutcome: Sendable {
        case loaded(CGImage)
        case transientFailure
        case permanentFailure
        case cancelled
    }

    public init(limiter: ListImageLoadLimiter = .shared) {
        self.limiter = limiter
    }

    public nonisolated func image(for url: String) -> CGImage? {
        cache.images.object(forKey: url as NSString)?.image
    }

    /// Streams notifications whenever `url` (or its canonical original) becomes available in this cache
    /// or is stored by `client`.
    public nonisolated func imageUpdates(for url: String, observing client: APIClient? = nil) -> AsyncStream<Void> {
        let canonical = ImageVariants.original(url)
        let brokerStream = updateBroker.subscribe(canonical: canonical)
        guard let client else { return brokerStream }
        return AsyncStream { continuation in
            let forwarder = Task {
                for await _ in brokerStream {
                    continuation.yield(())
                }
            }
            let observer = NotificationCenter.default.addObserver(
                forName: APIClient.didStoreImageNotification,
                object: client,
                queue: nil
            ) { notification in
                let storedSource = notification.userInfo?[APIClient.storedImageSourceKey] as? String
                let storedCanonical = notification.userInfo?[APIClient.storedImageCanonicalKey] as? String
                if storedCanonical == canonical || storedSource == url {
                    continuation.yield(())
                }
            }
            let token = NotificationObserverToken(observer)
            continuation.onTermination = { _ in
                forwarder.cancel()
                token.invalidate()
            }
        }
    }

    @discardableResult
    public func load(
        _ url: String, using client: APIClient, priority: ListImageLoadLimiter.Priority = .visible
    ) async -> Bool {
        await loadWithOutcome(url, using: client, priority: priority) == .loaded
    }

    @discardableResult
    public func loadWithOutcome(
        _ url: String, using client: APIClient, priority: ListImageLoadLimiter.Priority = .visible
    ) async -> CoverLoadResult {
        guard !Task.isCancelled else { return .cancelled }
        if image(for: url) != nil { return .loaded }
        let clientID = ObjectIdentifier(client)
        let failureKey = FailureKey(url: url, clientID: clientID)
        if flights[url] == nil, permanentFailures.contains(failureKey) {
            if let cached = await client.cachedImageData(for: url) {
                guard !Task.isCancelled else { return .cancelled }
                return storeDecoded(cached.0, mime: cached.1, for: url, clientID: clientID)
            }
            return .permanentFailure
        }
        guard !Task.isCancelled else { return .cancelled }
        if image(for: url) != nil { return .loaded }

        let waiterID = UUID()
        let waiterState = WaiterState()
        let result: CoverLoadResult = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if waiterState.isCancelled || Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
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
                    let fetched = await Self.fetchImageData(for: url, using: client, limiter: limiter, request: request)
                    let finishOutcome: FinishOutcome
                    if Task.isCancelled {
                        finishOutcome = .cancelled
                    } else {
                        switch fetched {
                        case .success(let data, let mime):
                            if let decoded = Self.decode(data) {
                                finishOutcome = .loaded(decoded)
                            } else {
                                Self.logger.error(
                                    "Cover decode failed: path=\(Self.logPath(for: url), privacy: .public) mime=\(mime, privacy: .public) bytes=\(data.count) recoverable=false"
                                )
                                finishOutcome = .permanentFailure
                            }
                        case .transientFailure:
                            finishOutcome = .transientFailure
                        case .permanentFailure:
                            finishOutcome = .permanentFailure
                        case .cancelled:
                            finishOutcome = .cancelled
                        }
                    }
                    await self.finish(url: url, id: id, clientID: clientID, outcome: finishOutcome)
                }
                flights[url] = Flight(id: id, request: request, task: task, waiters: [waiterID: continuation])
            }
        } onCancel: {
            waiterState.markCancelled()
            Task { await self.cancelWaiter(url: url, id: waiterID) }
        }
        return Task.isCancelled ? .cancelled : result
    }

    /// Attempts to decode an image already present in `client`'s memory or disk cache without any network request.
    @discardableResult
    public func loadCachedOnly(_ url: String, using client: APIClient) async -> Bool {
        if image(for: url) != nil { return true }
        guard let cached = await client.cachedImageData(for: url) else { return false }
        guard !Task.isCancelled else { return false }
        return storeDecoded(cached.0, mime: cached.1, for: url, clientID: ObjectIdentifier(client)) == .loaded
    }

    /// Loads a cover with bounded transient retries and then waits passively for cache or canonical image updates.
    public nonisolated func loadWithRecovery(
        _ url: String,
        using client: APIClient,
        isOnline: Bool = true,
        priority: ListImageLoadLimiter.Priority = .visible,
        maxTransientRetries: Int = 2,
        retryBaseDelay: Duration = .milliseconds(750),
        onImage: @MainActor (CGImage) -> Void
    ) async {
        if let image = image(for: url) {
            await onImage(image)
            return
        }
        if isOnline {
            for attempt in 0...max(0, maxTransientRetries) {
                guard !Task.isCancelled else { return }
                let result = await loadWithOutcome(url, using: client, priority: priority)
                guard !Task.isCancelled else { return }
                switch result {
                case .loaded:
                    if let image = image(for: url) { await onImage(image) }
                    return
                case .cancelled:
                    return
                case .permanentFailure:
                    break
                case .transientFailure:
                    if attempt < maxTransientRetries {
                        do {
                            try await Task.sleep(for: retryBaseDelay * (1 << attempt))
                        } catch {
                            return
                        }
                        continue
                    }
                }
                break
            }
        } else {
            if await loadCachedOnly(url, using: client), let image = image(for: url), !Task.isCancelled {
                await onImage(image)
                return
            }
        }

        guard !Task.isCancelled else { return }
        let updates = imageUpdates(for: url, observing: client)
        // Recheck once after subscribing so a store racing with our previous attempt is never missed.
        if let image = image(for: url), !Task.isCancelled {
            await onImage(image)
            return
        }
        if await loadCachedOnly(url, using: client), let image = image(for: url), !Task.isCancelled {
            await onImage(image)
            return
        }
        for await _ in updates {
            guard !Task.isCancelled else { return }
            if let image = image(for: url) {
                await onImage(image)
                return
            }
            if await loadCachedOnly(url, using: client), let image = image(for: url), !Task.isCancelled {
                await onImage(image)
                return
            }
        }
    }

    private func storeDecoded(_ data: Data, mime: String, for url: String, clientID: ObjectIdentifier) -> CoverLoadResult {
        guard let decoded = Self.decode(data) else {
            Self.logger.error(
                "Cover decode failed from cache: path=\(Self.logPath(for: url), privacy: .public) mime=\(mime, privacy: .public) bytes=\(data.count) recoverable=false"
            )
            recordPermanentFailure(FailureKey(url: url, clientID: clientID))
            return .permanentFailure
        }
        insertDecoded(decoded, for: url, clientID: clientID)
        return .loaded
    }

    private func insertDecoded(_ image: CGImage, for url: String, clientID: ObjectIdentifier) {
        let cost = image.bytesPerRow * image.height
        cache.images.setObject(CachedCover(image: image), forKey: url as NSString, cost: cost)
        clearPermanentFailure(FailureKey(url: url, clientID: clientID))
        updateBroker.notify(canonical: ImageVariants.original(url))
    }

    private func recordPermanentFailure(_ key: FailureKey) {
        if permanentFailures.insert(key).inserted {
            permanentFailureOrder.append(key)
            if permanentFailureOrder.count > Self.maxPermanentFailures {
                let evicted = permanentFailureOrder.removeFirst()
                permanentFailures.remove(evicted)
            }
        }
    }

    private func clearPermanentFailure(_ key: FailureKey) {
        guard permanentFailures.remove(key) != nil else { return }
        permanentFailureOrder.removeAll { $0 == key }
    }

    private static func fetchImageData(
        for url: String, using client: APIClient, limiter: ListImageLoadLimiter, request: ListImageLoadLimiter.Request
    ) async -> FetchOutcome {
        if let cached = await client.cachedImageData(for: url) { return .success(cached.0, mime: cached.1) }
        guard await limiter.acquire(request) else { return .cancelled }
        let outcome: FetchOutcome
        if Task.isCancelled {
            outcome = .cancelled
        } else {
            // Recheck through imageData in case another API caller populated the cache while queued.
            do {
                let (data, mime) = try await client.imageData(for: url)
                outcome = .success(data, mime: mime)
            } catch is CancellationError {
                outcome = .cancelled
            } catch let error as APIError {
                if error == .cancelled {
                    outcome = .cancelled
                } else {
                    let recoverable = isRecoverable(error)
                    let status = error.status.map(String.init) ?? "none"
                    let path = logPath(for: url)
                    logger.error(
                        "Cover fetch failed: path=\(path, privacy: .public) status=\(status, privacy: .public) recoverable=\(recoverable) error=\(String(describing: error), privacy: .public)"
                    )
                    outcome = recoverable ? .transientFailure : .permanentFailure
                }
            } catch {
                let path = logPath(for: url)
                logger.error(
                    "Cover fetch failed: path=\(path, privacy: .public) recoverable=true error=\(String(describing: error), privacy: .public)"
                )
                outcome = .transientFailure
            }
        }
        await limiter.release()
        return outcome
    }

    static func isRecoverable(_ error: APIError) -> Bool {
        switch error {
        case .server(let status, _):
            return status >= 500 || status == 408 || status == 429
        case .rateLimited:
            return true
        case .timedOut, .offline:
            return true
        case .transport(let message):
            return !message.hasPrefix("无效图片")
        case .unauthorized, .decoding, .notConfigured, .invalidServerURL, .cancelled:
            return false
        }
    }

    private static func logPath(for url: String) -> String {
        guard let components = URLComponents(string: url) else { return "<invalid>" }
        let host = components.host ?? ""
        return host.isEmpty ? components.path : "\(host)\(components.path)"
    }

    private func finish(url: String, id: UUID, clientID: ObjectIdentifier, outcome: FinishOutcome) {
        guard let flight = flights[url], flight.id == id else { return }
        flights[url] = nil
        let result: CoverLoadResult
        switch outcome {
        case .loaded(let image):
            insertDecoded(image, for: url, clientID: clientID)
            result = .loaded
        case .permanentFailure:
            recordPermanentFailure(FailureKey(url: url, clientID: clientID))
            result = .permanentFailure
        case .transientFailure:
            result = .transientFailure
        case .cancelled:
            result = .cancelled
        }
        for waiter in flight.waiters.values { waiter.resume(returning: result) }
    }

    private func cancelWaiter(url: String, id: UUID) {
        guard var flight = flights[url], let waiter = flight.waiters.removeValue(forKey: id) else { return }
        if flight.waiters.isEmpty {
            flights[url] = nil
            flight.task.cancel()
        } else {
            flights[url] = flight
        }
        waiter.resume(returning: .cancelled)
    }

    func waiterCount(for url: String) -> Int { flights[url]?.waiters.count ?? 0 }
    func flightCount() -> Int { flights.count }
    func isPermanentFailure(_ url: String, client: APIClient) -> Bool {
        permanentFailures.contains(FailureKey(url: url, clientID: ObjectIdentifier(client)))
    }

    /// Select a fresh window of unique uncached covers starting at the scroll position.
    func prefetchCandidates(in articles: [Article], from startIndex: Int, client: APIClient? = nil) -> [String] {
        let clientID = client.map(ObjectIdentifier.init)
        var seen: Set<String> = []
        var candidates: [String] = []
        for article in articles.dropFirst(max(0, startIndex)) {
            guard let url = ArticlePresentation.coverThumbnailURL(for: article),
                  image(for: url) == nil, flights[url] == nil,
                  clientID.map({ !permanentFailures.contains(FailureKey(url: url, clientID: $0)) }) ?? true,
                  seen.insert(url).inserted else { continue }
            candidates.append(url)
            if candidates.count == 16 { break }
        }
        return candidates
    }

    public func prefetch(_ articles: [Article], from startIndex: Int, using client: APIClient) async {
        let candidates = prefetchCandidates(in: articles, from: startIndex, client: client)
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
