import Foundation

/// Counts from git rev-list --left-right --count installed...origin/feat/apple-client.
public struct GitVersionComparison: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case current
        case available(Int)
        case diverged
    }

    public let localOnly: Int
    public let remoteOnly: Int

    public var status: Status {
        if localOnly > 0 && remoteOnly > 0 { return .diverged }
        if remoteOnly > 0 { return .available(remoteOnly) }
        return .current
    }

    public static func parse(_ output: String) -> Self? {
        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2,
              let localOnly = Int(fields[0]), localOnly >= 0,
              let remoteOnly = Int(fields[1]), remoteOnly >= 0 else { return nil }
        return Self(localOnly: localOnly, remoteOnly: remoteOnly)
    }
}

public enum GitCommitLog {
    public static func parse(_ output: String, limit: Int = 5) -> [String] {
        guard limit > 0 else { return [] }
        return Array(output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(limit))
    }
}
