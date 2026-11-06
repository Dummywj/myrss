import Foundation

public enum ArticleScope: Hashable, Sendable {
    case all
    case subscription(String)
    case group(String)
    case starred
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
    public func articles(filter: ArticleFilter = ArticleFilter(), cursor: String? = nil, limit: Int = 50) async throws -> Page<Article> {
        try await send(APIRequest(.get, "/api/v1/articles", query: filter.query + [
            URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "limit", value: String(limit)),
        ]))
    }

    public func article(id: String) async throws -> ArticleDetail {
        try await send(APIRequest(.get, "/api/v1/articles/\(id)"))
    }

    /// The decoded detail with the raw response, which is what the disk cache stores.
    public func articleWithRaw(id: String) async throws -> (ArticleDetail, Data) {
        let response = try await send(APIRequest(.get, "/api/v1/articles/\(id)"))
        return (try Self.decode(ArticleDetail.self, from: response.data), response.data)
    }

    public func updateArticleState(id: String, patch: ArticleStatePatch) async throws -> ArticleState {
        guard patch.isRead != nil || patch.isStarred != nil else { throw APIError.decoding("文章状态修改不能为空") }
        return try await send(APIRequest.json(.patch, "/api/v1/articles/\(id)/state", body: patch))
    }
}
