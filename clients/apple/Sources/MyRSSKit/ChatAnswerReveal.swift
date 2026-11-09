import Foundation

/// Presentation state for a newly received answer; history never creates a reveal.
public struct ChatAnswerReveal: Equatable, Sendable {
    public let id = UUID()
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

/// Both time and frame scheduling are injectable so reveal tests never wait for wall time.
@MainActor public protocol ChatRevealClock {
    var elapsed: TimeInterval { get }
    func nextFrame() async throws
}

@MainActor public struct ContinuousChatRevealClock: ChatRevealClock {
    private let clock = ContinuousClock()
    private let start: ContinuousClock.Instant

    public init() { start = clock.now }

    public var elapsed: TimeInterval {
        let value = start.duration(to: clock.now).components
        return Double(value.seconds) + Double(value.attoseconds) / 1e18
    }

    public func nextFrame() async throws {
        try await clock.sleep(for: .milliseconds(33))
    }
}
