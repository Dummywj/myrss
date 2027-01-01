import Foundation
import Observation
import Testing
@testable import MyRSSKit

@Suite("Article load recovery")
@MainActor
struct ArticleLoadRecoveryTests {
    @Test func cancellationDuringPagePublicationDoesNotRestoreOldCursor() async {
        let releaseResponse = ArticleRequestGate()
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            if reads.next() == 1 { return json(200, articlePage([articleJSON(id: "old")], cursor: "old-cursor")) }
            await releaseResponse.wait()
            return json(200, articlePage([articleJSON(id: "new")], cursor: "new-cursor"))
        }
        defer { http.close() }
        let model = ArticlesModel(client: http.client)
        await model.reload()
        let refresh = Task { await model.reload() }
        await waitForArticleRequest { http.requests.count == 2 }
        withObservationTracking {
            _ = model.knownArticles
        } onChange: {
            refresh.cancel()
        }
        await releaseResponse.release()
        await refresh.value
        #expect(refresh.isCancelled)
        #expect(model.articles.map(\.id) == ["new"])
        #expect(model.nextCursor == "new-cursor" && !model.isLoading)
    }

    @Test func droppedConnectionKeepsRowsAndRetriesFailedFirstPageEvenWithFreshCache() async throws {
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            switch reads.next() {
            case 1: return json(200, articlePage([articleJSON(id: "old")], cursor: "older"))
            case 2: throw URLError(.networkConnectionLost)
            default: return json(200, articlePage([articleJSON(id: "new")]))
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { http.close(); try? FileManager.default.removeItem(at: directory) }
        let model = ArticlesModel(client: http.client, offlineStore: OfflineStore(directory: directory))
        await model.reload()
        await model.reload()
        #expect(model.articles.map(\.id) == ["old"])
        #expect(model.nextCursor == "older")
        #expect(model.message == nil && http.client.requests.prefersCachedContent)
        await model.refreshIfNeeded()
        #expect(model.articles.map(\.id) == ["new"])
        #expect(model.message == nil)
    }

    @Test func invalidCursorRecoveryKeepsReaderAndRetriesFirstPageAfterFallbackFails() async {
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            switch reads.next() {
            case 1: return json(200, articlePage([articleJSON(id: "old")], cursor: "expired"))
            case 2: return json(400, #"{"code":"invalid_cursor"}"#)
            case 3: throw URLError(.timedOut)
            default: return json(200, articlePage([articleJSON(id: "new")]))
            }
        }
        defer { http.close() }
        let model = ArticlesModel(client: http.client)
        await model.reload()
        let readerRevision = model.detailRevision
        await model.loadMore()
        #expect(model.detailRevision == readerRevision)
        #expect(model.articles.map(\.id) == ["old"])
        #expect(model.message == nil && http.client.requests.prefersCachedContent)
        await model.retryLoading()
        #expect(http.requests.count == 4)
        #expect(http.requests.last.flatMap { articleQuery($0)["cursor"] } == nil)
        #expect(model.articles.map(\.id) == ["new"])
    }

    @Test func replacementScopeLoadCanStartBeforeCancelledOwnerFinishes() async {
        let releaseResponse = ArticleRequestGate()
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            if reads.next() == 1 {
                await releaseResponse.wait()
                return json(200, articlePage([articleJSON(id: "old")], cursor: "old"))
            }
            return json(200, articlePage([articleJSON(id: "new")], cursor: "new"))
        }
        defer { http.close() }
        let model = ArticlesModel(client: http.client)
        let first = Task { await model.refreshIfNeeded() }
        await waitForArticleRequest { http.requests.count == 1 }
        first.cancel()
        await model.refreshIfNeeded()
        await releaseResponse.release()
        await first.value
        #expect(model.articles.map(\.id) == ["new"])
        #expect(model.nextCursor == "new")
        #expect(!model.isLoading)
    }

    @Test func newerReaderJoinsInFlightDetailAndReceivesItsBody() async {
        let releaseResponse = ArticleRequestGate()
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            if reads.next() == 1 {
                await releaseResponse.wait()
                return json(200, articleDetailJSON().replacingOccurrences(of: "测试文章", with: "older"))
            }
            return json(200, articleDetailJSON().replacingOccurrences(of: "测试文章", with: "newer"))
        }
        defer { http.close() }
        let articles = ArticlesModel(client: http.client)
        let previous = ArticleDetailModel(id: "a1", articles: articles)
        let newer = ArticleDetailModel(id: "a1", articles: articles)
        let oldLoad = Task { await previous.load() }
        await waitForArticleRequest { http.requests.count == 1 }
        let replacement = Task { await newer.load() }
        await waitForArticleRequest { articles.client.detailReads.waiterCount(for: "a1") == 2 }
        await releaseResponse.release()
        await replacement.value
        await oldLoad.value
        #expect(http.requests.count == 1)
        #expect(newer.detail?.article.title == "older")
        #expect(!previous.isLoading && articles.detailRequests.isEmpty)
    }

    @Test func cancelledReaderCanLoadOnReentry() async {
        let releaseResponse = ArticleRequestGate()
        let reads = RequestCounter()
        let http = ArticleHTTPFixture { _ in
            if reads.next() == 1 { await releaseResponse.wait() }
            return json(200, articleDetailJSON())
        }
        defer { http.close() }
        let reader = ArticleDetailModel(id: "a1", articles: ArticlesModel(client: http.client))
        let first = Task { await reader.load() }
        await waitForArticleRequest { http.requests.count == 1 }
        first.cancel()
        await reader.load()
        await releaseResponse.release()
        await first.value
        #expect(reader.detail?.article.id == "a1")
        #expect(reader.message == nil && !reader.isLoading)
    }

    @Test func missingOfflineReaderCanLoadAfterConnectivityReturns() async {
        let http = ArticleHTTPFixture { _ in json(200, articleDetailJSON()) }
        defer { http.close() }
        let reader = ArticleDetailModel(id: "a1", articles: ArticlesModel(client: http.client))
        http.client.requests.isOnline = false
        await reader.load()
        #expect(reader.detail == nil && reader.message != nil && http.requests.isEmpty)
        http.client.requests.isOnline = true
        await reader.load()
        #expect(reader.detail?.article.id == "a1")
        #expect(reader.message == nil && http.requests.count == 1)
    }

    @Test func webDocumentRetriesOnceWhenVisibleAndActiveThenOffersManualRetry() {
        let recovery = ReaderDocumentRecovery()
        recovery.invalidate()
        #expect(!recovery.takeAutomaticRetry(isVisible: false, isActive: true))
        #expect(!recovery.takeAutomaticRetry(isVisible: true, isActive: false))
        #expect(recovery.needsReload && !recovery.showsRetry)
        #expect(recovery.takeAutomaticRetry(isVisible: true, isActive: true))
        #expect(!recovery.needsReload)
        recovery.invalidate()
        #expect(!recovery.takeAutomaticRetry(isVisible: true, isActive: true))
        #expect(recovery.showsRetry)
        recovery.reset()
        #expect(!recovery.needsReload && !recovery.showsRetry)
        recovery.invalidate()
        #expect(recovery.takeAutomaticRetry(isVisible: true, isActive: true))
    }
}
