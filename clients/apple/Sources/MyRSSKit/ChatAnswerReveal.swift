import Foundation

/// Presentation state for a newly received answer; history never creates a reveal.
public struct ChatAnswerReveal: Equatable, Sendable {
    public let messageID: String
    public private(set) var visibleCount = 0
    private let characters: [Character]

    public init(messageID: String, content: String) {
        self.messageID = messageID
        characters = Array(content)
    }

    /// About 60 characters/second for short answers, with a four-second ceiling.
    public var duration: TimeInterval { min(4, Double(characters.count) / 60) }
    public var visibleContent: String { String(characters.prefix(visibleCount)) }
    public var isComplete: Bool { visibleCount == characters.count }

    public mutating func advance(elapsed: TimeInterval) {
        guard duration > 0 else { return }
        let progress = min(1, max(0, elapsed / duration))
        visibleCount = max(visibleCount, Int((Double(characters.count) * progress).rounded(.down)))
    }
}
