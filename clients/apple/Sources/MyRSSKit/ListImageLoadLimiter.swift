import Foundation

/// Keeps list thumbnail requests from occupying every connection while scrolling.
public actor ListImageLoadLimiter {
    public static let shared = ListImageLoadLimiter(limit: 5)

    private let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    public init(limit: Int) {
        self.limit = max(1, limit)
    }

    public func acquire() async -> Bool {
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append(Waiter(id: id, continuation: continuation))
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
        waiters.removeFirst().continuation.resume(returning: true)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    var activeCount: Int { active }
    var waitingCount: Int { waiters.count }
}
