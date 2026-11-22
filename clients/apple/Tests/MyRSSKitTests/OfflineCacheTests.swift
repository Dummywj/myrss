import Foundation
import Testing
@testable import MyRSSKit

struct OfflineCacheTests {
    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-offline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func offlineStoreCoalescesAndPreservesOutboxWhenClearingContent() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineStore(directory: directory)
        let now = Date(timeIntervalSince1970: 100)
        await store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isRead: true), now: now)
        await store.enqueueMutation(articleId: "a1", patch: ArticleStatePatch(isStarred: true), now: now.addingTimeInterval(1))
        #expect(await store.loadOutbox() == [PendingArticleStateMutation(articleId: "a1", isRead: true, isStarred: true, updatedAt: now.addingTimeInterval(1))])
        try Data("bad".utf8).write(to: directory.appendingPathComponent("articles-index.json"))
        #expect(await store.loadArticleIndex() == nil)
        await store.clearCachedContent()
        #expect((await store.loadOutbox()).count == 1)
    }

    @Test func diskCacheEnforcesCountAndPrunesByKey() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = DiskLRUCache(directory: directory, limitBytes: 1024, limitCount: 2)
        await cache.insert(Data([1]), tag: "1", forKey: "a")
        await cache.insert(Data([2]), tag: "2", forKey: "b")
        await cache.insert(Data([3]), tag: "3", forKey: "c")
        #expect(await cache.count == 2)
        await cache.prune(keepingKeys: ["c"])
        #expect(await cache.count == 1)
        #expect(await cache.contains(key: "c"))
    }

    @Test func imageVariantCanonicalizationKeepsOneSource() {
        #expect(ImageVariants.original("/api/v1/images/a?w=480") == "/api/v1/images/a")
        #expect(ImageVariants.width(of: "/api/v1/images/a?w=1600") == 1600)
        #expect(ImageVariants.precacheURL(for: "/api/v1/images/a").contains("w="))
    }
}
