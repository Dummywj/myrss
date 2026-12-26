import Foundation
import Testing
@testable import MyRSSKit

@Suite("Reading position cloud sync")
struct ReadingPositionSyncTests {
    private let savedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func position(_ fraction: Double, at date: Date? = nil) -> ReadingPosition {
        ReadingPosition(fraction: fraction, blockIndex: 3, blockOffset: 12.5, blockCount: 8,
                        contentLength: 2400, savedAt: date ?? savedAt)
    }

    @Test func articleDecodesRemotePositionAndLegacyStoreUsesCamelCase() async throws {
        let json = #"{"id":"a1","feed_id":"f1","subscription_id":null,"title":"Title","url":null,"author":null,"published_at":null,"first_seen_at":"2026-11-02T08:00:00Z","summary":"","is_read":false,"is_starred":false,"reading_position":{"fraction":0.45,"block_index":18,"block_offset":12.5,"block_count":64,"content_length":8240,"saved_at":"2026-11-22T10:30:00Z"}}"#
        let article = try JSONCoding.decoder().decode(Article.self, from: Data(json.utf8))
        #expect(article.readingPosition?.blockIndex == 18)
        #expect(article.readingPosition?.fraction == 0.45)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reading-position-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let local = position(0.3)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(["a1": local]).write(to: file)
        let store = ReadingPositionStore(fileURL: file)
        #expect(await store.position(for: "a1") == local)
        let raw = try #require(String(data: Data(contentsOf: file), encoding: .utf8))
        #expect(raw.contains("blockIndex"))
        #expect(!raw.contains("block_index"))
    }

    @Test func mergeRemoteIsLastWriteWinsAndOutboxCoalesces() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("position-outbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReadingPositionStore(fileURL: directory.appendingPathComponent("positions.json"))
        let local = position(0.2, at: savedAt)
        let older = position(0.1, at: savedAt.addingTimeInterval(-1))
        let newer = position(1, at: savedAt.addingTimeInterval(1))
        await store.save(local, for: "a1")
        await store.mergeRemote(older, for: "a1")
        #expect(await store.position(for: "a1") == local)
        await store.mergeRemote(newer, for: "a1")
        #expect(await store.position(for: "a1") == newer)

        let offline = OfflineStore(directory: directory)
        _ = await offline.enqueueReadingPosition(articleId: "a1", position: local)
        _ = await offline.enqueueReadingPosition(articleId: "a1", position: newer)
        #expect(await offline.loadPositionOutbox() == [PendingReadingPosition(articleId: "a1", position: newer)])
        await offline.clearCachedContent()
        #expect(await offline.loadPositionOutbox().count == 1)
    }
}

extension ReadingPositionSyncTests {
    @Test func updateReadingPositionUsesSnakeCasePutAndDecodesWinner() async throws {
        let fixture = ArticleHTTPFixture { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.url?.path == "/api/v1/articles/a1/reading-position")
            let body = try #require(request.httpBody)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(object["fraction"] as? Double == 1)
            #expect(object["block_index"] as? Int == 3)
            #expect(object["block_offset"] as? Double == 12.5)
            #expect(object["saved_at"] as? String == "2027-01-15T08:00:00Z")
            let response = #"{"fraction":1.0,"block_index":4,"block_offset":1.0,"block_count":8,"content_length":2400,"saved_at":"2027-01-15T08:00:01Z"}"#
            return (200, ["Content-Type": "application/json"], Data(response.utf8))
        }
        defer { fixture.close() }
        let sent = ReadingPosition(fraction: 1, blockIndex: 3, blockOffset: 12.5, blockCount: 8,
                                   contentLength: 2400, savedAt: try #require(RFC3339.parse("2027-01-15T08:00:00Z")))
        let winner = try await fixture.client.updateReadingPosition(id: "a1", position: sent)
        #expect(winner.isAtBottom)
        #expect(winner.blockIndex == 4)
    }
}

extension ReadingPositionSyncTests {
    @Test @MainActor func immediateReadingPositionFlushDurablyQueuesBeforePut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("position-immediate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let offline = OfflineStore(directory: directory)
        let sent = position(0.4, at: RFC3339.parse("2027-01-15T08:00:00Z")!)
        let expected = PendingReadingPosition(articleId: "a1", position: sent)
        let fixture = ArticleHTTPFixture { request in
            #expect(request.httpMethod == "PUT")
            #expect(await offline.loadPositionOutbox() == [expected])
            return (500, ["Content-Type": "application/json"], Data(#"{"detail":"temporary"}"#.utf8))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, offlineStore: offline)
        await model.recordReadingPositionImmediately(sent, for: "a1")
        #expect(fixture.requests.contains { $0.httpMethod == "PUT" })
        #expect(await offline.loadPositionOutbox() == [expected])
    }

    @Test @MainActor func articlesModelUploadsWithoutOfflineStore() async throws {
        let fixture = ArticleHTTPFixture { _ in
            let response = #"{"fraction":0.7,"block_index":4,"block_offset":1.0,"block_count":8,"content_length":2400,"saved_at":"2027-01-15T08:00:01Z"}"#
            return (200, ["Content-Type": "application/json"], Data(response.utf8))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client)
        let sent = position(0.4, at: RFC3339.parse("2027-01-15T08:00:00Z")!)
        model.recordReadingPosition(sent, for: "a1")
        await waitForArticleRequest(timeout: .seconds(2)) {
            fixture.requests.contains { $0.httpMethod == "PUT" && $0.url?.path == "/api/v1/articles/a1/reading-position" }
        }
        #expect(fixture.requests.contains { $0.httpMethod == "PUT" && $0.url?.path == "/api/v1/articles/a1/reading-position" })
    }
}
