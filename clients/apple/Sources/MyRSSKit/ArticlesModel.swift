import Foundation
import Observation

@MainActor
@Observable
public final class ArticlesModel {
    public private(set) var filter = ArticleFilter()
    public private(set) var nextCursor: String?
    public private(set) var isLoading = false
    public private(set) var message: String?
    public private(set) var stateMessages: [String: String] = [:]
    public private(set) var hasLoaded = false
    public private(set) var knownArticles: [String: Article] = [:]
    private var ids: [String] = []

    @ObservationIgnored let client: APIClient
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

    private struct Mutation {
        let id = UUID()
        let patch: ArticleStatePatch
    }

    public init(client: APIClient, library: LibraryModel? = nil,
                message: @escaping (Error) -> String = { $0.localizedDescription }) {
        self.client = client
        errorMessage = message
        readChanged = { [weak library] id, delta in library?.adjustUnreadCount(subscriptionId: id, by: delta) }
    }

    public var articles: [Article] { ids.compactMap { knownArticles[$0] } }
    public var hasMore: Bool { nextCursor != nil }
    public var emptyMessage: String {
        filter.unreadOnly ? "暂无未读文章" : (filter.scope == .starred ? "暂无收藏文章" : "暂无文章")
    }

    public func setFilter(_ newFilter: ArticleFilter) async {
        guard filter != newFilter || !hasLoaded else { return }
        filter = newFilter
        await reload(clear: true)
    }

    public func reload() async { await reload(clear: false) }

    private func reload(clear: Bool) async {
        cancelLoading()
        nextCursor = nil
        if clear { ids = []; hasLoaded = false; message = nil }
        await startPage(cursor: nil)
    }

    public func cancelLoading() {
        revision = UUID()
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    public func loadMore() async {
        guard !isLoading, let nextCursor else { return }
        await startPage(cursor: nextCursor)
    }

    public func retryLoading() async {
        if nextCursor != nil { await loadMore() } else { await reload() }
    }

    private func startPage(cursor: String?) async {
        guard !isLoading, retryAt.map({ $0 > Date() }) != true else { return }
        let currentRevision = revision
        let currentFilter = filter
        let stateSnapshot = stateRevisions
        isLoading = true
        message = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.revision == currentRevision { self.isLoading = false; self.loadTask = nil }
            }
            do {
                let page = try await self.client.articles(filter: currentFilter, cursor: cursor)
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                for item in page.items { self.ingest(item, stateRevision: stateSnapshot[item.id]) }
                let existing = cursor == nil ? [] : self.ids
                var seen = Set(existing)
                self.ids = existing + page.items.map(\.id).filter { seen.insert($0).inserted }
                self.nextCursor = page.nextCursor
                self.hasLoaded = true
                self.retryAt = nil
                if let next = page.nextCursor, next == cursor {
                    self.nextCursor = nil
                    self.message = "服务端返回了重复游标，请重新加载文章。"
                }
            } catch {
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                if let api = error as? APIError, api.status == 400, api.code == "invalid_cursor", cursor != nil {
                    self.isLoading = false
                    self.loadTask = nil
                    await self.reload(clear: false)
                    return
                }
                self.retryAt = Self.retryDate(error)
                self.message = self.describe(error)
            }
        }
        loadTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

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
        let operation = Mutation(patch: patch)
        pending[id, default: []].append(operation)
        stateRevisions[id] = UUID()
        stateMessages[id] = nil
        render(id: id)
        let previous = writes[id]
        let task = Task { [self] in
            _ = await previous?.value
            var succeeded = false
            do {
                if let retry = stateRetryAt[id], retry > Date() {
                    throw APIError.rateLimited(retryAfter: retry.timeIntervalSinceNow, nil)
                }
                let state = try await client.updateArticleState(id: id, patch: patch)
                confirmed[id]?.isRead = state.isRead
                confirmed[id]?.isStarred = state.isStarred
                failedPatches[id] = nil
                stateMessages[id] = nil
                stateRetryAt[id] = nil
                succeeded = true
            } catch {
                failedPatches[id] = patch
                stateMessages[id] = describe(error)
                stateRetryAt[id] = Self.retryDate(error)
                pending[id]?.removeAll { $0.id == operation.id }
                render(id: id)
                // A lost response may follow a committed write. Reconcile before the next queued write.
                if Self.needsReconciliation(error) {
                    do {
                        let detail = try await client.article(id: id)
                        confirmed[id] = detail.article
                    } catch {
                        stateMessages[id] = (stateMessages[id] ?? "") + "\n状态核对失败：" + describe(error)
                    }
                }
            }
            pending[id]?.removeAll { $0.id == operation.id }
            stateRevisions[id] = UUID()
            render(id: id)
            if pending[id]?.isEmpty != false { writes[id] = nil }
            return succeeded
        }
        writes[id] = task
        return await task.value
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
    }

    func describe(_ error: Error) -> String {
        let routed = errorMessage(error)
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
