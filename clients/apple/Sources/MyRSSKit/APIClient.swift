import Foundation

public struct HTTPMethod: RawRepresentable, Sendable, Equatable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let get = HTTPMethod(rawValue: "GET")
    public static let post = HTTPMethod(rawValue: "POST")
    public static let patch = HTTPMethod(rawValue: "PATCH")
    public static let put = HTTPMethod(rawValue: "PUT")
    public static let delete = HTTPMethod(rawValue: "DELETE")
}

public struct APIRequest: Sendable {
    public var method: HTTPMethod
    public var path: String
    public var query: [URLQueryItem]
    public var body: Data?
    public var contentType: String?
    /// Set only for OPML import. Reused across network retries.
    public var idempotencyKey: String?
    public var timeoutInterval: TimeInterval?
    var resourceTimeout: Duration?
    public var authenticated: Bool

    public init(
        _ method: HTTPMethod, _ path: String, query: [URLQueryItem] = [], body: Data? = nil,
        contentType: String? = nil, idempotencyKey: String? = nil, authenticated: Bool = true
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.contentType = contentType
        self.idempotencyKey = idempotencyKey
        self.authenticated = authenticated
    }

    public static func json<Body: Encodable>(
        _ method: HTTPMethod, _ path: String, body: Body, idempotencyKey: String? = nil
    ) throws -> APIRequest {
        let data: Data
        do { data = try JSONCoding.encoder().encode(body) } catch {
            throw APIError.decoding("请求编码失败：\(error)")
        }
        return APIRequest(
            method, path, body: data, contentType: "application/json", idempotencyKey: idempotencyKey)
    }

    /// Network retries are safe for reads and for writes protected by an idempotency key.
    var isRetrySafe: Bool { method == .get || idempotencyKey != nil }
}

public struct APIResponse: Sendable {
    public let data: Data
    public let http: HTTPURLResponse
}

public final class APIClient: Sendable {
    public static let didStoreImageNotification = Notification.Name("app.myrss.apiClient.didStoreImage")
    public static let storedImageSourceKey = "source"
    public static let storedImageCanonicalKey = "canonical"

    public let endpoint: ServerEndpoint
    public let requests: RequestControl
    private let images = ImageCache()
    let detailReads = ArticleDetailReads()
    /// Persistent stores, present on the app's real client. Image bytes are cached on disk per source URL.
    public let articleCache: ArticleDiskCache?
    private let imageDisk: DiskLRUCache?
    private let token: String
    private let session: URLSession
    private let maxNetworkRetries: Int
    private let retryBaseDelay: Duration
    public let offlineStore: OfflineStore?

    public init(
        endpoint: ServerEndpoint, token: String, session: URLSession = APIClient.defaultSession(),
        maxNetworkRetries: Int = 2, retryBaseDelay: Duration = .milliseconds(500),
        requests: RequestControl = RequestControl(), articleCache: ArticleDiskCache? = nil, imageCacheDirectory: URL? = nil,
        offlineStore: OfflineStore? = nil
    ) {
        self.articleCache = articleCache
        self.imageDisk = imageCacheDirectory.map { DiskLRUCache(directory: $0, limitBytes: 500 * 1024 * 1024) }
        self.offlineStore = offlineStore
        self.endpoint = endpoint
        self.token = token
        self.session = session
        self.maxNetworkRetries = maxNetworkRetries
        self.retryBaseDelay = retryBaseDelay
        self.requests = requests
    }

    public static func needsImageProxy(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return url.scheme?.lowercased() == "https" && ["hdslb.com", "zhimg.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Looks up cached image bytes without starting a network request.
    public func cachedImageData(for source: String) async -> (Data, String)? {
        await cachedImageData(for: source, offline: requests.prefersCachedContent)
    }

    private func cachedImageData(for source: String, offline: Bool) async -> (Data, String)? {
        let canonical = ImageVariants.original(source)
        let wantedWidth = ImageVariants.width(of: source)
        // Offline aliases may point at a smaller variant. Allow upgrades again on reconnect.
        if let cached = await images.value(for: source),
           Self.imageCacheHit(width: cached.width, wantedWidth: wantedWidth, offline: offline) {
            return (cached.data, cached.mime)
        }
        if canonical != source, let cached = await images.value(for: canonical),
           Self.imageCacheHit(width: cached.width, wantedWidth: wantedWidth, offline: offline) {
            await images.insert(cached.data, mime: cached.mime, width: cached.width, for: source)
            return (cached.data, cached.mime)
        }
        if let stored = await imageDisk?.value(forKey: canonical), Self.imageCacheHit(tag: stored.tag, wantedWidth: wantedWidth, offline: offline) {
            let mime = Self.imageMime(stored.tag)
            let width = Self.imageWidth(stored.tag)
            await images.insert(stored.data, mime: mime, width: width, for: source)
            return (stored.data, mime)
        }
        if canonical != source, let stored = await imageDisk?.value(forKey: source), Self.imageCacheHit(tag: stored.tag, wantedWidth: wantedWidth, offline: offline) {
            let mime = Self.imageMime(stored.tag)
            let width = Self.imageWidth(stored.tag)
            await images.insert(stored.data, mime: mime, width: width, for: source)
            return (stored.data, mime)
        }
        return nil
    }

    /// Server-stored images (relative `/api/v1/images/...` or the same path on the API host) and CDN images
    /// use the authenticated API; ordinary images never receive credentials.
    public func imageData(for source: String) async throws -> (Data, String) {
        if let cached = await cachedImageData(for: source) { return cached }
        try Task.checkCancellation()
        do {
            let loaded = try await fetchImage(source)
            await store(loaded, for: source)
            return loaded
        } catch let error as APIError {
            // Even an isolated image origin outage can leave a smaller usable copy.
            if error.isUnavailable, let cached = await cachedImageData(for: source, offline: true) {
                return cached
            }
            // A server that rejects `?w=` still serves the original.
            let original = ImageVariants.original(source)
            guard original != source, case .server(let status, _) = error, (400..<500).contains(status) else { throw error }
            let loaded = try await imageData(for: original)
            await store(loaded, for: source)
            return loaded
        }
    }

    private func store(_ image: (Data, String), for source: String) async {
        let canonical = ImageVariants.original(source)
        let newWidth = ImageVariants.width(of: source)
        await images.insert(image.0, mime: image.1, width: newWidth, for: source)
        let existingTag = await imageDisk?.tag(forKey: canonical)
        let existingWidth = existingTag.flatMap(Self.imageWidth)
        let existingIsOriginal = existingTag.map { Self.imageWidth($0) == nil } ?? false
        let shouldReplaceDisk = existingTag == nil || (newWidth == nil ? true : (!existingIsOriginal && (existingWidth ?? 0) < newWidth!))
        if shouldReplaceDisk { await imageDisk?.insert(image.0, tag: Self.imageTag(mime: image.1, width: newWidth), forKey: canonical) }
        if canonical != source {
            await imageDisk?.remove(key: source)
        }
        NotificationCenter.default.post(
            name: Self.didStoreImageNotification,
            object: self,
            userInfo: [
                Self.storedImageSourceKey: source,
                Self.storedImageCanonicalKey: canonical,
            ]
        )
    }

    private static func imageTag(mime: String, width: Int?) -> String { "\(mime)|\(width.map(String.init) ?? "orig")" }
    private static func imageMime(_ tag: String) -> String { tag.split(separator: "|", maxSplits: 1).first.map(String.init) ?? tag }
    private static func imageWidth(_ tag: String) -> Int? {
        let parts = tag.split(separator: "|", maxSplits: 1)
        guard parts.count > 1 else { return nil }
        return Int(parts[1])
    }
    private static func imageCacheHit(tag: String, wantedWidth: Int?, offline: Bool) -> Bool {
        imageCacheHit(width: imageWidth(tag), wantedWidth: wantedWidth, offline: offline)
    }
    private static func imageCacheHit(width stored: Int?, wantedWidth: Int?, offline: Bool) -> Bool {
        guard !offline else { return true }
        return stored == nil || (wantedWidth != nil && stored! >= wantedWidth!)
    }

    public func precacheImage(canonical: String) async -> Bool {
        do { try await cacheOfflineImage(canonical: canonical); return true } catch { return false }
    }

    func cacheOfflineImage(canonical: String) async throws {
        let source = ImageVariants.precacheURL(for: canonical)
        if let tag = await imageDisk?.tag(forKey: canonical),
           Self.imageCacheHit(tag: tag, wantedWidth: ImageVariants.width(of: source), offline: false) { return }
        _ = try await imageData(for: source)
    }

    public func pruneImages(keeping canonicalSources: Set<String>) async { await imageDisk?.prune(keepingKeys: canonicalSources) }
    public var imageCacheBytes: Int { get async { await imageDisk?.totalBytes ?? 0 } }
    public func clearImageDiskCache() async { await imageDisk?.removeAll(); await images.removeAll() }

    private static func isRetryableNetworkError(_ code: URLError.Code, includeNoInternet: Bool = true) -> Bool {
        switch code {
        case .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return true
        case .notConnectedToInternet:
            return includeNoInternet
        default:
            return false
        }
    }

    private func fetchImage(_ source: String) async throws -> (Data, String) {
        var request: URLRequest
        let authenticated: Bool
        if let local = serverImageURL(source) {
            request = urlRequest(for: APIRequest(.get, "/"))
            request.url = local
            authenticated = true
        } else if let sourceURL = ArticleHTML.browserURL(source) {
            authenticated = Self.needsImageProxy(sourceURL)
            request = authenticated
                ? urlRequest(for: APIRequest(.get, "/api/v1/images/proxy", query: [URLQueryItem(name: "url", value: source)]))
                : URLRequest(url: sourceURL)
        } else { throw APIError.transport("无效图片地址") }
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let delegate = authenticated ? EndpointRedirectGuard(endpoint: endpoint) : nil
        var attempt = 0
        while true {
            if Task.isCancelled { throw APIError.cancelled }
            try await requests.check(authenticated: authenticated)
            do {
                try Task.checkCancellation()
                let (data, response) = try await session.data(for: request, delegate: delegate)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw APIError.transport("非 HTTP 响应") }
                guard (200..<300).contains(http.statusCode) else {
                    let error = Self.error(status: http.statusCode, data: data, response: http)
                    if authenticated { await requests.receive(error) }
                    throw error
                }
                let mime = http.mimeType ?? ""
                guard mime.hasPrefix("image/"), data.count <= 20 * 1024 * 1024 else {
                    let mimeLabel = mime.isEmpty ? "empty" : mime
                    throw APIError.transport("无效图片响应（mime=\(mimeLabel), bytes=\(data.count)）")
                }
                return (data, mime)
            } catch let error as APIError {
                throw error
            } catch is CancellationError {
                throw APIError.cancelled
            } catch let error as URLError {
                let mapped = APIError.from(urlError: error)
                if Task.isCancelled { throw APIError.cancelled }
                guard Self.isRetryableNetworkError(error.code, includeNoInternet: false), attempt < maxNetworkRetries else {
                    throw mapped
                }
            } catch {
                throw APIError.transport(error.localizedDescription)
            }
            attempt += 1
            do {
                try await Task.sleep(for: retryBaseDelay * (1 << (attempt - 1)))
            } catch {
                throw APIError.cancelled
            }
        }
    }

    /// Resolves a server-localized image source against the configured server, or nil for any other source.
    func serverImageURL(_ source: String) -> URL? {
        guard let c = URLComponents(string: source), ServerEndpoint.safePath(c.percentEncodedPath) else { return nil }
        let base = endpoint.root.path
        let path: String
        if c.scheme == nil, c.host == nil {
            path = c.path
        } else {
            // Absolute links are local only on the configured origin. Never trust a path alone.
            var origin = URLComponents(url: endpoint.root, resolvingAgainstBaseURL: false)!
            origin.path = ""
            guard let url = c.url, let originURL = origin.url,
                  let originEndpoint = try? ServerEndpoint(root: originURL),
                  originEndpoint.contains(url) else { return nil }
            path = c.path
        }
        let relative: String
        if path.hasPrefix(base + ArticleHTML.serverImagePrefix) {
            relative = String(path.dropFirst(base.count))
        } else if path.hasPrefix(ArticleHTML.serverImagePrefix) {
            relative = path
        } else { return nil }
        guard ArticleHTML.isServerImagePath(relative) else { return nil }
        return endpoint.url(path: relative, query: c.queryItems ?? [])
    }

    public static func defaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    func urlRequest(for request: APIRequest) -> URLRequest {
        var r = URLRequest(url: endpoint.url(path: request.path, query: request.query))
        if let timeout = request.timeoutInterval { r.timeoutInterval = timeout }
        r.httpMethod = request.method.rawValue
        r.setValue("application/json, application/problem+json", forHTTPHeaderField: "Accept")
        if request.authenticated, endpoint.contains(r.url!) {
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let contentType = request.contentType {
            r.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let key = request.idempotencyKey {
            r.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        }
        r.httpBody = request.body
        return r
    }

    public func send(_ request: APIRequest) async throws -> APIResponse {
        do {
            return try await perform(request)
        } catch let error as APIError {
            // Only final API failures count. A readiness 503 has its own meaning,
            // and a failure on a third-party image host says nothing about the API.
            if error.isUnavailable, !Task.isCancelled,
               !(request.path == "/health/ready" && error.status == 503) {
                await requests.serviceUnavailable()
            }
            throw error
        }
    }

    private func perform(_ request: APIRequest) async throws -> APIResponse {
        let urlRequest = urlRequest(for: request)
        guard endpoint.contains(urlRequest.url!) else { throw APIError.transport("Invalid API path") }
        var attempt = 0
        while true {
            if Task.isCancelled { throw APIError.cancelled }
            try await requests.check(authenticated: request.authenticated)
            do {
                try Task.checkCancellation()
                let (data, response) = try await data(for: urlRequest, resourceTimeout: request.resourceTimeout)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else {
                    throw APIError.transport("非 HTTP 响应")
                }
                if (200..<300).contains(http.statusCode) {
                    return APIResponse(data: data, http: http)
                }
                let error = Self.error(status: http.statusCode, data: data, response: http)
                await requests.receive(error)
                throw error
            } catch let error as APIError {
                // Only pure network failures are retried; HTTP errors are returned as-is.
                let networkFailure: Bool
                switch error {
                case .timedOut, .offline, .transport: networkFailure = true
                default: networkFailure = false
                }
                guard networkFailure, request.isRetrySafe, attempt < maxNetworkRetries else { throw error }
            } catch is CancellationError {
                throw APIError.cancelled
            } catch let error as URLError {
                let mapped = APIError.from(urlError: error)
                if Task.isCancelled { throw APIError.cancelled }
                guard Self.isRetryableNetworkError(error.code), request.isRetrySafe, attempt < maxNetworkRetries else {
                    throw mapped
                }
            } catch {
                throw APIError.transport(error.localizedDescription)
            }
            attempt += 1
            do {
                try await Task.sleep(for: retryBaseDelay * (1 << (attempt - 1)))
            } catch {
                throw APIError.cancelled
            }
        }
    }

    private func data(for request: URLRequest, resourceTimeout: Duration?) async throws -> (Data, URLResponse) {
        let delegate = EndpointRedirectGuard(endpoint: endpoint)
        guard let resourceTimeout else { return try await session.data(for: request, delegate: delegate) }
        // A per-request deadline bounds article reads even if a server keeps sending bytes.
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await self.session.data(for: request, delegate: delegate) }
            group.addTask {
                try await Task.sleep(for: resourceTimeout)
                throw APIError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    public func send<T: Decodable>(_ request: APIRequest, as type: T.Type = T.self) async throws -> T {
        let response = try await send(request)
        return try Self.decode(T.self, from: response.data)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONCoding.decoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    static func error(status: Int, data: Data, response: HTTPURLResponse) -> APIError {
        let problem = try? JSONCoding.decoder().decode(ProblemDetails.self, from: data)
        switch status {
        case 401:
            return .unauthorized(problem)
        case 429:
            let retryAfter = APIError.parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"))
            return .rateLimited(retryAfter: retryAfter, problem)
        default:
            return .server(status: status, problem)
        }
    }
}

public enum IdempotencyKey {
    /// A new key per user-initiated operation; the client reuses it for that operation's retries.
    public static func make() -> String { UUID().uuidString.lowercased() }
}

/// Per-connection, bounded memory cache so signing out discards authenticated image data.
private actor ImageCache {
    private let cache = NSCache<NSString, CachedImage>()
    init() { cache.totalCostLimit = 48 * 1024 * 1024 }
    func value(for key: String) -> CachedImage? {
        cache.object(forKey: key as NSString)
    }
    func insert(_ data: Data, mime: String, width: Int?, for key: String) {
        cache.setObject(CachedImage(data: data, mime: mime, width: width), forKey: key as NSString, cost: data.count)
    }
    func removeAll() { cache.removeAllObjects() }
}
private final class CachedImage: Sendable {
    let data: Data
    let mime: String
    let width: Int?
    init(data: Data, mime: String, width: Int?) {
        self.data = data
        self.mime = mime
        self.width = width
    }
}

/// URLSession may retain Authorization on same-origin redirects outside the configured base path.
final class EndpointRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    let endpoint: ServerEndpoint
    init(endpoint: ServerEndpoint) { self.endpoint = endpoint }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.map(endpoint.contains) == true ? request : nil)
    }
}
