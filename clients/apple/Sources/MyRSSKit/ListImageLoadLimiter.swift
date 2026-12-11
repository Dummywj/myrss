import Foundation

/// Keeps list thumbnail requests from occupying every connection while scrolling.
public actor ListImageLoadLimiter {
    public static let shared = ListImageLoadLimiter()

    public enum Priority: Sendable {
        case visible, prefetch
    }

    /// A shared load can become visible even before it reaches the network queue.
    public final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var priority: Priority

        public init(priority: Priority) { self.priority = priority }

        fileprivate var isVisible: Bool { lock.withLock { priority == .visible } }

        public func promoteToVisible() {
            lock.withLock { priority = .visible }
        }
    }

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    private struct Waiter {
        let id: UUID
        let request: Request
        let continuation: CheckedContinuation<Bool, Never>
    }

    public init(limit: Int = 10) {
        self.limit = max(1, limit)
    }

    public func acquire(priority: Priority = .visible) async -> Bool {
        await acquire(Request(priority: priority))
    }

    public func acquire(_ request: Request) async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append(Waiter(id: id, request: request, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
        if acquired && Task.isCancelled {
            release()
            return false
        }
        return acquired
    }

    public func release() {
        guard !waiters.isEmpty else {
            active -= 1
            return
        }
        let index = waiters.firstIndex { $0.request.isVisible } ?? 0
        waiters.remove(at: index).continuation.resume(returning: true)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    var activeCount: Int { active }
    var waitingCount: Int { waiters.count }
}
