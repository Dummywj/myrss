import Foundation
import Observation

@MainActor
@Observable
public final class OfflineCacheManager {
    @ObservationIgnored public let client: APIClient
    @ObservationIgnored public let offlineStore: OfflineStore
    @ObservationIgnored public let articles: ArticlesModel
    @ObservationIgnored public let library: LibraryModel
    @ObservationIgnored public let defaults: UserDefaults
    @ObservationIgnored public let articleLimit: Int
    @ObservationIgnored private let autoSyncCooldown: TimeInterval
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var lastAttemptAt: Date?

    public var autoPrecacheEnabled: Bool {
        didSet { defaults.set(autoPrecacheEnabled, forKey: "myrss.offline.autoPrecacheEnabled") }
    }
    public private(set) var cachedArticleCount = 0
    public private(set) var articleBytes = 0
    public private(set) var imageBytes = 0
    public var totalBytes: Int { articleBytes + imageBytes }
    public private(set) var isSyncing = false
    public private(set) var syncCompleted = 0
    public private(set) var syncTotal = 0
    public private(set) var lastSyncedAt: Date?
    public private(set) var lastSyncIncomplete = false
    public private(set) var pendingMutationCount = 0

    public init(client: APIClient, offlineStore: OfflineStore, articles: ArticlesModel, library: LibraryModel,
                defaults: UserDefaults = .standard, articleLimit: Int = 100, autoSyncCooldown: TimeInterval = 300,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.client = client; self.offlineStore = offlineStore; self.articles = articles; self.library = library
        self.defaults = defaults; self.articleLimit = articleLimit; self.autoSyncCooldown = autoSyncCooldown; self.now = now
        autoPrecacheEnabled = defaults.object(forKey: "myrss.offline.autoPrecacheEnabled") as? Bool ?? true
        articles.onPendingMutationsChanged = { [weak self] count in self?.pendingMutationCount = count }
    }

    public func refreshStats() async {
        cachedArticleCount = await client.articleCache?.count ?? 0
        articleBytes = await client.articleCache?.totalBytes ?? 0
        imageBytes = await client.imageCacheBytes
        lastSyncedAt = await offlineStore.loadArticleIndex()?.lastSyncedAt
        pendingMutationCount = await offlineStore.loadOutbox().count
    }

    public func scheduleAutoSyncIfNeeded() {
        guard autoPrecacheEnabled, !isSyncing, client.requests.canRequest,
              lastAttemptAt.map({ now().timeIntervalSince($0) < autoSyncCooldown }) != true else { return }
        syncTask = Task { [weak self] in await self?.syncNow(force: false) }
    }

    public func syncNow(force: Bool = true) async {
        guard client.requests.canRequest, !isSyncing else { return }
        lastAttemptAt = now(); isSyncing = true; lastSyncIncomplete = false
        defer { isSyncing = false; syncTask = nil }
        _ = await articles.syncPendingMutations()
        guard client.requests.canRequest else { lastSyncIncomplete = true; await refreshStats(); return }
        guard let top = try? await client.latestArticlesChronological(limit: articleLimit) else { lastSyncIncomplete = true; await refreshStats(); return }
        articles.ingestOfflineIndex(top)
        await client.articleCache?.prune(keeping: Set(top.map(\.id)))
        var refs = (await offlineStore.loadArticleIndex())?.imageRefs ?? [:]
        let topIDs = Set(top.map(\.id)); refs = refs.filter { topIDs.contains($0.key) }
        syncTotal = top.count; syncCompleted = 0
        for article in top {
            guard !Task.isCancelled, client.requests.canRequest else { lastSyncIncomplete = true; break }
            var detail: ArticleDetail
            if let cached = await client.articleCache?.load(id: article.id) { detail = cached.detail }
            else if let loaded = try? await client.articleWithRaw(id: article.id) {
                detail = loaded.0; await client.articleCache?.save(raw: loaded.1, detail: loaded.0)
            } else { lastSyncIncomplete = true; break }
            let sources = ImageVariants.extractImageSources(from: detail, baseURL: ArticleHTML.browserURL(detail.article.url))
            refs[article.id] = sources
            for source in sources {
                guard client.requests.canRequest else { lastSyncIncomplete = true; break }
                _ = await client.precacheImage(canonical: source)
            }
            syncCompleted += 1
        }
        let finished = !lastSyncIncomplete && syncCompleted == top.count
        await offlineStore.saveArticleIndex(OfflineArticleIndex(articles: top, imageRefs: refs, lastSyncedAt: finished ? now() : (await offlineStore.loadArticleIndex()?.lastSyncedAt)))
        if finished { await client.pruneImages(keeping: Set(refs.values.flatMap { $0 })) }
        await refreshStats()
    }

    public func cancelSync() { syncTask?.cancel(); syncTask = nil }
    public func clearCache() async {
        cancelSync(); await client.articleCache?.removeAll(); await client.clearImageDiskCache(); await offlineStore.clearCachedContent()
        lastSyncedAt = nil; lastSyncIncomplete = false; await refreshStats()
    }
}
