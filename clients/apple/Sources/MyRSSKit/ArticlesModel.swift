import Foundation
import Observation

@MainActor
@Observable
public final class ArticlesModel {
    public private(set) var filter: ArticleFilter
    public private(set) var nextCursor: String?
    public private(set) var isLoading = false
    public private(set) var isRefreshing = false
    public private(set) var message: String?
    public private(set) var stateMessages: [String: String] = [:]
    public private(set) var hasLoaded = false
    public private(set) var knownArticles: [String: Article] = [:]
    public private(set) var pendingMutationCount = 0
    public private(set) var isSyncingPendingMutations = false
    public var onPendingMutationsChanged: ((Int) -> Void)?
    private var ids: [String] = []
    private var outboxFilterIDs: Set<String> = []
    private var details: [String: ArticleDetail] = [:]
    @ObservationIgnored private var offlineIndexArticles: [Article] = []
    @ObservationIgnored private var pendingOutbox: [String: PendingArticleStateMutation] = [:]
    @ObservationIgnored private var outboxSync: Task<Int, Never>?
    @ObservationIgnored private var outboxWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    @ObservationIgnored private let offlineStore: OfflineStore?
    @ObservationIgnored private let positions: ReadingPositionStore?
    @ObservationIgnored private let preferences: ClientPreferences?
    @ObservationIgnored private var positionUploads: [String: Task<Void, Never>] = [:]

    // Filter entries reference one shared article store, so writes and rollbacks update every view.
    private struct CachedFilter {
        var ids: [String]
        var outboxIDs: Set<String>
        var cursor: String?
        var loadedAt: Date
        var lastUsed: UInt64
        var message: String?
        var retryAt: Date?
        var failedFirstPage = false
    }
    @ObservationIgnored private var filters: [ArticleFilter: CachedFilter] = [:]
    @ObservationIgnored private var detailUsage: [String: UInt64] = [:]
    @ObservationIgnored private var detailWarmup: (id: String, task: Task<Void, Never>)?
    @ObservationIgnored private var attemptedWarmups: [String] = []
    @ObservationIgnored private var prefetchedAt: [String: Date] = [:]
    @ObservationIgnored var detailRequests: [String: UUID] = [:]
    @ObservationIgnored private var usage: UInt64 = 0
    @ObservationIgnored private let cacheLifetime: TimeInterval
    @ObservationIgnored private let filterCacheLimit: Int
    @ObservationIgnored private let articleLimit: Int
    @ObservationIgnored private let detailCacheLimit: Int
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var failedFirstPage = false
    @ObservationIgnored private(set) var cacheRevision = UUID()
    public private(set) var detailRevision = UUID()

    @ObservationIgnored public let client: APIClient
    @ObservationIgnored private let library: LibraryModel?
    @ObservationIgnored private let errorMessage: (Error) -> String
    @ObservationIgnored private let readChanged: (String, Int) -> Void
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var retryAt: Date?
    @ObservationIgnored private var searchArticleIDs: Set<String> = []
    @ObservationIgnored private var confirmed: [String: Article] = [:]
    @ObservationIgnored private(set) var stateRevisions: [String: UUID] = [:]
    @ObservationIgnored private var pending: [String: [Mutation]] = [:]
    @ObservationIgnored private var writes: [String: Task<Bool, Never>] = [:]
    @ObservationIgnored private var failedPatches: [String: ArticleStatePatch] = [:]
    @ObservationIgnored private var stateRetryAt: [String: Date] = [:]
    @ObservationIgnored private var invalidatedPagination: Set<ArticleFilter> = []

    private struct Mutation {
        let id = UUID()
        let patch: ArticleStatePatch
    }

    public init(client: APIClient, library: LibraryModel? = nil, connection: ConnectionModel? = nil,
                cacheLifetime: TimeInterval = 60, filterCacheLimit: Int = 20,
                articleLimit: Int = 1000, detailCacheLimit: Int = 100,
                now: @escaping () -> Date = Date.init, offlineStore: OfflineStore? = nil,
                preferences: ClientPreferences? = nil, initialScope: ArticleScope? = nil,
                positions: ReadingPositionStore? = nil,
                message: @escaping (Error) -> String = { $0.localizedDescription }) {
        self.filter = ArticleFilter(scope: initialScope ?? .all, unreadOnly: preferences?.unreadOnly ?? false)
        self.preferences = preferences
        self.client = client
        self.cacheLifetime = cacheLifetime
        self.filterCacheLimit = max(1, filterCacheLimit)
        self.articleLimit = max(1, articleLimit)
        self.detailCacheLimit = max(1, detailCacheLimit)
        self.now = now
        self.offlineStore = offlineStore
        self.positions = positions
        self.library = library
        errorMessage = message
        readChanged = { [weak library] id, delta in library?.adjustUnreadCount(subscriptionId: id, by: delta) }
        connection?.registerArticles(self)
    }

    public var articles: [Article] {
        if outboxFilterIDs.isEmpty { return ids.compactMap { knownArticles[$0] }.sorted(by: Article.readingOrder) }
        let scopeSubscriptionIDs = scopeSubscriptionIDs
        let fetched = ids.compactMap { knownArticles[$0] }.filter {
            !outboxFilterIDs.contains($0.id) || matchesStateFilter($0)
        }
        let locallyIncluded = outboxFilterIDs.subtracting(ids).compactMap { knownArticles[$0] }.filter {
            matchesStateFilter($0) && matchesScope($0, subscriptionIDs: scopeSubscriptionIDs)
        }
        return Array((fetched + locallyIncluded).sorted(by: Article.readingOrder).prefix(articleLimit))
    }

    public func containsArticleInCurrentList(_ id: String) -> Bool {
        if !outboxFilterIDs.isEmpty { return articles.contains { $0.id == id } }
        return ids.contains(id) && knownArticles[id] != nil
    }

    public var hasMore: Bool {
        !client.requests.prefersCachedContent && (nextCursor != nil || invalidatedPagination.contains(filter))
    }
    public var emptyMessage: String {
        filter.unreadOnly ? "暂无未读文章" : (filter.scope == .starred ? "暂无收藏文章" : "暂无文章")
    }

    public func hydrateFromOfflineStore() async {
        guard let offlineStore else { return }
        let revision = cacheRevision
        let index = await offlineStore.loadArticleIndex()
        guard cacheRevision == revision else { return }
        let outbox = await offlineStore.loadOutbox()
        guard cacheRevision == revision else { return }
        replacePendingOutbox(with: outbox)
        if let index {
            ingestOfflineIndex(index.articles)
            await mergeRemotePositions(from: index.articles)
        }
    }

    public func ingestReadingPositions(_ articles: [Article]) async {
        await mergeRemotePositions(from: articles)
    }

    private func mergeRemotePositions(from articles: [Article]) async {
        guard let positions else { return }
        let candidates = articles.compactMap { article -> (String, ReadingPosition)? in
            guard let remote = article.readingPosition else { return nil }
            if case .loaded(let local?) = positions.cachedPosition(for: article.id), local.savedAt >= remote.savedAt { return nil }
            return (article.id, remote)
        }
        guard !candidates.isEmpty else { return }
        let revision = cacheRevision
        let pending = await offlineStore?.loadPositionOutbox() ?? []
        guard cacheRevision == revision, !Task.isCancelled else { return }
        let pendingByID = Dictionary(pending.map { ($0.articleId, $0.position) }, uniquingKeysWith: { first, last in
            first.savedAt >= last.savedAt ? first : last
        })
        await positions.mergeRemote(candidates.filter { id, position in
            pendingByID[id]?.savedAt ?? .distantPast < position.savedAt
        })
    }

    public func ingestOfflineIndex(_ articles: [Article]) {
        offlineIndexArticles = articles.map { article in
            var value = article
            if let previous = confirmed[article.id], pending[article.id]?.isEmpty == false || pendingOutbox[article.id] != nil {
                value.isRead = previous.isRead
                value.isStarred = previous.isStarred
            }
            pendingOutbox[article.id]?.apply(to: &value)
            return value
        }
        for article in articles where pending[article.id]?.isEmpty != false {
            // On cold launch an outbox entry may not have a corresponding in-memory article yet.
            guard pendingOutbox[article.id] == nil || confirmed[article.id] == nil else { continue }
            confirmed[article.id] = article
            render(id: article.id, adjustCount: false)
        }
        if !client.requests.isOnline || (!hasLoaded && ids.isEmpty) { renderOffline() }
    }

    func preserveStateChanges(in article: inout Article, since snapshot: [String: UUID]) {
        guard stateRevisions[article.id] != snapshot[article.id], let current = confirmed[article.id] else { return }
        article.isRead = current.isRead
        article.isStarred = current.isStarred
    }

    private func replacePendingOutbox(with mutations: [PendingArticleStateMutation]) {
        pendingOutbox = Dictionary(mutations.map { ($0.articleId, $0) }, uniquingKeysWith: { _, last in last })
        pendingMutationCount = pendingOutbox.count
        onPendingMutationsChanged?(pendingMutationCount)
    }

    private func renderOffline() {
        var values = offlineIndexArticles
        for value in values where confirmed[value.id] == nil {
            confirmed[value.id] = value
            render(id: value.id, adjustCount: false)
        }
        let scopeSubscriptionIDs = scopeSubscriptionIDs
        values = values.filter { matchesStateFilter($0) && matchesScope($0, subscriptionIDs: scopeSubscriptionIDs) }
        values.sort(by: Article.readingOrder)
        outboxFilterIDs = []
        ids = values.map(\.id); nextCursor = nil; hasLoaded = true; message = nil; failedFirstPage = false
    }

    private func matchesStateFilter(_ article: Article) -> Bool {
        (!filter.unreadOnly || !article.isRead) && (filter.scope != .starred || article.isStarred)
    }

    private var scopeSubscriptionIDs: Set<String>? {
        switch filter.scope {
        case .all, .starred: return nil
        case .subscription(let id): return [id]
        case .group(let id):
            return Set((library?.subscriptions(in: id, includingDescendants: true) ?? []).map(\.id))
        }
    }

    private func matchesScope(_ article: Article, subscriptionIDs: Set<String>?) -> Bool {
        guard let subscriptionIDs else { return true }
        return article.subscriptionId.map(subscriptionIDs.contains) == true
    }

    private var pendingFilterIDs: Set<String> {
        Set(pendingOutbox.values.lazy.filter {
            (self.filter.unreadOnly && $0.isRead != nil) || (self.filter.scope == .starred && $0.isStarred != nil)
        }.map(\.articleId))
    }

    public func setFilter(_ newFilter: ArticleFilter) async {
        guard !Task.isCancelled else { return }
        preferences?.unreadOnly = newFilter.unreadOnly
        if filter != newFilter {
            cancelDetailWarmup()
            cancelLoading()
            filter = newFilter
            let cached = filters[newFilter]
            ids = cached?.ids ?? []
            outboxFilterIDs = cached?.outboxIDs ?? []
            nextCursor = cached?.cursor
            hasLoaded = cached != nil
            message = cached?.message
            retryAt = cached?.retryAt
            failedFirstPage = cached?.failedFirstPage ?? false
            touchFilter()
        }
        if client.requests.prefersCachedContent, offlineStore != nil {
            if filters[filter] == nil { renderOffline() }
            return
        }
        await refreshIfNeeded()
    }

    /// Selecting a cached filter or returning to the foreground only refreshes stale content.
    public func refreshIfNeeded() async {
        guard !Task.isCancelled, !isLoading || loadTask?.isCancelled == true else { return }
        if hasLoaded, !failedFirstPage, let cached = filters[filter],
           now().timeIntervalSince(cached.loadedAt) < cacheLifetime { return }
        await reload(invalidateDetails: false)
    }

    public func reload(invalidateDetails: Bool = true) async {
        guard !Task.isCancelled, retryAt.map({ $0 > now() }) != true else { return }
        cancelLoading()
        // The list API has no content revision: full text and translations may finish
        // without changing list fields. Refresh must invalidate every detail and
        // restart the visible reader, including reads already in flight.
        // Automatic list freshness on foreground must not restart the live reader.
        // Explicit refresh still invalidates details (including completed translations).
        if invalidateDetails && !client.requests.prefersCachedContent {
            client.detailReads.markReadsBeforeRefresh()
            invalidateArticleDetails()
        }
        await startPage(cursor: nil, syncPending: invalidateDetails)
    }

    /// Called before connection identity changes and on 401. Late reads/writes cannot refill it.
    public func clearCaches() {
        cancelLoading()
        cacheRevision = UUID()
        client.detailReads.cancelAll()
        invalidateArticleDetails()
        for task in writes.values { task.cancel() }
        outboxSync?.cancel()
        pending = [:]
        for id in Array(knownArticles.keys) { render(id: id) }
        filters = [:]
        offlineIndexArticles = []
        outboxFilterIDs = []
        searchArticleIDs.removeAll()
        ids = []; knownArticles = [:]; confirmed = [:]
        pending = [:]; writes = [:]; stateRevisions = [:]
        failedPatches = [:]; stateMessages = [:]; stateRetryAt = [:]
        invalidatedPagination = []
        nextCursor = nil; hasLoaded = false; message = nil; retryAt = nil
        failedFirstPage = false
    }

    private func invalidateArticleDetails() {
        cancelDetailWarmup()
        detailRevision = UUID()
        details = [:]
        detailUsage = [:]
        refreshedDetails = []
        detailRequests = [:]
        attemptedWarmups = []
        prefetchedAt = [:]
    }

    func cancelDetailWarmup(except id: String? = nil) {
        guard let warmup = detailWarmup, warmup.id != id else { return }
        warmup.task.cancel()
        detailWarmup = nil
    }

    /// One prediction at a time: the top row before selection, then the next row after a reader opens.
    /// Wait for foreground work to settle, and use speculative HTTP only on a local miss.
    package func scheduleDetailWarmup(after selectedID: String? = nil) {
        guard let disk = client.articleCache, client.requests.canRequest, detailWarmup == nil else { return }
        let ordered = articles
        let candidate: Article?
        if let selectedID {
            guard let index = ordered.firstIndex(where: { $0.id == selectedID }) else { return }
            candidate = ordered.dropFirst(index + 1).first
        } else {
            candidate = ordered.first
        }
        guard let id = candidate?.id, details[id] == nil, detailRequests[id] == nil,
              !attemptedWarmups.contains(id) else { return }
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.detailWarmup = nil }
            }
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard self.client.requests.canRequest, self.detailRequests.isEmpty, !self.isLoading,
                      self.details[id] == nil else { return }
                if let stored = await disk.load(id: id) {
                    guard !Task.isCancelled, self.details[id] == nil else { return }
                    self.cacheStoredDetail(stored.detail, preserveListMetadata: true)
                    return
                }
                guard !Task.isCancelled, self.client.requests.canRequest, !self.client.requests.prefersCachedContent,
                      self.detailRequests.isEmpty, self.details[id] == nil else { return }
                if self.attemptedWarmups.count == 32 { self.attemptedWarmups.removeFirst() }
                self.attemptedWarmups.append(id)
                let (detail, raw) = try await self.client.readerArticleWithRaw(id: id)
                guard !Task.isCancelled, self.detailRequests[id] == nil, self.details[id] == nil else { return }
                await self.ingestReadingPositions([detail.article])
                guard !Task.isCancelled, self.detailRequests[id] == nil, self.details[id] == nil else { return }
                self.cacheStoredDetail(detail, preserveListMetadata: true)
                if detail.translation?.status == .done {
                    self.prefetchedAt[id] = self.now()
                }
                await disk.save(raw: raw, detail: detail)
            } catch {
                // Speculation has no reader error state. RequestControl still handles 401/429.
            }
        }
        detailWarmup = (id, task)
    }

    func acceptRecentPrefetch(id: String) -> Bool {
        guard let date = prefetchedAt.removeValue(forKey: id), now().timeIntervalSince(date) < cacheLifetime else { return false }
        refreshedDetails.insert(id)
        return true
    }

    func detail(for id: String) -> ArticleDetail? { details[id] }

    /// Warm a bounded window of the visible list using only local article bodies.
    public func prewarmCachedDetails(around id: String? = nil, radius: Int = 8) async {
        guard let disk = client.articleCache, radius > 0, !Task.isCancelled else { return }
        let orderedIDs = articles.map(\.id)
        let candidates: [String]
        if let id, let center = orderedIDs.firstIndex(of: id) {
            let lower = center - min(center, radius)
            let upper = center + min(orderedIDs.count - 1 - center, radius)
            candidates = (lower...upper).sorted { abs($0 - center) < abs($1 - center) }.map { orderedIDs[$0] }
        } else {
            candidates = Array(orderedIDs.prefix(radius))
        }
        let cacheRevision = self.cacheRevision
        let detailRevision = self.detailRevision
        let filter = self.filter
        let warmUp = Task(priority: .utility) { [weak self, detailCacheLimit] in
            for id in candidates.prefix(detailCacheLimit) {
                guard let self, !Task.isCancelled, self.cacheRevision == cacheRevision,
                      self.detailRevision == detailRevision, self.filter == filter else { return }
                guard self.details[id] == nil, let stored = await disk.load(id: id) else { continue }
                guard !Task.isCancelled, self.cacheRevision == cacheRevision,
                      self.detailRevision == detailRevision, self.filter == filter else { return }
                if self.details[id] == nil { self.cacheStoredDetail(stored.detail, preserveListMetadata: true) }
            }
        }
        await withTaskCancellationHandler { await warmUp.value } onCancel: { warmUp.cancel() }
    }

    /// Details fetched from the server since launch or the last refresh; disk copies are revalidated once.
    @ObservationIgnored var refreshedDetails: Set<String> = []

    /// Show a detail restored from disk. Read and starred flags stay as the list and local edits have them.
    func cacheStoredDetail(_ stored: ArticleDetail, preserveListMetadata: Bool = false) {
        var value = stored
        if preserveListMetadata, let known = knownArticles[stored.article.id] {
            // A speculative read must not replace newer list metadata with an older disk copy.
            value.article = known
            storeDetail(value)
        } else {
            if let known = confirmed[stored.article.id] ?? offlineIndexArticles.first(where: { $0.id == stored.article.id }) {
                value.article.isRead = known.isRead
                value.article.isStarred = known.isStarred
            }
            cacheDetail(value, stateRevision: stateRevisions[stored.article.id])
        }
    }

    func cachedDetail(for id: String) -> ArticleDetail? {
        guard let detail = details[id] else { return nil }
        usage += 1
        detailUsage[id] = usage
        return detail
    }

    func cacheDetail(_ detail: ArticleDetail, stateRevision: UUID?, mergePosition: Bool = true) {
        ingest(detail.article, stateRevision: stateRevision)
        if mergePosition, detail.article.readingPosition != nil {
            Task { await self.mergeRemotePositions(from: [detail.article]) }
        }
        var value = detail
        value.article = knownArticles[detail.article.id] ?? detail.article
        storeDetail(value)
        pruneArticles()
    }

    private func storeDetail(_ value: ArticleDetail) {
        details[value.article.id] = value
        usage += 1
        detailUsage[value.article.id] = usage
        if details.count > detailCacheLimit, let oldest = detailUsage.min(by: { $0.value < $1.value })?.key {
            details[oldest] = nil
            detailUsage[oldest] = nil
            prefetchedAt[oldest] = nil
        }
    }

    private func touchFilter() {
        usage += 1
        filters[filter]?.lastUsed = usage
    }

    private func saveFilter(firstPage: Bool) {
        usage += 1
        filters[filter] = CachedFilter(ids: ids, outboxIDs: outboxFilterIDs, cursor: nextCursor,
            loadedAt: firstPage ? now() : (filters[filter]?.loadedAt ?? now()), lastUsed: usage,
            message: message, retryAt: retryAt, failedFirstPage: failedFirstPage)
        if filters.count > filterCacheLimit, let oldest = filters.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            filters[oldest] = nil
            invalidatedPagination.remove(oldest)
        }
        pruneArticles()
    }

    private func pruneArticles() {
        var retained = Set(filters.values.flatMap(\.ids) + ids + Array(details.keys) + Array(writes.keys))
        retained.formUnion(offlineIndexArticles.map(\.id))
        retained.formUnion(searchArticleIDs)
        retained.formUnion(outboxFilterIDs)
        for cached in filters.values { retained.formUnion(cached.outboxIDs) }
        for (id, operations) in pending where !operations.isEmpty { retained.insert(id) }
        knownArticles = knownArticles.filter { retained.contains($0.key) }
        confirmed = confirmed.filter { retained.contains($0.key) }
        stateRevisions = stateRevisions.filter { retained.contains($0.key) }
        failedPatches = failedPatches.filter { retained.contains($0.key) }
        stateMessages = stateMessages.filter { retained.contains($0.key) }
        stateRetryAt = stateRetryAt.filter { retained.contains($0.key) }
    }

    public func cancelLoading() {
        if isRefreshing { nextCursor = filters[filter]?.cursor }
        revision = UUID()
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        isRefreshing = false
    }

    public func loadMore() async {
        guard !isLoading else { return }
        if invalidatedPagination.contains(filter) { await reload(invalidateDetails: false); return }
        guard !failedFirstPage else { return }
        guard let nextCursor else { return }
        await startPage(cursor: nextCursor)
    }

    /// Starts the next page as the visible list approaches its end. Repeated row appearances
    /// for the same boundary are coalesced while that request is in flight.
    public func loadMoreIfNeeded(currentID: String, threshold: Int = 15) async {
        guard threshold > 0, hasMore, message == nil, !isLoading, nextCursor != nil else { return }
        let visibleIDs = outboxFilterIDs.isEmpty ? ids : articles.map(\.id)
        guard let index = visibleIDs.firstIndex(of: currentID), visibleIDs.count - index <= threshold else { return }
        await loadMore()
    }

    public func retryLoading() async {
        if !failedFirstPage, nextCursor != nil { await loadMore() } else { await reload(invalidateDetails: false) }
    }

    private func startPage(cursor: String?, syncPending: Bool = false) async {
        guard !Task.isCancelled, !isLoading, retryAt.map({ $0 > now() }) != true else { return }
        if !client.requests.isOnline && offlineStore != nil {
            if filters[filter] == nil { renderOffline() }
            return
        }
        let currentRevision = revision
        let currentFilter = filter
        let previousCursor = nextCursor
        isLoading = true
        isRefreshing = cursor == nil && hasLoaded
        if cursor == nil { nextCursor = nil }
        let task = Task { [weak self] in
            guard let self else { return }
            var pageCursor = cursor
            var restorePreviousCursor = cursor == nil
            defer {
                if self.revision == currentRevision {
                    if restorePreviousCursor { self.nextCursor = previousCursor }
                    self.isLoading = false; self.isRefreshing = false; self.loadTask = nil
                }
            }
            do {
                if syncPending && self.pendingMutationCount > 0 { await self.waitForPendingMutationSync() }
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                let stateSnapshot = self.stateRevisions
                let pendingIDs = self.pendingFilterIDs
                let page: Page<Article>
                do {
                    page = try await self.client.articles(filter: currentFilter, cursor: pageCursor)
                } catch let error as APIError where pageCursor != nil && error.status == 400 && error.code == "invalid_cursor" {
                    guard self.revision == currentRevision, !Task.isCancelled else { return }
                    pageCursor = nil
                    self.invalidatedPagination.insert(currentFilter)
                    self.failedFirstPage = true
                    page = try await self.client.articles(filter: currentFilter)
                }
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                await self.mergeRemotePositions(from: page.items)
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                restorePreviousCursor = false
                for item in page.items { self.ingest(item, stateRevision: stateSnapshot[item.id]) }
                let existing = pageCursor == nil ? [] : self.ids
                if pageCursor == nil { self.outboxFilterIDs = [] }
                if currentFilter.unreadOnly || currentFilter.scope == .starred {
                    // Keep projecting affected rows if the write settles during or after the read.
                    let affected = pendingIDs.union(self.pendingFilterIDs)
                    self.outboxFilterIDs.formUnion(affected.filter { self.knownArticles[$0] != nil })
                }
                var seen = Set(existing)
                self.ids = Array((existing + page.items.map(\.id).filter { seen.insert($0).inserted }).prefix(self.articleLimit))
                self.nextCursor = self.ids.count < self.articleLimit ? page.nextCursor : nil
                if pageCursor == nil { self.invalidatedPagination.remove(currentFilter) }
                self.hasLoaded = true
                self.retryAt = nil
                self.message = nil
                self.failedFirstPage = false
                if let next = page.nextCursor, next == pageCursor {
                    self.nextCursor = nil
                    self.message = "服务端返回了重复游标，请重新加载文章。"
                    self.failedFirstPage = true
                }
                self.saveFilter(firstPage: pageCursor == nil)
            } catch {
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                let unavailable = (error as? APIError)?.isUnavailable == true
                if unavailable, self.filters[currentFilter] == nil {
                    self.renderOffline()
                    restorePreviousCursor = false
                    return
                }
                // Keep the cursor and stale flag for recovery without creating a retry banner.
                let description = unavailable ? nil : self.describe(error)
                self.retryAt = Self.retryDate(error)
                self.message = description
                self.failedFirstPage = pageCursor == nil
                if self.filters[currentFilter] != nil {
                    self.filters[currentFilter]?.message = description
                    self.filters[currentFilter]?.retryAt = self.retryAt
                    self.filters[currentFilter]?.failedFirstPage = self.failedFirstPage
                }
            }
        }
        loadTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func retainSearchArticles(_ articles: [Article], appending: Bool, stateSnapshot: [String: UUID]) {
        searchArticleIDs.formUnion(articles.map(\.id))
        for article in articles {
            ingest(article, stateRevision: stateSnapshot[article.id])
        }
    }

    func releaseSearchArticles(_ ids: Set<String>? = nil) {
        if let ids { searchArticleIDs.subtract(ids) } else { searchArticleIDs.removeAll() }
        pruneArticles()
    }

    func cachedSearchDetails() -> [String: ArticleDetail] { details }

    func stateRevision(for id: String) -> UUID? { stateRevisions[id] }

    /// A list/detail read started before a write must not overwrite that write's state.
    func ingest(_ article: Article, stateRevision: UUID?) {
        var value = article
        if stateRevisions[article.id] != stateRevision || pending[article.id]?.isEmpty == false,
           let previous = confirmed[article.id] {
            value.isRead = previous.isRead
            value.isStarred = previous.isStarred
        }
        confirmed[article.id] = value
        render(id: article.id, adjustCount: false)
        if pendingOutbox[article.id] == nil,
           let index = offlineIndexArticles.firstIndex(where: { $0.id == article.id }) {
            offlineIndexArticles[index] = value
        }
    }

    @discardableResult
    public func setRead(id: String, isRead: Bool) async -> Bool {
        await mutate(id: id, patch: ArticleStatePatch(isRead: isRead))
    }

    @discardableResult
    public func setStarred(id: String, isStarred: Bool) async -> Bool {
        await mutate(id: id, patch: ArticleStatePatch(isStarred: isStarred))
    }

    @discardableResult
    public func retryState(id: String) async -> Bool {
        guard let patch = failedPatches[id] else { return true }
        return await mutate(id: id, patch: patch)
    }

    private func mutate(id: String, patch: ArticleStatePatch) async -> Bool {
        guard knownArticles[id] != nil, stateRetryAt[id].map({ $0 > Date() }) != true else { return false }
        let cacheRevision = self.cacheRevision
        let operation = Mutation(patch: patch)
        pending[id, default: []].append(operation)
        stateRevisions[id] = UUID()
        stateMessages[id] = nil
        render(id: id)
        let previous = writes[id]
        let task = Task { [self] in
            _ = await previous?.value
            _ = await outboxSync?.value
            guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
            var succeeded = false
            do {
                if let retry = stateRetryAt[id], retry > Date() {
                    throw APIError.rateLimited(retryAfter: retry.timeIntervalSinceNow, nil)
                }
                if offlineStore != nil, client.requests.prefersCachedContent, client.requests.isAuthorized {
                    throw APIError.offline
                }
                let queued = pendingOutbox[id]
                let outgoing = ArticleStatePatch(isRead: patch.isRead ?? queued?.isRead,
                                                 isStarred: patch.isStarred ?? queued?.isStarred)
                let state = try await client.updateArticleState(id: id, patch: outgoing)
                guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                if confirmed[id]?.isRead != state.isRead { invalidateReadOrderPagination() }
                confirmed[id]?.isRead = state.isRead
                confirmed[id]?.isStarred = state.isStarred
                failedPatches[id] = nil
                stateMessages[id] = nil
                stateRetryAt[id] = nil
                if let offlineStore {
                    if let queued {
                        let outbox = await offlineStore.finishMutation(queued, state: state)
                        guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                        replacePendingOutbox(with: outbox)
                    } else {
                        await offlineStore.updateCachedArticleState(id: id, isRead: state.isRead, isStarred: state.isStarred)
                        guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                    }
                }
                updateOfflineIndexState(id: id)
                succeeded = true
            } catch {
                guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                if let offlineStore, Self.shouldQueue(error) {
                    let outbox = await offlineStore.enqueueMutation(articleId: id, patch: patch, now: now())
                    guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                    replacePendingOutbox(with: outbox)
                    updateOfflineIndexState(id: id)
                    pending[id]?.removeAll { $0.id == operation.id }
                    stateRevisions[id] = UUID()
                    render(id: id)
                    if pending[id]?.isEmpty != false { writes[id] = nil; pending[id] = nil }
                    // Project the queued edit onto the current rows, including pages
                    // that are newer than the last disk index.
                    outboxFilterIDs.formUnion(pendingFilterIDs)
                    failedPatches[id] = nil
                    stateRetryAt[id] = nil
                    return true
                }
                let description = describe(error)
                guard self.cacheRevision == cacheRevision else { return false }
                failedPatches[id] = patch
                stateMessages[id] = description
                stateRetryAt[id] = Self.retryDate(error)
                pending[id]?.removeAll { $0.id == operation.id }
                render(id: id)
                // A lost response may follow a committed write. Reconcile before the next queued write.
                if Self.needsReconciliation(error) {
                    do {
                        let detail = try await client.reconcileArticle(id: id)
                        guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                        if confirmed[id]?.isRead != detail.article.isRead { invalidateReadOrderPagination() }
                        confirmed[id] = detail.article
                    } catch {
                        guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                        let description = describe(error)
                        guard self.cacheRevision == cacheRevision else { return false }
                        stateMessages[id] = (stateMessages[id] ?? "") + "\n状态核对失败：" + description
                    }
                }
            }
            pending[id]?.removeAll { $0.id == operation.id }
            stateRevisions[id] = UUID()
            render(id: id)
            if pending[id]?.isEmpty != false { writes[id] = nil; pending[id] = nil }
            pruneArticles()
            return succeeded
        }
        writes[id] = task
        return await task.value
    }

    private func updateOfflineIndexState(id: String, serverState: ArticleState? = nil) {
        guard let index = offlineIndexArticles.firstIndex(where: { $0.id == id }) else { return }
        if let serverState {
            offlineIndexArticles[index].isRead = serverState.isRead
            offlineIndexArticles[index].isStarred = serverState.isStarred
        } else if let value = confirmed[id] {
            offlineIndexArticles[index].isRead = value.isRead
            offlineIndexArticles[index].isStarred = value.isStarred
        }
        pendingOutbox[id]?.apply(to: &offlineIndexArticles[index])
    }

    public func recordReadingPosition(_ position: ReadingPosition, for id: String) {
        positionUploads[id]?.cancel()
        positionUploads[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.uploadReadingPosition(position, for: id)
        }
    }

    /// Persist the upload before attempting the network request so termination can safely
    /// hand off to the durable outbox when the request outlives the application.
    public func recordReadingPositionImmediately(_ position: ReadingPosition, for id: String) async {
        positionUploads[id]?.cancel()
        if let offlineStore {
            _ = await offlineStore.enqueueReadingPosition(articleId: id, position: position)
        }
        await uploadReadingPosition(position, for: id)
    }

    private func uploadReadingPosition(_ position: ReadingPosition, for id: String) async {
        defer { positionUploads[id] = nil }
        let pending = PendingReadingPosition(articleId: id, position: position)
        guard client.requests.canRequest, !client.requests.prefersCachedContent || offlineStore == nil else {
            if let offlineStore { _ = await offlineStore.enqueueReadingPosition(articleId: id, position: position) }
            return
        }
        do {
            let winner = try await client.updateReadingPosition(id: id, position: position)
            if let offlineStore { _ = await offlineStore.removeReadingPosition(articleId: id, matching: pending) }
            if winner.savedAt > position.savedAt { await positions?.mergeRemote(winner, for: id) }
        } catch {
            let status = (error as? APIError)?.status
            if status == 404 || status == 405 {
                if let offlineStore { _ = await offlineStore.removeReadingPosition(articleId: id, matching: pending) }
            } else if status != 401 {
                if let offlineStore { _ = await offlineStore.enqueueReadingPosition(articleId: id, position: position) }
            }
        }
    }

    public func syncPendingReadingPositions() async {
        guard let offlineStore, client.requests.canRequest, !Task.isCancelled else { return }
        for pending in await offlineStore.loadPositionOutbox() {
            guard client.requests.canRequest, !Task.isCancelled else { return }
            do {
                let winner = try await client.updateReadingPosition(id: pending.articleId, position: pending.position)
                _ = await offlineStore.removeReadingPosition(articleId: pending.articleId, matching: pending)
                if winner.savedAt > pending.position.savedAt { await positions?.mergeRemote(winner, for: pending.articleId) }
            } catch {
                let status = (error as? APIError)?.status
                if status == 404 || status == 405 {
                    _ = await offlineStore.removeReadingPosition(articleId: pending.articleId, matching: pending)
                    continue
                }
                return
            }
        }
    }

    @discardableResult
    public func syncPendingMutations() async -> Int {
        if let outboxSync { return await outboxSync.value }
        guard let task = startPendingMutationSync() else { return pendingMutationCount }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Give prompt replay priority over visible reads. Once the budget elapses,
    /// leave the shared writer running and preserve its pending state overlay.
    func waitForPendingMutationSync() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        guard let replay = startPendingMutationSync() else { return }
        await waitForReplay(until: deadline)
        // Foreground can arrive while a replay canceled on suspension is unwinding.
        if replay.isCancelled, ContinuousClock.now < deadline, startPendingMutationSync() != nil {
            await waitForReplay(until: deadline)
        }
    }

    private func waitForReplay(until deadline: ContinuousClock.Instant) async {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        outboxWaiters[id] = continuation
        defer { outboxWaiters.removeValue(forKey: id)?.finish() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in stream {} }
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous) }
            await group.next()
            group.cancelAll()
        }
    }

    func cancelPendingMutationSync() { outboxSync?.cancel() }

    private func startPendingMutationSync() -> Task<Int, Never>? {
        guard let offlineStore, client.requests.canRequest, !Task.isCancelled else { return nil }
        if let outboxSync { return outboxSync }
        isSyncingPendingMutations = true
        let task = Task { [self] in
            defer {
                outboxSync = nil
                isSyncingPendingMutations = false
                for waiter in outboxWaiters.values { waiter.finish() }
                outboxWaiters.removeAll()
            }
            return await replayOutbox(from: offlineStore)
        }
        outboxSync = task
        return task
    }

    private func replayOutbox(from offlineStore: OfflineStore) async -> Int {
        let revision = cacheRevision
        let outbox = await offlineStore.loadOutbox()
        guard cacheRevision == revision, !Task.isCancelled else { return pendingMutationCount }
        replacePendingOutbox(with: outbox)
        for mutation in outbox.sorted(by: { ($0.updatedAt, $0.articleId) < ($1.updatedAt, $1.articleId) }) {
            guard client.requests.canRequest, !Task.isCancelled else { break }
            let id = mutation.articleId
            guard pendingOutbox[id] == mutation, writes[id] == nil else { continue }
            do {
                let state = try await client.updateArticleState(id: id, patch: ArticleStatePatch(isRead: mutation.isRead, isStarred: mutation.isStarred))
                guard cacheRevision == revision, !Task.isCancelled else { break }
                let remaining = await offlineStore.finishMutation(mutation, state: state)
                guard cacheRevision == revision else { break }
                replacePendingOutbox(with: remaining)
                confirmed[id]?.isRead = state.isRead
                confirmed[id]?.isStarred = state.isStarred
                stateRevisions[id] = UUID()
                updateOfflineIndexState(id: id, serverState: state)
                render(id: id)
            } catch {
                // RequestControl can already have cleared our caches on this 401.
                guard cacheRevision == revision, !Task.isCancelled else { break }
                let status = (error as? APIError)?.status
                if status == 401 { _ = describe(error); break }
                guard status == 404 else { break }
                let remaining = await offlineStore.removeMutation(articleId: id, matching: mutation)
                guard cacheRevision == revision, !Task.isCancelled else { break }
                replacePendingOutbox(with: remaining)
                updateOfflineIndexState(id: id)
                render(id: id)
            }
        }
        return pendingMutationCount
    }

    private static func shouldQueue(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return api.isTransient && api.status != 401 && api.status != 403 && api.status != 404
    }

    private func render(id: String, adjustCount: Bool = true) {
        guard var value = confirmed[id] else { return }
        pendingOutbox[id]?.apply(to: &value)
        for operation in pending[id] ?? [] {
            if let read = operation.patch.isRead { value.isRead = read }
            if let starred = operation.patch.isStarred { value.isStarred = starred }
        }
        if adjustCount, let previous = knownArticles[id], previous.isRead != value.isRead,
           let subscriptionId = value.subscriptionId {
            readChanged(subscriptionId, value.isRead ? -1 : 1)
        }
        knownArticles[id] = value
        details[id]?.article = value
    }

    /// Only unread-filtered pagination changes membership when read state changes.
    private func invalidateReadOrderPagination() {
        for key in Array(filters.keys) where key.unreadOnly && filters[key]?.cursor != nil {
            invalidatedPagination.insert(key)
            filters[key]?.cursor = nil
            filters[key]?.loadedAt = .distantPast
        }
        if filter.unreadOnly && (nextCursor != nil || invalidatedPagination.contains(filter)) {
            invalidatedPagination.insert(filter)
            cancelLoading()
            nextCursor = nil
        }
    }

    func describe(_ error: Error) -> String {
        if (error as? APIError)?.status == 401 { clearCaches() }
        let routed = errorMessage(error)
        if (error as? APIError)?.status == 401 { message = routed }
        if (error as? APIError)?.status == 404 { return "文章不存在或已无权访问" }
        return routed
    }

    static func retryDate(_ error: Error) -> Date? {
        if case APIError.rateLimited(let seconds, _) = error, let seconds {
            return Date().addingTimeInterval(seconds)
        }
        return nil
    }

    private static func needsReconciliation(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        if api.isTransient { return true }
        switch api {
        case .cancelled, .decoding: return true
        default: return false
        }
    }
}
