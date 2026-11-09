import Foundation
import Testing
@testable import MyRSSKit

@Suite("HTTP JSON contract")
struct CodingTests {
    private func article(publishedAt: String) -> Data {
        Data("""
        {"id":"opaque:article/1","feed_id":"feed-a","subscription_id":null,
         "title":"示例","url":null,"author":null,"published_at":\(publishedAt),
         "first_seen_at":"2026-11-02T08:00:00Z","summary":"","is_read":false,"is_starred":true}
        """.utf8)
    }

    @Test(arguments: [
        ("2026-11-02T08:00:00Z", 0.0),
        ("2026-11-02T08:00:00.125Z", 0.125),
        ("2026-11-02T08:00:00+00:00", 0.0),
        ("2026-11-02T08:00:00.125+00:00", 0.125),
    ])
    func timestamps(value: String, fraction: Double) throws {
        let decoded = try JSONCoding.decoder().decode(Article.self, from: article(publishedAt: "\"\(value)\""))
        let published = try #require(decoded.publishedAt)
        #expect(abs(published.timeIntervalSince(decoded.firstSeenAt) - fraction) < 0.000_001)
        #expect(decoded.firstSeenAt.timeIntervalSince1970 == 1_793_606_400)
        #expect(decoded.id == "opaque:article/1")
    }

    @Test func nullPublicationDate() throws {
        let decoded = try JSONCoding.decoder().decode(Article.self, from: article(publishedAt: "null"))
        #expect(decoded.publishedAt == nil)
    }

    @Test func invalidTimestampIsRejected() {
        #expect(throws: DecodingError.self) {
            try JSONCoding.decoder().decode(Article.self, from: article(publishedAt: "\"not-a-date\""))
        }
    }

    private func object<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
        try JSONCoding.decoder().decode([String: JSONValue].self, from: JSONCoding.encoder().encode(value))
    }

    @Test func subscriptionPatchPreservesMissingAndNull() throws {
        #expect(try object(SubscriptionPatch()).isEmpty)
        #expect(try object(SubscriptionPatch(groupId: .set(nil))) == ["group_id": .null])
        #expect(try object(SubscriptionPatch(displayTitle: .set("订阅"), paused: .set(false))) == [
            "display_title": .string("订阅"), "paused": .bool(false),
        ])
    }

    @Test func groupPatchPreservesMissingAndNull() throws {
        #expect(try object(GroupPatch()).isEmpty)
        #expect(try object(GroupPatch(parentId: .set(nil))) == ["parent_id": .null])
        #expect(try object(GroupPatch(name: .set("技术"), parentId: .set("opaque:parent/1"))) == [
            "name": .string("技术"), "parent_id": .string("opaque:parent/1"),
        ])
    }

    @Test func articleStatePatchOnlySendsChanges() throws {
        #expect(try object(ArticleStatePatch()).isEmpty)
        #expect(try object(ArticleStatePatch(isRead: false)) == ["is_read": .bool(false)])
        #expect(try object(ArticleStatePatch(isStarred: true)) == ["is_starred": .bool(true)])
        #expect(try object(ArticleStatePatch(isRead: true, isStarred: false)) == [
            "is_read": .bool(true), "is_starred": .bool(false),
        ])
    }
}
