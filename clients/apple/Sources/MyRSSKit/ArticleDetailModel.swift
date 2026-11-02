import Foundation
import Observation

@MainActor
@Observable
public final class ArticleDetailModel {
    public let id: String
    public private(set) var detail: ArticleDetail?
    public private(set) var isLoading = false
    public private(set) var message: String?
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

    public func load() async {
        guard retryAt.map({ $0 > Date() }) != true else { return }
        cancelLoading()
        let currentRevision = revision
        let stateRevision = articles.stateRevision(for: id)
        isLoading = true
        message = nil
        let request = Task { [weak self] in
            guard let self else { return }
            defer { if self.revision == currentRevision { self.isLoading = false; self.task = nil } }
            do {
                let loaded = try await self.articles.client.article(id: self.id)
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                self.detail = loaded
                self.articles.ingest(loaded.article, stateRevision: stateRevision)
                self.retryAt = nil
                // Always send an absolute value; even a stale list may already say "read".
                await self.articles.setRead(id: self.id, isRead: true)
            } catch {
                guard self.revision == currentRevision, !Task.isCancelled else { return }
                self.retryAt = ArticlesModel.retryDate(error)
                self.message = self.articles.describe(error)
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
