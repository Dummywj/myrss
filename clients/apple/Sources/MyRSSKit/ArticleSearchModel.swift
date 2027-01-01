import Foundation
import Observation

@MainActor
@Observable
public final class ArticleSearchModel {
    struct Request: Sendable, Equatable {
        let query: String
        let offset: Int
    }

    public private(set) var query = ""
    public private(set) var isLoading = false
    public private(set) var isOffline = false
    public private(set) var hasMore = false
    public private(set) var total = 0
    public private(set) var message: String?
    public private(set) var recentQueries: [String] = []

    private var results: [ArticleSearchHit] = []
    @ObservationIgnored public let articles: ArticlesModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let historyKey: String
    @ObservationIgnored private let fetch: (Request) async throws -> ArticleSearchResponse
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var retainedIDs: Set<String> = []
    @ObservationIgnored private var inputReady: () -> Bool = { true }
    @ObservationIgnored private var suppressedQuery: String?

    public convenience init(articles: ArticlesModel, defaults: UserDefaults = .standard) {
        self.init(articles: articles, defaults: defaults) { request in
            try await articles.client.searchArticles(query: request.query, offset: request.offset)
        }
    }

    init(articles: ArticlesModel, defaults: UserDefaults,
         debounce: Duration = .milliseconds(400), fetch: @escaping (Request) async throws -> ArticleSearchResponse) {
        self.articles = articles
        self.defaults = defaults
        self.debounce = debounce
        self.fetch = fetch
        historyKey = "articleSearch.recent." + ArticleDiskCache.serverKey(articles.client.endpoint)
        recentQueries = defaults.stringArray(forKey: historyKey) ?? []
    }

    public var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var hits: [ArticleSearchHit] {
        results.map { hit in
            var hit = hit
            hit.article = articles.knownArticles[hit.id] ?? hit.article
            return hit
        }
    }

    public func begin() {
        end()
        recentQueries = defaults.stringArray(forKey: historyKey) ?? []
    }

    public func end() {
        query = ""
        inputReady = { true }
        restart(immediate: false)
    }

    /// The native editor is queried again at dispatch, including when marked text
    /// starts without a corresponding change to the SwiftUI text binding.
    public func updateQuery(_ value: String, inputReady: @escaping () -> Bool) {
        self.inputReady = inputReady
        if value == query {
            if suppressedQuery == value, inputReady() {
                suppressedQuery = nil
                restart(immediate: true)
            }
            return
        }
        query = value
        suppressedQuery = nil
        restart(immediate: false)
    }

    public func submit() {
        guard inputReady() else { return }
        restart(immediate: true)
    }

    public func rerun(_ value: String) {
        inputReady = { true }
        query = value
        suppressedQuery = nil
        restart(immediate: true)
    }

    public func clearHistory() {
        defaults.removeObject(forKey: historyKey)
        recentQueries = []
    }

    public func loadMoreIfNeeded(visibleID: String) {
        guard hits.suffix(5).contains(where: { $0.id == visibleID }) else { return }
        loadMore()
    }

    public func loadMore() {
        guard hasMore, !isLoading, message == nil, inputReady() else { return }
        dispatch(offset: offset, delay: .zero)
    }

    public func retry() {
        guard !isLoading, inputReady() else { return }
        if offset > 0 {
            message = nil
            dispatch(offset: offset, delay: .zero)
        } else {
            restart(immediate: true)
        }
    }

    public func connectivityChanged() {
        if !trimmedQuery.isEmpty, isOffline || !articles.client.requests.isOnline {
            restart(immediate: true)
        }
    }

    private func restart(immediate: Bool) {
        cancel()
        suppressedQuery = nil
        resetResults()
        let query = trimmedQuery
        guard !query.isEmpty else {
            articles.releaseSearchArticles(retainedIDs)
            retainedIDs.removeAll()
            return
        }
        guard query.unicodeScalars.count <= 200 else {
            message = "搜索词须为 1 至 200 个字符"
            return
        }
        dispatch(offset: 0, delay: immediate ? .zero : debounce)
    }

    private func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        isLoading = false
    }

    private func resetResults() {
        results = []
        message = nil
        total = 0
        offset = 0
        hasMore = false
        isOffline = false
    }

    private func dispatch(offset: Int, delay: Duration) {
        let generation = self.generation
        let request = Request(query: trimmedQuery, offset: offset)
        isLoading = true
        task = Task { [weak self] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                guard let self, self.generation == generation else { return }
                guard self.inputReady() else {
                    self.suppressedQuery = self.query
                    self.isLoading = false
                    self.task = nil
                    return
                }
                try Task.checkCancellation()
                await self.execute(request, generation: generation)
            } catch {
                // A replaced task must leave the new task's loading state alone.
            }
        }
    }

    private func execute(_ request: Request, generation: UUID) async {
        let cacheRevision = articles.cacheRevision
        func current() -> Bool {
            self.generation == generation && articles.cacheRevision == cacheRevision && !Task.isCancelled
        }
        defer {
            if self.generation == generation {
                isLoading = false
                task = nil
            }
        }
        guard articles.client.requests.isAuthorized else { return }
        if request.offset == 0 { remember(request.query) }
        let stateSnapshot = articles.stateRevisions
        do {
            guard !articles.client.requests.prefersCachedContent else { throw APIError.offline }
            let page = try await fetch(request)
            guard current() else { return }
            publish(page.items, appending: request.offset > 0, stateSnapshot: stateSnapshot)
            total = page.total
            offset = request.offset + page.items.count
            hasMore = page.hasMore && !page.items.isEmpty
            await articles.ingestReadingPositions(page.items.map(\.article))
        } catch {
            guard current() else { return }
            let api = error as? APIError
            switch api {
            case _ where api?.isUnavailable == true, .transport:
                do {
                    let hits = try await offlineHits(for: request)
                    guard current() else { return }
                    publish(hits, appending: false, stateSnapshot: stateSnapshot)
                    isOffline = true
                    total = hits.count
                    hasMore = false
                    offset = 0
                    await articles.ingestReadingPositions(hits.map(\.article))
                } catch { return }
            case .cancelled: break
            default: message = error.localizedDescription
            }
        }
    }

    private func publish(_ hits: [ArticleSearchHit], appending: Bool, stateSnapshot: [String: UUID]) {
        let incoming = Set(hits.map(\.id))
        if !appending {
            articles.releaseSearchArticles(retainedIDs.subtracting(incoming))
            retainedIDs = incoming
        } else {
            retainedIDs.formUnion(incoming)
        }
        articles.retainSearchArticles(hits.map(\.article), appending: appending, stateSnapshot: stateSnapshot)
        if !appending { results = [] }
        var ids = Set(results.map(\.id))
        results.append(contentsOf: hits.filter { ids.insert($0.id).inserted })
    }

    private func offlineHits(for request: Request) async throws -> [ArticleSearchHit] {
        try await OfflineArticleSearch.search(
            query: request.query, articles: articles.knownArticles, details: articles.cachedSearchDetails(),
            disk: articles.client.articleCache)
    }

    private func remember(_ query: String) {
        var history = defaults.stringArray(forKey: historyKey) ?? []
        history.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        history.insert(query, at: 0)
        recentQueries = Array(history.prefix(8))
        defaults.set(recentQueries, forKey: historyKey)
    }
}
