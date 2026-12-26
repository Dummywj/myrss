import Foundation
import Testing
@testable import MyRSSKit

private func tempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("myrss-test-\(UUID().uuidString)", isDirectory: true)
}

private func detailData(id: String = "a1", html: String = "<p>正文</p>", updatedAt: String? = nil) -> (Data, ArticleDetail) {
    var text = String(articleJSON(id: id).dropLast()) + #", "content_html": "\#(html)", "content_text": null, "content_source": "web""#
    if let updatedAt { text += #", "updated_at": "\#(updatedAt)""# }
    text += "}"
    let data = Data(text.utf8)
    return (data, try! JSONCoding.decoder().decode(ArticleDetail.self, from: data))
}

@Suite("Article disk cache")
struct ArticleDiskCacheTests {
    @Test func missThenHitReturnsStoredDetailAndRevision() async {
        let cache = ArticleDiskCache(directory: tempDirectory())
        #expect(await cache.load(id: "a1") == nil)
        let (raw, detail) = detailData(updatedAt: "2026-11-02T08:00:00Z")
        await cache.save(raw: raw, detail: detail)
        let hit = await cache.load(id: "a1")
        #expect(hit?.detail.contentHtml == "<p>正文</p>")
        #expect(hit?.revision == "u:2026-11-02T08:00:00Z")
    }

    @Test func survivesANewCacheInstanceOnTheSameDirectory() async {
        let directory = tempDirectory()
        let (raw, detail) = detailData()
        await ArticleDiskCache(directory: directory).save(raw: raw, detail: detail)
        #expect(await ArticleDiskCache(directory: directory).load(id: "a1") != nil)
    }

    @Test(arguments: [
        (#", "model": "qwen3.8-flash""#, "qwen3.8-flash"),
        (#", "model": null"#, nil),
        ("", nil),
    ] as [(String, String?)])
    func translationModelRoundTripsThroughDiskCache(field: String, expected: String?) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let json = String(articleDetailJSON().dropLast())
            + #", "content_html_zh": "<p>译文</p>", "translation": {"lang":"zh-CN","status":"done","blocks":[]\#(field)}}"#
        let raw = Data(json.utf8)
        let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
        await ArticleDiskCache(directory: directory).save(raw: raw, detail: detail)
        let hit = try #require(await ArticleDiskCache(directory: directory).load(id: "a1"))
        let translation = try #require(hit.detail.translation)
        #expect(translation.model == expected)
        #expect(hit.detail == detail)
    }

    @Test(arguments: [
        (#", "generation_model": "Gemini Helium""#, "Gemini Helium"),
        (#", "generation_model": null"#, nil),
        ("", nil),
    ] as [(String, String?)])
    func generationModelRoundTripsThroughDiskCache(field: String, expected: String?) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let json = String(articleDetailJSON().dropLast()) + field + "}"
        let raw = Data(json.utf8)
        let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
        await ArticleDiskCache(directory: directory).save(raw: raw, detail: detail)
        let hit = try #require(await ArticleDiskCache(directory: directory).load(id: "a1"))
        #expect(hit.detail.generationModel == expected)
        #expect(hit.detail == detail)
    }

    @Test func evictsLeastRecentlyUsedWhenOverLimit() async {
        let clock = Clock()
        let (raw, detail) = detailData(html: String(repeating: "x", count: 1000))
        let size = DiskLRUCache.encode(raw, tag: ArticleDiskCache.revision(of: detail)).count
        let cache = ArticleDiskCache(directory: tempDirectory(), limitBytes: size * 2 + size / 2, now: { clock.tick() })
        for id in ["a", "b"] { let (r, d) = detailData(id: id, html: String(repeating: "x", count: 1000)); await cache.save(raw: r, detail: d) }
        _ = await cache.load(id: "a")   // a is now newer than b
        let (r, d) = detailData(id: "c", html: String(repeating: "x", count: 1000))
        await cache.save(raw: r, detail: d)
        #expect(await cache.load(id: "b") == nil)
        #expect(await cache.load(id: "a") != nil)
        #expect(await cache.load(id: "c") != nil)
        #expect(await cache.totalBytes <= size * 2 + size / 2)
    }

    @Test func corruptEntryIsDroppedAsAMiss() async throws {
        let directory = tempDirectory()
        let cache = ArticleDiskCache(directory: directory)
        let (raw, detail) = detailData()
        await cache.save(raw: raw, detail: detail)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try Data("junk".utf8).write(to: file)
        #expect(await ArticleDiskCache(directory: directory).load(id: "a1") == nil)
    }

    @Test func revisionFollowsContentWhenServerSendsNoUpdatedAt() {
        let a = ArticleDiskCache.revision(of: detailData(html: "<p>一</p>").1)
        let b = ArticleDiskCache.revision(of: detailData(html: "<p>二</p>").1)
        #expect(a != b && a.hasPrefix("h:"))
        #expect(a == ArticleDiskCache.revision(of: detailData(html: "<p>一</p>").1))
    }

    @Test func refreshOnlyWhenServerRevisionDiffersOrOncePerSession() {
        let cached = CachedArticle(detail: detailData().1, revision: "u:2026-11-02T08:00:00Z")
        #expect(!ArticleDiskCache.needsRefresh(cached: cached, serverRevision: "2026-11-02T08:00:00Z", refreshedThisSession: false))
        #expect(ArticleDiskCache.needsRefresh(cached: cached, serverRevision: "2026-11-03T08:00:00Z", refreshedThisSession: true))
        #expect(ArticleDiskCache.needsRefresh(cached: cached, serverRevision: nil, refreshedThisSession: false))
        #expect(!ArticleDiskCache.needsRefresh(cached: cached, serverRevision: nil, refreshedThisSession: true))
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)
    func tick() -> Date { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}

@Suite("Reading position")
struct ReadingPositionTests {
    private func position(fraction: Double = 0.5, block: Int = 3, offset: Double = 40, blocks: Int = 10, length: Int = 1000) -> ReadingPosition {
        ReadingPosition(fraction: fraction, blockIndex: block, blockOffset: offset, blockCount: blocks, contentLength: length)
    }

    @Test func fractionIsClampedAndHandlesShortDocuments() {
        #expect(ReadingPosition.fraction(offset: 500, contentHeight: 2000, viewportHeight: 1000) == 0.5)
        #expect(ReadingPosition.fraction(offset: 5000, contentHeight: 2000, viewportHeight: 1000) == 1)
        #expect(ReadingPosition.fraction(offset: -20, contentHeight: 2000, viewportHeight: 1000) == 0)
        #expect(ReadingPosition.fraction(offset: 10, contentHeight: 600, viewportHeight: 1000) == 0)
    }

    @Test func fractionNormalizesBottomDespitePixelRounding() {
        #expect(ReadingPosition.fraction(offset: 1000, contentHeight: 2000, viewportHeight: 1000) == 1)
        #expect(ReadingPosition.fraction(offset: 999.5, contentHeight: 2000, viewportHeight: 1000) == 1)
        #expect(ReadingPosition.fraction(offset: 990, contentHeight: 2000, viewportHeight: 1000) == 0.99)
        #expect(ReadingPosition.fraction(offset: 0, contentHeight: 1001, viewportHeight: 1000) == 0)
    }

    @Test func restoresToTheSavedBlockWhenBlocksMatch() {
        let tops = [0.0, 200, 450, 900, 1300, 1500, 1800, 2000, 2200, 2400]
        #expect(position().restoreOffset(blockTops: tops, contentHeight: 3000, viewportHeight: 800) == 940)
    }

    @Test func fallsBackToFractionWhenBlocksDiffer() {
        #expect(position().restoreOffset(blockTops: [0, 100], contentHeight: 3000, viewportHeight: 1000) == 1000)
    }

    @Test func restoredOffsetStaysInsideTheDocument() {
        let tops = Array(repeating: 5000.0, count: 10)
        #expect(position().restoreOffset(blockTops: tops, contentHeight: 3000, viewportHeight: 1000) == 2000)
    }

    @Test func restoresThroughTheEndOfTheArticle() {
        #expect(!position(fraction: 0.0).isWorthRestoring)
        #expect(!position(fraction: ReadingPosition.startMargin).isWorthRestoring)
        #expect(position(fraction: 0.4).isWorthRestoring)
        #expect(position(fraction: 0.97).isWorthRestoring)
        #expect(position(fraction: 0.99).isWorthRestoring)
        #expect(position(fraction: 1).isWorthRestoring)
        #expect(!position(fraction: 1.1).isWorthRestoring)
        #expect(!position(fraction: .nan).isWorthRestoring)
    }

    @Test func bottomFollowsCurrentScrollableHeightEvenWhenBlocksMatch() {
        let tops = [0.0, 200, 450, 900, 1300, 1500, 1800, 2000, 2200, 2400]
        let bottom = position(fraction: 1)
        #expect(bottom.restoreOffset(blockTops: tops, contentHeight: 3000, viewportHeight: 800) == 2200)
        #expect(bottom.restoreOffset(blockTops: tops, contentHeight: 3000, viewportHeight: 1000) == 2000)
        #expect(bottom.restoreOffset(blockTops: [], contentHeight: 600, viewportHeight: 1000) == 0)
    }

    @Test func substantialContentChangeMakesPositionStale() {
        #expect(!position(length: 1000).isStale(forContentLength: 1050))
        #expect(position(length: 1000).isStale(forContentLength: 1300))
        #expect(position(length: 1000).isStale(forContentLength: 500))
    }

    @Test func unknownSavedLengthIsNotStale() {
        #expect(!position(length: 0).isStale(forContentLength: 20000))
    }

    @Test func storePersistsAndCapsEntries() async {
        let file = tempDirectory().appendingPathComponent("positions.json")
        let store = ReadingPositionStore(fileURL: file, limit: 2)
        for (index, id) in ["a", "b", "c"].enumerated() {
            var p = position(); p.savedAt = Date(timeIntervalSince1970: Double(index))
            await store.save(p, for: id)
        }
        let reopened = ReadingPositionStore(fileURL: file, limit: 2)
        #expect(await reopened.position(for: "a") == nil)
        #expect(await reopened.position(for: "c")?.blockIndex == 3)
        await reopened.save(nil, for: "c")
        #expect(await ReadingPositionStore(fileURL: file).position(for: "c") == nil)
    }
}

@Suite("Progressive image URLs")
struct ImageVariantsTests {
    @Test func addsWidthToServerImagesOnly() {
        #expect(ImageVariants.url("/api/v1/images/ab12.webp", width: 480) == "/api/v1/images/ab12.webp?w=480")
        #expect(ImageVariants.url("https://rss.test/api/v1/images/ab.png", width: 480) == "https://rss.test/api/v1/images/ab.png?w=480")
        #expect(ImageVariants.url("https://cdn.test/a.jpg?x=1", width: 480) == "https://cdn.test/a.jpg?x=1")
    }

    @Test func replacesAnExistingWidthAndKeepsOtherQuery() {
        #expect(ImageVariants.url("/api/v1/images/ab.webp?w=100&v=2", width: 960) == "/api/v1/images/ab.webp?v=2&w=960")
        #expect(ImageVariants.original("/api/v1/images/ab.webp?w=480") == "/api/v1/images/ab.webp")
        #expect(ImageVariants.original("/api/v1/images/ab.webp?v=2&w=480") == "/api/v1/images/ab.webp?v=2")
    }

    @Test func finalWidthIsTwicePaneInBucketsCappedByOriginal() {
        #expect(ImageVariants.finalWidth(paneWidth: 390) == 800)
        #expect(ImageVariants.finalWidth(paneWidth: 684) == 1440)
        #expect(ImageVariants.finalWidth(paneWidth: 684, originalWidth: 1000) == 1000)
        #expect(ImageVariants.finalWidth(paneWidth: 5000) == ImageVariants.maxWidth)
        #expect(ImageVariants.finalWidth(paneWidth: 0) == ImageVariants.maxWidth)
    }
}

@Suite("Reading position cleanup")
struct ReadingPositionCleanupTests {
    @Test func dropsHarnessEntriesOnLoad() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let spot = ReadingPosition(fraction: 0.5, blockIndex: 3, blockOffset: 1, blockCount: 9, contentLength: 100)
        let writer = ReadingPositionStore(fileURL: file)
        await writer.save(spot, for: "real")
        await writer.save(spot, for: "frames")
        await writer.save(spot, for: "snap-mac-1100-false")
        let reader = ReadingPositionStore(fileURL: file)
        #expect(await reader.position(for: "frames") == nil)
        #expect(await reader.position(for: "snap-mac-1100-false") == nil)
        #expect(await reader.position(for: "real")?.fraction == 0.5)
        #expect(await ReadingPositionStore(fileURL: file).position(for: "frames") == nil)
    }
}
