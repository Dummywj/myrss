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
        try await send(APIRequest(.get, "/api/v1/articles/\(id)"))
    }

    /// The decoded detail with the raw response, which is what the disk cache stores.
    public func articleWithRaw(id: String) async throws -> (ArticleDetail, Data) {
        try await articleWithRaw(id: id, resourceTimeout: nil)
    }

    func articleWithRaw(id: String, resourceTimeout: Duration?) async throws -> (ArticleDetail, Data) {
        var request = APIRequest(.get, "/api/v1/articles/\(id)")
        request.resourceTimeout = resourceTimeout
        let response = try await send(request)
        return (try Self.decode(ArticleDetail.self, from: response.data), response.data)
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
