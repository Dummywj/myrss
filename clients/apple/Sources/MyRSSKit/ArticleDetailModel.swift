import Foundation
import Observation

@MainActor
@Observable
public final class ArticleDetailModel {
    public let id: String
    public var detail: ArticleDetail? { articles.detail(for: id) }
    public private(set) var isLoading = false
    public private(set) var message: String?
    public private(set) var isMissingOffline = false

    public let articles: ArticlesModel
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var retryAt: Date?

    public init(id: String, articles: ArticlesModel) {
        self.id = id
        self.articles = articles
    }

    public var article: Article? { articles.knownArticles[id] ?? detail?.article }
    public var stateMessage: String? { articles.stateMessages[id] }

    private func showOfflinePlaceholder() {
        isMissingOffline = true
        message = "这篇文章还未缓存，联网后可查看。"
    }

    public func load() async {
        guard !Task.isCancelled, !isLoading || task?.isCancelled == true else { return }
        if retryAt.map({ $0 > Date() }) == true {
            if detail == nil && message == nil {
                message = APIError.rateLimited(retryAfter: retryAt?.timeIntervalSinceNow, nil).localizedDescription
            }
            return
        }
        cancelLoading()
        isMissingOffline = false
        message = nil
        guard articles.client.requests.isAuthorized else {
            message = APIError.unauthorized(nil).localizedDescription
            return
        }
        let showingMemory = articles.cachedDetail(for: id) != nil
        articles.cancelDetailWarmup(except: id)
        if showingMemory && (articles.client.articleCache == nil || articles.client.requests.prefersCachedContent ||
                             articles.refreshedDetails.contains(id) || articles.acceptRecentPrefetch(id: id)) { return }
        let currentRevision = revision
        let cacheRevision = articles.cacheRevision
        let detailRevision = articles.detailRevision
        let stateRevision = articles.stateRevision(for: id)
        articles.detailRequests[id] = currentRevision
        func current(_ model: ArticleDetailModel) -> Bool {
            model.revision == currentRevision && model.articles.cacheRevision == cacheRevision
                && model.articles.detailRevision == detailRevision && !Task.isCancelled
                && model.articles.detailRequests[model.id] == currentRevision
        }
        isLoading = true
        message = nil
        let request = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.articles.detailRequests[self.id] == currentRevision { self.articles.detailRequests[self.id] = nil }
                if self.revision == currentRevision { self.isLoading = false; self.task = nil }
            }
            guard current(self) else { return }
            // A stored copy opens at once; the server is asked again only when its revision may differ.
            var showingStored = showingMemory
            if !showingMemory, let disk = self.articles.client.articleCache, let stored = await disk.load(id: self.id) {
                guard current(self) else { return }
                self.articles.cacheStoredDetail(stored.detail)
                showingStored = true
                if self.articles.client.requests.prefersCachedContent { return }
                let refreshed = self.articles.refreshedDetails.contains(self.id)
                if !ArticleDiskCache.needsRefresh(cached: stored, serverRevision: nil, refreshedThisSession: refreshed) { return }
            }
            guard current(self) else { return }
            if self.articles.client.requests.prefersCachedContent {
                self.showOfflinePlaceholder()
                return
            }
            do {
                let (loaded, raw) = try await self.articles.client.readerArticleWithRaw(id: self.id)
                guard current(self) else { return }
                await self.articles.ingestReadingPositions([loaded.article])
                guard current(self) else { return }
                self.articles.refreshedDetails.insert(self.id)
                self.articles.cacheDetail(loaded, stateRevision: stateRevision, mergePosition: false)
                self.retryAt = nil
                // Publish before the disk actor updates the offline cache and its LRU index.
                if let disk = self.articles.client.articleCache { await disk.save(raw: raw, detail: loaded) }
            } catch {
                guard current(self) else { return }
                self.retryAt = ArticlesModel.retryDate(error)
                // A failed background refresh must not cover the body the reader is already looking at.
                guard !showingStored else { return }
                if (error as? APIError)?.isUnavailable == true {
                    // The reader's own deadline may fire before the shared GET fails.
                    let requests = self.articles.client.requests
                    if !requests.prefersCachedContent { requests.serviceUnavailable() }
                    self.showOfflinePlaceholder()
                } else {
                    self.message = self.articles.describe(error)
                }
            }
        }
        task = request
        await withTaskCancellationHandler { await request.value } onCancel: { request.cancel() }
    }

    public func cancelLoading() {
        revision = UUID()
        task?.cancel()
        task = nil
        isLoading = false
    }
}
