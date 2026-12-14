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
    @ObservationIgnored private var isClearing = false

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
        guard autoPrecacheEnabled,
              lastAttemptAt.map({ now().timeIntervalSince($0) < autoSyncCooldown }) != true else { return }
        startSync()
    }

    public func syncNow(force: Bool = true) async {
        startSync()
        guard let task = syncTask else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func startSync() {
        guard client.requests.canRequest, syncTask == nil, !isClearing else { return }
        lastAttemptAt = now()
        isSyncing = true
        lastSyncIncomplete = false
        syncCompleted = 0
        syncTotal = 0
        syncTask = Task(priority: .utility) { [weak self] in await self?.runSync() }
    }

    private func runSync() async {
        defer { isSyncing = false; syncTask = nil }
        do {
            _ = await articles.syncPendingMutations()
            try checkSyncCanContinue()
            let stateSnapshot = articles.stateRevisions
            let top = try await client.latestArticlesChronological(limit: articleLimit)
            await articles.ingestReadingPositions(top)
            try checkSyncCanContinue()
            let priorRefs = await offlineStore.loadArticleIndex()?.imageRefs ?? [:]
            try checkSyncCanContinue()
            syncTotal = top.count
            var cachedArticles: [Article] = []
            var refs: [String: [String]] = [:]
            for article in top {
                try checkSyncCanContinue()
                defer { syncCompleted += 1 }
                let disk = client.articleCache
                if let knownSources = priorRefs[article.id], await disk?.contains(id: article.id) == true {
                    try checkSyncCanContinue()
                    try await precacheImages(knownSources)
                    refs[article.id] = knownSources
                    cachedArticles.append(article)
                    continue
                }
                let detail: ArticleDetail
                if let cached = await disk?.load(id: article.id) {
                    detail = cached.detail
                } else {
                    do {
                        let detailRevision = articles.detailRevision
                        let (loaded, raw) = try await client.articleWithRaw(id: article.id)
                        try checkSyncCanContinue()
                        detail = loaded
                        if let disk {
                            await disk.saveIfAbsent(raw: raw, detail: detail)
                            try checkSyncCanContinue()
                            if articles.detailRevision == detailRevision {
                                articles.refreshedDetails.insert(article.id)
                            }
                        }
                    } catch {
                        if Self.interruptsSync(error) { throw error }
                        // A detail can disappear after the list was fetched.
                        continue
                    }
                }
                try checkSyncCanContinue()
                await articles.ingestReadingPositions([detail.article])
                // The synchronous HTML scan runs on a child task without MainActor isolation.
                async let extracted = Self.imageSources(in: detail)
                let sources = await extracted
                try checkSyncCanContinue()
                try await precacheImages(sources)
                refs[article.id] = sources
                cachedArticles.append(article)
            }
            let outbox = await offlineStore.loadOutbox()
            try checkSyncCanContinue()
            let pending = Dictionary(outbox.map { ($0.articleId, $0) }, uniquingKeysWith: { _, last in last })
            for index in cachedArticles.indices {
                articles.preserveStateChanges(in: &cachedArticles[index], since: stateSnapshot)
                let id = cachedArticles[index].id
                pending[id]?.apply(to: &cachedArticles[index])
            }
            await offlineStore.saveArticleIndex(OfflineArticleIndex(articles: cachedArticles, imageRefs: refs, lastSyncedAt: now()))
            articles.ingestOfflineIndex(cachedArticles)
            await client.articleCache?.prune(keeping: Set(cachedArticles.map(\.id)))
            await client.pruneImages(keeping: Set(refs.values.flatMap { $0 }))
        } catch {
            lastSyncIncomplete = true
        }
        await refreshStats()
    }

    private func checkSyncCanContinue() throws {
        try Task.checkCancellation()
        try client.requests.check(authenticated: true)
    }

    private nonisolated static func imageSources(in detail: ArticleDetail) -> [String] {
        ImageVariants.extractImageSources(from: detail, baseURL: ArticleHTML.browserURL(detail.article.url))
    }

    private nonisolated static func interruptsSync(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return true }
        return api == .cancelled || api.isTransient || api.status == 401 || api.status == 429
    }

    private func precacheImages(_ sources: [String]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            let client = client
            var remaining = sources.makeIterator()
            func submit(_ source: String) {
                group.addTask {
                    try Task.checkCancellation()
                    do { try await client.cacheOfflineImage(canonical: source) }
                    catch where Self.interruptsSync(error) { throw error }
                    catch { /* A missing or inaccessible image does not stop the article sync. */ }
                }
            }
            for _ in 0..<3 {
                guard let source = remaining.next() else { break }
                submit(source)
            }
            while try await group.next() != nil {
                try checkSyncCanContinue()
                if let source = remaining.next() { submit(source) }
            }
        }
    }

    public func cancelSync() { syncTask?.cancel() }

    public func clearCache() async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }
        let task = syncTask
        task?.cancel()
        await task?.value
        await client.articleCache?.removeAll()
        await client.clearImageDiskCache()
        await offlineStore.clearCachedContent()
        lastSyncIncomplete = false
        await refreshStats()
    }
}
