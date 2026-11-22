import Foundation
import Observation

@MainActor
@Observable
public final class ArticlesModel {
    public private(set) var filter = ArticleFilter()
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
    private var details: [String: ArticleDetail] = [:]
    @ObservationIgnored private var offlineIndexArticles: [Article] = []
    @ObservationIgnored private let offlineStore: OfflineStore?

    // Filter entries reference one shared article store, so writes and rollbacks update every view.
    private struct CachedFilter {
        var ids: [String]
        var cursor: String?
        var loadedAt: Date
        var lastUsed: UInt64
        var message: String?
        var retryAt: Date?
        var failedFirstPage = false
    }
    @ObservationIgnored private var filters: [ArticleFilter: CachedFilter] = [:]
    @ObservationIgnored private var detailUsage: [String: UInt64] = [:]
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
    @ObservationIgnored private var confirmed: [String: Article] = [:]
    @ObservationIgnored private var stateRevisions: [String: UUID] = [:]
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
                articleLimit: Int = 500, detailCacheLimit: Int = 50,
                now: @escaping () -> Date = Date.init, offlineStore: OfflineStore? = nil,
                message: @escaping (Error) -> String = { $0.localizedDescription }) {
        self.client = client
        self.cacheLifetime = cacheLifetime
        self.filterCacheLimit = max(1, filterCacheLimit)
        self.articleLimit = max(1, articleLimit)
        self.detailCacheLimit = max(1, detailCacheLimit)
        self.now = now
        self.offlineStore = offlineStore
        self.library = library
        errorMessage = message
        readChanged = { [weak library] id, delta in library?.adjustUnreadCount(subscriptionId: id, by: delta) }
        connection?.registerArticles(self)
    }

    public var articles: [Article] { ids.compactMap { knownArticles[$0] }.sorted(by: Article.readingOrder) }
    public var hasMore: Bool { nextCursor != nil || invalidatedPagination.contains(filter) }
    public var emptyMessage: String {
        filter.unreadOnly ? "暂无未读文章" : (filter.scope == .starred ? "暂无收藏文章" : "暂无文章")
    }

    public func hydrateFromOfflineStore() async {
        guard let offlineStore, let index = await offlineStore.loadArticleIndex() else { return }
        offlineIndexArticles = index.articles
        for mutation in await offlineStore.loadOutbox() { apply(mutation, to: &offlineIndexArticles) }
        pendingMutationCount = (await offlineStore.loadOutbox()).count
        onPendingMutationsChanged?(pendingMutationCount)
        for article in offlineIndexArticles { knownArticles[article.id] = article; confirmed[article.id] = article }
        if ids.isEmpty && !hasLoaded { renderOffline() }
    }

    public func ingestOfflineIndex(_ articles: [Article]) {
        offlineIndexArticles = articles
        for article in articles { knownArticles[article.id] = article; confirmed[article.id] = article }
        renderOffline()
    }

    private func apply(_ mutation: PendingArticleStateMutation, to articles: inout [Article]) {
        guard let i = articles.firstIndex(where: { $0.id == mutation.articleId }) else { return }
        if let value = mutation.isRead { articles[i].isRead = value }
        if let value = mutation.isStarred { articles[i].isStarred = value }
    }

    private func renderOffline() {
        var values = offlineIndexArticles
        if filter.unreadOnly { values = values.filter { !$0.isRead } }
        switch filter.scope {
        case .all: break
        case .starred: values = values.filter(\.isStarred)
        case .subscription(let id): values = values.filter { $0.subscriptionId == id }
        case .group(let id):
            let ids = Set((library?.subscriptions(in: id, includingDescendants: true) ?? []).map(\.id))
            values = values.filter { $0.subscriptionId.map(ids.contains) == true }
        }
        values.sort(by: Article.readingOrder)
        ids = values.map(\.id); nextCursor = nil; hasLoaded = true; message = nil; failedFirstPage = false
    }

    public func setFilter(_ newFilter: ArticleFilter) async {
        if filter != newFilter {
            cancelLoading()
            filter = newFilter
            let cached = filters[newFilter]
            ids = cached?.ids ?? []
            nextCursor = cached?.cursor
            hasLoaded = cached != nil
            message = cached?.message
            retryAt = cached?.retryAt
            failedFirstPage = cached?.failedFirstPage ?? false
            touchFilter()
        }
        await refreshIfNeeded()
    }

    /// Selecting a cached filter or returning to the foreground only refreshes stale content.
    public func refreshIfNeeded() async {
        guard !isLoading else { return }
        if hasLoaded, let cached = filters[filter], now().timeIntervalSince(cached.loadedAt) < cacheLifetime { return }
        await reload(invalidateDetails: false)
    }

    public func reload(invalidateDetails: Bool = true) async {
        guard retryAt.map({ $0 > now() }) != true else { return }
        cancelLoading()
        // The list API has no content revision: full text and translations may finish
        // without changing list fields. Refresh must invalidate every detail and
        // restart the visible reader, including reads already in flight.
        // Automatic list freshness on foreground must not restart the live reader.
        // Explicit refresh still invalidates details (including completed translations).
        if invalidateDetails {
            detailRevision = UUID()
            details = [:]
            detailUsage = [:]
            refreshedDetails = []
        }
        nextCursor = nil
        await startPage(cursor: nil)
    }

    /// Called before connection identity changes and on 401. Late reads/writes cannot refill it.
    public func clearCaches() {
        cancelLoading()
        cacheRevision = UUID()
        detailRevision = UUID()
        for task in writes.values { task.cancel() }
        pending = [:]
        for id in Array(knownArticles.keys) { render(id: id) }
        filters = [:]; details = [:]; detailUsage = [:]; refreshedDetails = []
        ids = []; knownArticles = [:]; confirmed = [:]
        pending = [:]; writes = [:]; stateRevisions = [:]
        failedPatches = [:]; stateMessages = [:]; stateRetryAt = [:]
        invalidatedPagination = []
        nextCursor = nil; hasLoaded = false; message = nil; retryAt = nil
        failedFirstPage = false
    }

    func detail(for id: String) -> ArticleDetail? { details[id] }

    /// Details fetched from the server since launch or the last refresh; disk copies are revalidated once.
    @ObservationIgnored var refreshedDetails: Set<String> = []

    /// Show a detail restored from disk. Read and starred flags stay as the list and local edits have them.
    func cacheStoredDetail(_ stored: ArticleDetail) {
        var value = stored
        if let known = knownArticles[stored.article.id] {
            value.article.isRead = known.isRead
            value.article.isStarred = known.isStarred
        }
        cacheDetail(value, stateRevision: stateRevisions[stored.article.id])
    }

    func cachedDetail(for id: String) -> ArticleDetail? {
        guard let detail = details[id] else { return nil }
        usage += 1
        detailUsage[id] = usage
        return detail
    }

    func cacheDetail(_ detail: ArticleDetail, stateRevision: UUID?) {
        ingest(detail.article, stateRevision: stateRevision)
        var value = detail
        value.article = knownArticles[detail.article.id] ?? detail.article
        details[value.article.id] = value
        usage += 1
        detailUsage[value.article.id] = usage
        if details.count > detailCacheLimit, let oldest = detailUsage.min(by: { $0.value < $1.value })?.key {
            details[oldest] = nil
            detailUsage[oldest] = nil
        }
        pruneArticles()
    }

    private func touchFilter() {
        usage += 1
        filters[filter]?.lastUsed = usage
    }

    private func saveFilter(firstPage: Bool) {
        usage += 1
        filters[filter] = CachedFilter(ids: ids, cursor: nextCursor,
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
        if invalidatedPagination.contains(filter) { await reload(); return }
        guard let nextCursor else { return }
        await startPage(cursor: nextCursor)
    }

    public func retryLoading() async {
        if !failedFirstPage, nextCursor != nil { await loadMore() } else { await reload() }
    }

    private func startPage(cursor: String?) async {
        guard !isLoading, retryAt.map({ $0 > now() }) != true else { return }
        if !client.requests.isOnline && offlineStore != nil { renderOffline(); return }
        let currentRevision = revision
        let currentFilter = filter
        let stateSnapshot = stateRevisions
        isLoading = true
        isRefreshing = cursor == nil && hasLoaded
        message = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.revision == currentRevision {
                    if Task.isCancelled { self.nextCursor = self.filters[currentFilter]?.cursor }
                    self.isLoading = false; self.isRefreshing = false; self.loadTask = nil
                }
            }
            do {
                let page = try await self.client.articles(filter: currentFilter, cursor: cursor)
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                for item in page.items { self.ingest(item, stateRevision: stateSnapshot[item.id]) }
                let existing = cursor == nil ? [] : self.ids
                var seen = Set(existing)
                self.ids = Array((existing + page.items.map(\.id).filter { seen.insert($0).inserted }).prefix(self.articleLimit))
                self.nextCursor = self.ids.count < self.articleLimit ? page.nextCursor : nil
                if cursor == nil { self.invalidatedPagination.remove(currentFilter) }
                self.hasLoaded = true
                self.retryAt = nil
                self.failedFirstPage = false
                if let next = page.nextCursor, next == cursor {
                    self.nextCursor = nil
                    self.message = "服务端返回了重复游标，请重新加载文章。"
                    self.failedFirstPage = true
                }
                self.saveFilter(firstPage: cursor == nil)
            } catch {
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                if let api = error as? APIError, api.status == 400, api.code == "invalid_cursor", cursor != nil {
                    self.isLoading = false
                    self.loadTask = nil
                    await self.reload()
                    return
                }
                if let api = error as? APIError, api == .offline, self.offlineStore != nil { self.renderOffline(); return }
                let description = self.describe(error)
                self.retryAt = Self.retryDate(error)
                self.message = description
                self.failedFirstPage = cursor == nil
                if cursor == nil { self.nextCursor = self.filters[currentFilter]?.cursor }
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

    func stateRevision(for id: String) -> UUID? { stateRevisions[id] }

    /// A list/detail read started before a write must not overwrite that write's state.
    func ingest(_ article: Article, stateRevision: UUID?) {
        var value = article
        if let local = offlineIndexArticles.first(where: { $0.id == article.id }) {
            value.isRead = local.isRead
            value.isStarred = local.isStarred
        }
        if stateRevisions[article.id] != stateRevision || pending[article.id]?.isEmpty == false,
           let previous = confirmed[article.id] {
            value.isRead = previous.isRead
            value.isStarred = previous.isStarred
        }
        confirmed[article.id] = value
        render(id: article.id, adjustCount: false)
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
        if let offlineStore, !client.requests.isOnline {
            await offlineStore.enqueueMutation(articleId: id, patch: patch, now: now())
            apply(patch, to: id)
            pendingMutationCount = await offlineStore.loadOutbox().count
            onPendingMutationsChanged?(pendingMutationCount)
            return true
        }
        let operation = Mutation(patch: patch)
        pending[id, default: []].append(operation)
        stateRevisions[id] = UUID()
        stateMessages[id] = nil
        render(id: id)
        let previous = writes[id]
        let cacheRevision = self.cacheRevision
        let task = Task { [self] in
            _ = await previous?.value
            guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
            var succeeded = false
            do {
                if let retry = stateRetryAt[id], retry > Date() {
                    throw APIError.rateLimited(retryAfter: retry.timeIntervalSinceNow, nil)
                }
                let state = try await client.updateArticleState(id: id, patch: patch)
                guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                if confirmed[id]?.isRead != state.isRead { invalidateReadOrderPagination() }
                confirmed[id]?.isRead = state.isRead
                confirmed[id]?.isStarred = state.isStarred
                failedPatches[id] = nil
                stateMessages[id] = nil
                stateRetryAt[id] = nil
                if let offlineStore { await offlineStore.removeMutation(articleId: id); pendingMutationCount = await offlineStore.loadOutbox().count; onPendingMutationsChanged?(pendingMutationCount) }
                succeeded = true
            } catch {
                guard self.cacheRevision == cacheRevision, !Task.isCancelled else { return false }
                let description = describe(error)
                if let offlineStore, Self.shouldQueue(error) {
                    await offlineStore.enqueueMutation(articleId: id, patch: patch, now: now())
                    self.apply(patch, to: id)
                    self.pendingMutationCount = await offlineStore.loadOutbox().count
                    self.onPendingMutationsChanged?(self.pendingMutationCount)
                    self.pending[id]?.removeAll { $0.id == operation.id }
                    self.writes[id] = nil
                    return true
                }
                guard self.cacheRevision == cacheRevision else { return false }
                failedPatches[id] = patch
                stateMessages[id] = description
                stateRetryAt[id] = Self.retryDate(error)
                pending[id]?.removeAll { $0.id == operation.id }
                render(id: id)
                // A lost response may follow a committed write. Reconcile before the next queued write.
                if Self.needsReconciliation(error) {
                    do {
                        let detail = try await client.article(id: id)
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

    private func apply(_ patch: ArticleStatePatch, to id: String) {
        if let isRead = patch.isRead { confirmed[id]?.isRead = isRead }
        if let isStarred = patch.isStarred { confirmed[id]?.isStarred = isStarred }
        render(id: id)
        if let i = offlineIndexArticles.firstIndex(where: { $0.id == id }) {
            if let isRead = patch.isRead { offlineIndexArticles[i].isRead = isRead }
            if let isStarred = patch.isStarred { offlineIndexArticles[i].isStarred = isStarred }
        }
        if let offlineStore {
            Task { await offlineStore.updateCachedArticleState(id: id, isRead: patch.isRead, isStarred: patch.isStarred) }
        }
    }

    @discardableResult
    public func syncPendingMutations() async -> Int {
        guard let offlineStore, client.requests.canRequest, !isSyncingPendingMutations else { return pendingMutationCount }
        isSyncingPendingMutations = true
        defer { isSyncingPendingMutations = false }
        for mutation in await offlineStore.loadOutbox().sorted(by: { $0.updatedAt < $1.updatedAt }) {
            do {
                let state = try await client.updateArticleState(id: mutation.articleId, patch: ArticleStatePatch(isRead: mutation.isRead, isStarred: mutation.isStarred))
                await offlineStore.removeMutation(articleId: mutation.articleId)
                confirmed[mutation.articleId]?.isRead = state.isRead; confirmed[mutation.articleId]?.isStarred = state.isStarred
                render(id: mutation.articleId)
            } catch let error as APIError {
                if error.status == 404 { await offlineStore.removeMutation(articleId: mutation.articleId); continue }
                if error.status == 401 || error.isTransient || error.status == 429 { break }
                break
            } catch { break }
        }
        pendingMutationCount = await offlineStore.loadOutbox().count
        onPendingMutationsChanged?(pendingMutationCount)
        return pendingMutationCount
    }

    private static func shouldQueue(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return api.isTransient && api.status != 401 && api.status != 403 && api.status != 404
    }

    private func render(id: String, adjustCount: Bool = true) {
        guard var value = confirmed[id] else { return }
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

    /// A read-state write changes the server's sort key. Restart pagination rather
    /// than continuing an old boundary that could skip newly moved rows.
    private func invalidateReadOrderPagination() {
        for key in Array(filters.keys) where filters[key]?.cursor != nil {
            invalidatedPagination.insert(key)
            filters[key]?.cursor = nil
            filters[key]?.loadedAt = .distantPast
        }
        if nextCursor != nil || invalidatedPagination.contains(filter) {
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
