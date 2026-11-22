import Foundation

public struct LibrarySnapshot: Codable, Sendable, Equatable {
    public var groups: [FeedGroup]
    public var subscriptions: [Subscription]
    public var savedAt: Date
    public init(groups: [FeedGroup], subscriptions: [Subscription], savedAt: Date = Date()) {
        self.groups = groups; self.subscriptions = subscriptions; self.savedAt = savedAt
    }
}

public struct OfflineArticleIndex: Codable, Sendable, Equatable {
    public var articles: [Article]
    public var imageRefs: [String: [String]]
    public var lastSyncedAt: Date?
    public init(articles: [Article], imageRefs: [String: [String]] = [:], lastSyncedAt: Date? = nil) {
        self.articles = articles; self.imageRefs = imageRefs; self.lastSyncedAt = lastSyncedAt
    }
}

public struct PendingReadingPosition: Codable, Sendable, Equatable {
    public var articleId: String
    public var position: ReadingPosition

    public init(articleId: String, position: ReadingPosition) {
        self.articleId = articleId
        self.position = position
    }
}

public struct PendingArticleStateMutation: Codable, Sendable, Equatable {
    public var articleId: String
    public var isRead: Bool?
    public var isStarred: Bool?
    public var updatedAt: Date
    public init(articleId: String, isRead: Bool? = nil, isStarred: Bool? = nil, updatedAt: Date = Date()) {
        self.articleId = articleId; self.isRead = isRead; self.isStarred = isStarred; self.updatedAt = updatedAt
    }

    func apply(to article: inout Article) {
        if let isRead { article.isRead = isRead }
        if let isStarred { article.isStarred = isStarred }
    }
}

public actor OfflineStore {
    public let directory: URL
    private let encoder = JSONCoding.encoder()
    private let decoder = JSONCoding.decoder()
    private let manager = FileManager.default

    public init(directory: URL) { self.directory = directory }

    public static func standard(for endpoint: ServerEndpoint) -> OfflineStore? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return OfflineStore(directory: base.appendingPathComponent("MyRSS/cache/offline-\(ArticleDiskCache.serverKey(endpoint))", isDirectory: true))
    }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
    private func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        let fileURL = url(name)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            try? manager.removeItem(at: fileURL)
            return nil
        }
    }
    private func save<T: Encodable>(_ value: T, _ name: String) {
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url(name), options: .atomic)
        } catch { }
    }

    public func loadLibrarySnapshot() -> LibrarySnapshot? { load(LibrarySnapshot.self, "library-snapshot.json") }
    public func saveLibrarySnapshot(_ value: LibrarySnapshot) { save(value, "library-snapshot.json") }
    public func loadArticleIndex() -> OfflineArticleIndex? { load(OfflineArticleIndex.self, "articles-index.json") }
    public func saveArticleIndex(_ value: OfflineArticleIndex) {
        let articles = Array(value.articles.sorted(by: Article.readingOrder).prefix(100))
        let ids = Set(articles.map(\.id))
        let refs = value.imageRefs.filter { ids.contains($0.key) }
        save(OfflineArticleIndex(articles: articles, imageRefs: refs, lastSyncedAt: value.lastSyncedAt), "articles-index.json")
    }
    public func loadOutbox() -> [PendingArticleStateMutation] { load([PendingArticleStateMutation].self, "state-outbox.json") ?? [] }

    public func loadPositionOutbox() -> [PendingReadingPosition] {
        load([PendingReadingPosition].self, "position-outbox.json") ?? []
    }

    @discardableResult
    public func enqueueReadingPosition(articleId: String, position: ReadingPosition) -> [PendingReadingPosition] {
        var values = loadPositionOutbox()
        if let index = values.firstIndex(where: { $0.articleId == articleId }) {
            if position.savedAt > values[index].position.savedAt { values[index].position = position }
        } else {
            values.append(PendingReadingPosition(articleId: articleId, position: position))
        }
        values.sort { ($0.position.savedAt, $0.articleId) < ($1.position.savedAt, $1.articleId) }
        save(values, "position-outbox.json")
        return values
    }

    @discardableResult
    public func removeReadingPosition(articleId: String, matching sent: PendingReadingPosition? = nil) -> [PendingReadingPosition] {
        var values = loadPositionOutbox()
        let count = values.count
        values.removeAll { $0.articleId == articleId && (sent == nil || $0 == sent) }
        if values.count != count { save(values, "position-outbox.json") }
        return values
    }

    public func updateCachedArticleState(id: String, isRead: Bool?, isStarred: Bool?) {
        guard var index = loadArticleIndex(), let position = index.articles.firstIndex(where: { $0.id == id }) else { return }
        if let isRead { index.articles[position].isRead = isRead }
        if let isStarred { index.articles[position].isStarred = isStarred }
        saveArticleIndex(index)
    }

    @discardableResult
    public func enqueueMutation(articleId: String, patch: ArticleStatePatch, now: Date = Date()) -> [PendingArticleStateMutation] {
        var values = loadOutbox()
        if let i = values.firstIndex(where: { $0.articleId == articleId }) {
            if let isRead = patch.isRead { values[i].isRead = isRead }
            if let isStarred = patch.isStarred { values[i].isStarred = isStarred }
            values[i].updatedAt = now
        } else {
            values.append(PendingArticleStateMutation(articleId: articleId, isRead: patch.isRead, isStarred: patch.isStarred, updatedAt: now))
        }
        save(values, "state-outbox.json")
        return loadOutbox()
    }

    @discardableResult
    public func removeMutation(articleId: String, matching sent: PendingArticleStateMutation? = nil) -> [PendingArticleStateMutation] {
        var values = loadOutbox()
        let count = values.count
        values.removeAll { $0.articleId == articleId && (sent == nil || $0 == sent) }
        guard values.count != count else { return values }
        save(values, "state-outbox.json")
        return loadOutbox()
    }
    func finishMutation(_ mutation: PendingArticleStateMutation, state: ArticleState) -> [PendingArticleStateMutation] {
        updateCachedArticleState(id: mutation.articleId, isRead: state.isRead, isStarred: state.isStarred)
        return removeMutation(articleId: mutation.articleId, matching: mutation)
    }

    public func clearCachedContent() {
        try? manager.removeItem(at: url("library-snapshot.json"))
        try? manager.removeItem(at: url("articles-index.json"))
    }
    public func totalCacheBytes() -> Int {
        manager.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])?.reduce(0) { total, item in
            total + ((item as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0)
        } ?? 0
    }
}
