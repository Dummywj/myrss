import Foundation

public enum ArticleScope: Hashable, Sendable, Codable {
    case all
    case subscription(String)
    case group(String)
    case starred

    private enum CodingKeys: String, CodingKey {
        case kind
        case id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .all:
            try container.encode("all", forKey: .kind)
        case .starred:
            try container.encode("starred", forKey: .kind)
        case .group(let id):
            try container.encode("group", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .subscription(let id):
            try container.encode("subscription", forKey: .kind)
            try container.encode(id, forKey: .id)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "all": self = .all
        case "starred": self = .starred
        case "group": self = .group(try container.decode(String.self, forKey: .id))
        case "subscription": self = .subscription(try container.decode(String.self, forKey: .id))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container,
                                                   debugDescription: "Unknown article scope")
        }
    }
}

public struct ArticleFilter: Equatable, Hashable, Sendable {
    public var scope: ArticleScope
    public var unreadOnly: Bool

    public init(scope: ArticleScope = .all, unreadOnly: Bool = false) {
        self.scope = scope
        self.unreadOnly = unreadOnly
    }

    var query: [URLQueryItem] {
        var items: [URLQueryItem] = []
        switch scope {
        case .all: break
        case .subscription(let id): items.append(URLQueryItem(name: "subscription_id", value: id))
        case .group(let id): items.append(URLQueryItem(name: "group_id", value: id))
        case .starred: items.append(URLQueryItem(name: "is_starred", value: "true"))
        }
        if unreadOnly { items.append(URLQueryItem(name: "is_read", value: "false")) }
        return items
    }
}

extension APIClient {
    public func latestArticlesChronological(limit: Int = 100) async throws -> [Article] {
        let count = max(1, limit)
        async let unread: Page<Article> = send(APIRequest(.get, "/api/v1/articles", query: [
            URLQueryItem(name: "is_read", value: "false"), URLQueryItem(name: "limit", value: String(count))
        ]))
        async let read: Page<Article> = send(APIRequest(.get, "/api/v1/articles", query: [
            URLQueryItem(name: "is_read", value: "true"), URLQueryItem(name: "limit", value: String(count))
        ]))
        let pages = try await (unread, read)
        var merged: [String: Article] = [:]
        for article in pages.0.items + pages.1.items { merged[article.id] = article }
        return Array(merged.values.sorted(by: Article.readingOrder).prefix(count))
    }

    public func articles(filter: ArticleFilter = ArticleFilter(), cursor: String? = nil, limit: Int = 100) async throws -> Page<Article> {
        var request = APIRequest(.get, "/api/v1/articles", query: filter.query + [
            URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        request.resourceTimeout = .seconds(20)
        return try await send(request)
    }

    public func article(id: String) async throws -> ArticleDetail {
        try await articleWithRaw(id: id).0
    }

    /// The decoded detail with the raw response, which is what the disk cache stores.
    public func articleWithRaw(id: String) async throws -> (ArticleDetail, Data) {
        try await loadArticle(id: id)
    }

    func readerArticleWithRaw(id: String, timeout: Duration = .seconds(20)) async throws -> (ArticleDetail, Data) {
        // A reader deadline applies to its waiter. An offline download sharing the GET can continue.
        return try await withThrowingTaskGroup(of: ArticleDetailReads.Value.self) { group in
            group.addTask { try await self.loadArticle(id: id, requiresCurrent: true) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw APIError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// A lost PATCH response needs a read started after the write, even if a reader GET is in progress.
    func reconcileArticle(id: String) async throws -> ArticleDetail {
        try await loadArticle(id: id, afterCurrent: true).0
    }

    private func loadArticle(id: String, requiresCurrent: Bool = false, afterCurrent: Bool = false) async throws -> (ArticleDetail, Data) {
        try await requests.check(authenticated: true)
        return try await detailReads.load(id: id, requiresCurrent: requiresCurrent, afterCurrent: afterCurrent) {
            let response = try await self.send(APIRequest(.get, "/api/v1/articles/\(id)"))
            return (try Self.decode(ArticleDetail.self, from: response.data), response.data)
        }
    }

    public func updateArticleState(id: String, patch: ArticleStatePatch) async throws -> ArticleState {
        guard patch.isRead != nil || patch.isStarred != nil else { throw APIError.decoding("文章状态修改不能为空") }
        return try await send(APIRequest.json(.patch, "/api/v1/articles/\(id)/state", body: patch))
    }

    public func updateReadingPosition(id: String, position: ReadingPosition) async throws -> ReadingPosition {
        let request = try APIRequest.json(.put, "/api/v1/articles/\(id)/reading-position", body: RemoteReadingPosition(position))
        return try await send(request, as: RemoteReadingPosition.self).readingPosition
    }
}

/// Shares an authenticated GET and its decode across the reader, warmup and offline sync.
@MainActor
final class ArticleDetailReads {
    typealias Value = (ArticleDetail, Data)

    private struct Read {
        let generation: UUID
        let task: Task<Void, Never>
        var predatesRefresh = false
        var waiters: [UUID: CheckedContinuation<Value, any Error>] = [:]
    }

    private var reads: [String: Read] = [:]
    private var epoch = UUID()

    nonisolated init() {}

    func load(id: String, requiresCurrent: Bool, afterCurrent: Bool,
              fetch: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            let epoch = self.epoch
            if let read = reads[id], afterCurrent || (requiresCurrent && read.predatesRefresh) {
                // Preserve subscribers to the earlier response while waiting to start the fresh GET.
                _ = try? await join(id: id, waiter: waiter, fetch: fetch)
                guard epoch == self.epoch else { throw APIError.cancelled }
            }
            let value = try await join(id: id, waiter: waiter, fetch: fetch)
            guard !Task.isCancelled else { throw APIError.cancelled }
            return value
        } onCancel: {
            Task { @MainActor in self.cancel(id: id, waiter: waiter) }
        }
    }

    private func join(id: String, waiter: UUID, fetch: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
            guard !Task.isCancelled else {
                continuation.resume(throwing: APIError.cancelled)
                return
            }
            if reads[id] == nil {
                let generation = UUID()
                let task = Task { [weak self] in
                    let result: Result<Value, any Error>
                    do { result = .success(try await fetch()) }
                    catch { result = .failure(error) }
                    guard let self, self.reads[id]?.generation == generation,
                          let read = self.reads.removeValue(forKey: id) else { return }
                    for continuation in read.waiters.values { continuation.resume(with: result) }
                }
                reads[id] = Read(generation: generation, task: task)
            }
            reads[id]?.waiters[waiter] = continuation
        }
    }

    func waiterCount(for id: String) -> Int { reads[id]?.waiters.count ?? 0 }

    func markReadsBeforeRefresh() {
        for id in Array(reads.keys) { reads[id]?.predatesRefresh = true }
    }

    private func cancel(id: String, waiter: UUID) {
        guard let continuation = reads[id]?.waiters.removeValue(forKey: waiter) else { return }
        if reads[id]?.waiters.isEmpty == true { reads.removeValue(forKey: id)?.task.cancel() }
        continuation.resume(throwing: APIError.cancelled)
    }

    func cancelAll() {
        epoch = UUID()
        let cancelled = reads
        reads.removeAll()
        for read in cancelled.values {
            read.task.cancel()
            for continuation in read.waiters.values { continuation.resume(throwing: APIError.cancelled) }
        }
    }
}
