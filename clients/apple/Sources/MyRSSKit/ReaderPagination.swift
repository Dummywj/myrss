import Foundation

public struct ReaderPagination: Equatable, Sendable {
    public let totalPages: Int
    public let columnsPerSpread: Int
    public let spreadIndex: Int

    public init(totalPages: Int, columnsPerSpread: Int, spreadIndex: Int) {
        self.totalPages = max(1, totalPages)
        self.columnsPerSpread = columnsPerSpread == 2 ? 2 : 1
        self.spreadIndex = min(max(0, spreadIndex), (self.totalPages - 1) / self.columnsPerSpread)
    }

    public var totalSpreads: Int { (totalPages - 1) / columnsPerSpread + 1 }
    public var progress: Double { totalSpreads == 1 ? 1 : Double(spreadIndex) / Double(totalSpreads - 1) }

    public func spreadIndex(for progress: Double) -> Int {
        guard progress.isFinite, progress > 0 else { return 0 }
        if progress >= 1 { return totalSpreads - 1 }
        return Int((progress * Double(totalSpreads - 1)).rounded())
    }

    public var pageLabel: String {
        let first = spreadIndex * columnsPerSpread + 1
        let last = first + min(columnsPerSpread - 1, totalPages - first)
        return first == last ? "\(first) / \(totalPages)" : "\(first)–\(last) / \(totalPages)"
    }

    public static func isImmersive(isPad: Bool, width: Double, height: Double, hasArticle: Bool) -> Bool {
        isPad && width > height && hasArticle
    }

    public static func columnsPerSpread(immersive: Bool, mode: ReaderReadingMode) -> Int {
        immersive && mode == .paged ? 2 : 1
    }
}
