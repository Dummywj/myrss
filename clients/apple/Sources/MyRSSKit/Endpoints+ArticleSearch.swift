import Foundation

public enum ArticleSearchSort: String, Codable, CaseIterable, Sendable {
    case relevance, latest
}

public enum ArticleSearchMode: String, Codable, Sendable {
    case hybrid, lexical
}

public enum ArticleSearchMatchSource: String, Codable, Sendable {
    case title, summary, body
}

public enum ArticleSearchStateFilter: String, Codable, CaseIterable, Sendable {
    case all, read, unread, starred

    public func matches(_ article: Article) -> Bool {
        switch self {
        case .all: true
        case .read: article.isRead
        case .unread: !article.isRead
        case .starred: article.isStarred
        }
    }
}

public struct ArticleSearchHit: Codable, Equatable, Identifiable, Sendable {
    public var article: Article
    public let snippet: String
    public let highlights: [String]
    public let matchSource: ArticleSearchMatchSource
    public let score: Double
    public var id: String { article.id }

    enum CodingKeys: String, CodingKey {
        case article, snippet, highlights, score
        case matchSource = "match_source"
    }
}

public struct ArticleSearchResponse: Codable, Equatable, Sendable {
    public let query: String
    public let mode: ArticleSearchMode
    public let total: Int
    public let hasMore: Bool
    public let items: [ArticleSearchHit]

    enum CodingKeys: String, CodingKey {
        case query, mode, total, items
        case hasMore = "has_more"
    }
}

extension APIClient {
    public func searchArticles(query: String, limit: Int = 20, offset: Int = 0,
                               subscriptionID: String? = nil, groupID: String? = nil,
                               isRead: Bool? = nil, isStarred: Bool? = nil,
                               sort: ArticleSearchSort = .relevance) async throws -> ArticleSearchResponse {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.unicodeScalars.count <= 200 else {
            throw APIError.decoding("搜索词须为 1 至 200 个字符")
        }
        guard (1...50).contains(limit), offset >= 0 else {
            throw APIError.decoding("无效的搜索分页参数")
        }
        let items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "sort", value: sort.rawValue),
            subscriptionID.map { URLQueryItem(name: "subscription_id", value: $0) },
            groupID.map { URLQueryItem(name: "group_id", value: $0) },
            isRead.map { URLQueryItem(name: "is_read", value: String($0)) },
            isStarred.map { URLQueryItem(name: "is_starred", value: String($0)) }
        ].compactMap { $0 }
        var request = APIRequest(.get, "/api/v1/articles/search", query: items)
        request.resourceTimeout = .seconds(20)
        return try await send(request)
    }
}
