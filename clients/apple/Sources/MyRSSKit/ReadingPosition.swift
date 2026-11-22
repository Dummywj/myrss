import Foundation
import os

/// Where the reader stopped in an article: a fraction of the scrollable height plus the nearest block,
/// so the spot survives images loading late and small content edits.
public struct ReadingPosition: Codable, Equatable, Sendable {
    public var fraction: Double
    public var blockIndex: Int
    /// Points scrolled past the top of that block.
    public var blockOffset: Double
    public var blockCount: Int
    /// Length of the rendered content, to tell whether the article changed substantially.
    public var contentLength: Int
    public var savedAt: Date

    public init(fraction: Double, blockIndex: Int, blockOffset: Double, blockCount: Int, contentLength: Int, savedAt: Date = Date()) {
        self.fraction = fraction; self.blockIndex = blockIndex; self.blockOffset = blockOffset
        self.blockCount = blockCount; self.contentLength = contentLength; self.savedAt = savedAt
    }

    /// Positions this close to either end are not worth restoring (just opened, or finished).
    public static let startMargin = 0.02
    public static let endMargin = 0.97
    public static let maxContentDrift = 0.10

    public var isWorthRestoring: Bool { fraction.isFinite && fraction > Self.startMargin && fraction < Self.endMargin }

    /// Changed enough that the saved spot no longer means the same place.
    public func isStale(forContentLength length: Int) -> Bool {
        // 0 means the length wasn't known when saved (older macOS builds), so it can't prove a change.
        guard contentLength > 0 else { return false }
        let base = Double(max(contentLength, 1))
        return abs(Double(length - contentLength)) / base > Self.maxContentDrift
    }

    public static func fraction(offset: Double, contentHeight: Double, viewportHeight: Double) -> Double {
        let scrollable = contentHeight - viewportHeight
        guard scrollable > 0, offset.isFinite else { return 0 }
        return min(1, max(0, offset / scrollable))
    }

    /// Offset to scroll to. Uses the saved block when the document has the same blocks, else the fraction.
    public func restoreOffset(blockTops: [Double], contentHeight: Double, viewportHeight: Double) -> Double {
        let maxOffset = max(0, contentHeight - viewportHeight)
        if blockTops.count == blockCount, blockTops.indices.contains(blockIndex) {
            return min(maxOffset, max(0, blockTops[blockIndex] + blockOffset))
        }
        return min(maxOffset, max(0, fraction * maxOffset))
    }
}

/// Positions per article id in one JSON file, newest kept when the cap is reached. Separate from the
/// evictable article cache so clearing it never forgets where the user was.
public actor ReadingPositionStore {
    public let fileURL: URL
    public let limit: Int
    public enum CachedLookup: Sendable {
        case notLoaded
        case loaded(ReadingPosition?)
    }

    // The lock protects only the in-memory snapshot. File I/O stays on the actor.
    private let positions = OSAllocatedUnfairLock<[String: ReadingPosition]?>(initialState: nil)

    public init(fileURL: URL, limit: Int = 2000) { self.fileURL = fileURL; self.limit = limit }

    public static func standard() -> ReadingPositionStore? {
        #if DEBUG
        // Explicit opt-in for real-app regression runs; never touch the user's position file.
        if let path = ProcessInfo.processInfo.environment["MYRSS_READING_POSITIONS_FILE"], path.hasPrefix("/") {
            return ReadingPositionStore(fileURL: URL(fileURLWithPath: path))
        }
        #endif
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return ReadingPositionStore(fileURL: base.appendingPathComponent("MyRSS/reading-positions.json"))
    }

    public nonisolated func cachedPosition(for id: String) -> CachedLookup {
        positions.withLock { table in
            guard let table else { return .notLoaded }
            return .loaded(table[id])
        }
    }

    public func warmUp() { _ = loaded() }

    public func position(for id: String) -> ReadingPosition? { loaded()[id] }

    public func save(_ position: ReadingPosition?, for id: String) {
        var table = loaded()
        table[id] = position
        if table.count > limit {
            for (key, _) in table.sorted(by: { $0.value.savedAt < $1.value.savedAt }).prefix(table.count - limit) { table[key] = nil }
        }
        positions.withLock { [table] in $0 = table }
        persist(table)
    }

    private func loaded() -> [String: ReadingPosition] {
        if let table = positions.withLock({ $0 }) { return table }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        let table = (try? Data(contentsOf: fileURL)).flatMap { try? decoder.decode([String: ReadingPosition].self, from: $0) } ?? [:]
        // Entries written by older builds' test runs ("frames", "snap-…", "image-scheme") are not real article ids.
        let cleaned = table.filter { !Self.isTestArtifact($0.key) }
        positions.withLock { $0 = cleaned }
        if cleaned.count != table.count { persist(cleaned) }
        return cleaned
    }

    static func isTestArtifact(_ id: String) -> Bool {
        id == "frames" || id == "image-scheme" || id.hasPrefix("snap-")
    }

    private func persist(_ table: [String: ReadingPosition]) {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? encoder.encode(table) { try? data.write(to: fileURL, options: .atomic) }
    }
}
