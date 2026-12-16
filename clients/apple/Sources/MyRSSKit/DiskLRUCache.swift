import CryptoKit
import Foundation

/// Size-bounded file cache with least-recently-used eviction. One file per key; each file holds a small
/// tag (a revision or mime type) followed by the payload. Recency is tracked in memory and mirrored to the
/// file's modification date so it survives a relaunch.
public actor DiskLRUCache {
    private struct Item {
        var size: Int
        var used: Date
        var persistedUsed: Date?
    }

    private static let recencyWriteInterval: TimeInterval = 60

    public let directory: URL
    public let limitBytes: Int
    public let limitCount: Int?
    private let now: @Sendable () -> Date
    private var index: [String: Item]?

    public init(directory: URL, limitBytes: Int, limitCount: Int? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.limitBytes = limitBytes
        self.limitCount = limitCount
        self.now = now
    }

    public var totalBytes: Int { loadedIndex().values.reduce(0) { $0 + $1.size } }
    public var count: Int { loadedIndex().count }

    public func contains(key: String) -> Bool { loadedIndex()[Self.fileName(for: key)] != nil }

    public func allEntryNames() -> Set<String> { Set(loadedIndex().keys) }

    public func prune(keepingKeys keys: Set<String>) {
        var table = loadedIndex()
        let keep = Set(keys.map(Self.fileName(for:)))
        for name in table.keys where !keep.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            table[name] = nil
        }
        index = table
    }

    public func value(forKey key: String) -> (data: Data, tag: String)? {
        entry(named: Self.fileName(for: key), updateRecency: true)
    }

    func entry(named name: String, updateRecency: Bool = false) -> (data: Data, tag: String)? {
        guard loadedIndex()[name] != nil else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let raw = try? Data(contentsOf: url), let entry = Self.decode(raw) else {
            discard(name)
            return nil
        }
        if updateRecency { touch(name, at: url) }
        return entry
    }

    /// Tag of a stored entry, without reading its payload into the caller.
    public func tag(forKey key: String) -> String? { value(forKey: key)?.tag }

    func insertIfAbsent(_ data: Data, tag: String, forKey key: String) {
        guard !contains(key: key) else { return }
        insert(data, tag: tag, forKey: key)
    }

    public func insert(_ data: Data, tag: String, forKey key: String) {
        guard data.count <= limitBytes else { return }
        let name = Self.fileName(for: key)
        let url = directory.appendingPathComponent(name)
        let encoded = Self.encode(data, tag: tag)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoded.write(to: url, options: .atomic)
        } catch { return }
        var table = loadedIndex()
        let stamp = now()
        table[name] = Item(size: encoded.count, used: stamp, persistedUsed: writeRecency(stamp, to: url))
        index = table
        evict()
    }

    public func remove(key: String) { discard(Self.fileName(for: key)) }

    public func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        index = [:]
    }

    private func evict() {
        var table = loadedIndex()
        var total = table.values.reduce(0) { $0 + $1.size }
        guard total > limitBytes || (limitCount.map { table.count > $0 } ?? false) else { return }
        for (name, item) in table.sorted(by: { $0.value.used < $1.value.used }) {
            guard total > limitBytes || (limitCount.map { table.count > $0 } ?? false) else { break }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            table[name] = nil
            total -= item.size
        }
        index = table
    }

    private func touch(_ name: String, at url: URL) {
        let stamp = now()
        index?[name]?.used = stamp
        // Eviction uses exact in-memory recency. Throttle only the persisted approximation.
        if let persisted = index?[name]?.persistedUsed,
           abs(stamp.timeIntervalSince(persisted)) <= Self.recencyWriteInterval { return }
        if let written = writeRecency(stamp, to: url) { index?[name]?.persistedUsed = written }
    }

    private func writeRecency(_ stamp: Date, to url: URL) -> Date? {
        do {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
            return stamp
        } catch { return nil }
    }

    private func discard(_ name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        var table = loadedIndex()
        table[name] = nil
        index = table
    }

    private func loadedIndex() -> [String: Item] {
        if let index { return index }
        var table: [String: Item] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        for file in files where file.pathExtension == "entry" {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let stamp = values?.contentModificationDate
            table[file.lastPathComponent] = Item(size: values?.fileSize ?? 0, used: stamp ?? .distantPast, persistedUsed: stamp)
        }
        index = table
        return table
    }

    static func fileName(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".entry"
    }

    /// Layout: 4-byte big-endian tag length, tag (UTF-8), payload.
    static func encode(_ data: Data, tag: String) -> Data {
        let tagBytes = Data(tag.utf8)
        var length = UInt32(tagBytes.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(tagBytes)
        out.append(data)
        return out
    }

    static func decode(_ raw: Data) -> (data: Data, tag: String)? {
        guard raw.count >= 4 else { return nil }
        let length = raw.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard raw.count >= 4 + length, let tag = String(data: raw.subdata(in: 4..<(4 + length)), encoding: .utf8) else { return nil }
        return (raw.subdata(in: (4 + length)..<raw.count), tag)
    }
}
