import CryptoKit
import Foundation

/// An article detail restored from disk together with the revision it was stored under.
public struct CachedArticle: Sendable {
    public let detail: ArticleDetail
    public let revision: String
}

/// Persistent article bodies in Application Support/MyRSS/cache, keyed by article id and tagged with the
/// content revision (the server's `updated_at`, or a fingerprint of the content on servers without one).
public struct ArticleDiskCache: Sendable {
    public static let defaultLimitBytes = 200 * 1024 * 1024
    public static let defaultArticleLimit = 100
    let store: DiskLRUCache

    public init(directory: URL, limitBytes: Int = Self.defaultLimitBytes, limitCount: Int = Self.defaultArticleLimit, now: @escaping @Sendable () -> Date = { Date() }) {
        store = DiskLRUCache(directory: directory, limitBytes: limitBytes, limitCount: limitCount, now: now)
    }

    /// `Application Support/MyRSS/cache/articles-<server hash>`; one folder per server so accounts never mix.
    public static func standard(for endpoint: ServerEndpoint) -> ArticleDiskCache? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return ArticleDiskCache(directory: base.appendingPathComponent("MyRSS/cache/articles-\(serverKey(endpoint))", isDirectory: true))
    }

    public static func serverKey(_ endpoint: ServerEndpoint) -> String {
        SHA256.hash(data: Data(endpoint.root.absoluteString.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    public func load(id: String) async -> CachedArticle? {
        guard let entry = await store.value(forKey: id) else { return nil }
        guard let detail = try? JSONCoding.decoder().decode(ArticleDetail.self, from: entry.data) else {
            await store.remove(key: id)
            return nil
        }
        return CachedArticle(detail: detail, revision: entry.tag)
    }

    public func save(raw: Data, detail: ArticleDetail) async {
        await store.insert(raw, tag: Self.revision(of: detail), forKey: detail.article.id)
    }

    func saveIfAbsent(raw: Data, detail: ArticleDetail) async {
        await store.insertIfAbsent(raw, tag: Self.revision(of: detail), forKey: detail.article.id)
    }

    public func removeAll() async { await store.removeAll() }
    public var totalBytes: Int { get async { await store.totalBytes } }
    public var count: Int { get async { await store.count } }
    public func contains(id: String) async -> Bool { await store.contains(key: id) }
    public func prune(keeping ids: Set<String>) async { await store.prune(keepingKeys: ids) }

    /// `updated_at` when the server sends it, else a digest of everything the reader renders.
    public static func revision(of detail: ArticleDetail) -> String {
        if let updated = detail.updatedAt, !updated.isEmpty { return "u:" + updated }
        var hasher = SHA256()
        for part in [detail.article.title, detail.contentHtml, detail.contentHtmlZh, detail.contentText, detail.article.contentHtml] {
            hasher.update(data: Data((part ?? "").utf8)); hasher.update(data: Data([0]))
        }
        return "h:" + hasher.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a cached article should be fetched again in the background.
    /// With a server revision, only a different one triggers a fetch; without one, the first open per session revalidates.
    public static func needsRefresh(cached: CachedArticle, serverRevision: String?, refreshedThisSession: Bool) -> Bool {
        if let serverRevision, !serverRevision.isEmpty { return cached.revision != "u:" + serverRevision }
        return !refreshedThisSession
    }
}
