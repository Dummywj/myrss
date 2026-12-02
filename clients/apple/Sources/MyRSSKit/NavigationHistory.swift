public struct NavigationHistory<Entry: Equatable & Sendable>: Sendable {
    public let maxDepth: Int
    public private(set) var entries: [Entry] = []

    private var currentIndex: Int = -1

    public init(maxDepth: Int = 8) {
        self.maxDepth = max(1, maxDepth)
    }

    public var current: Entry? {
        guard entries.indices.contains(currentIndex) else { return nil }
        return entries[currentIndex]
    }

    public var canGoBack: Bool { currentIndex > 0 }

    public var canGoForward: Bool { currentIndex >= 0 && currentIndex < entries.count - 1 }

    public mutating func visit(_ entry: Entry) {
        guard current != entry else { return }

        if canGoForward {
            entries.removeSubrange((currentIndex + 1)..<entries.count)
        }
        entries.append(entry)
        currentIndex = entries.count - 1

        let overflow = entries.count - maxDepth
        if overflow > 0 {
            entries.removeFirst(overflow)
            currentIndex -= overflow
        }
    }

    @discardableResult
    public mutating func goBack() -> Entry? {
        guard canGoBack else { return nil }
        currentIndex -= 1
        return current
    }

    @discardableResult
    public mutating func goForward() -> Entry? {
        guard canGoForward else { return nil }
        currentIndex += 1
        return current
    }

    public mutating func replaceCurrent(with entry: Entry) {
        guard entries.indices.contains(currentIndex) else { return }
        entries[currentIndex] = entry
    }
}
