import Foundation
import Testing
@testable import MyRSSKit

private actor PermitUsage {
    private(set) var active = 0
    private(set) var maximum = 0

    func start() {
        active += 1
        maximum = max(maximum, active)
    }

    func finish() { active -= 1 }
}

@Suite("List image load limiter")
struct ListImageLoadLimiterTests {
    @Test func capsConcurrentWorkAndReturnsAllPermits() async {
        let limiter = ListImageLoadLimiter()
        let usage = PermitUsage()

        let gate = ArticleRequestGate()
        let work = Task {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<20 {
                    group.addTask {
                        guard await limiter.acquire() else { return }
                        await usage.start()
                        await gate.wait()
                        await usage.finish()
                        await limiter.release()
                    }
                }
            }
        }
        await waitForLimiter { await usage.active == 10 }
        #expect(await limiter.activeCount == 10)
        await gate.release()
        await work.value

        #expect(await usage.maximum == 10)
        #expect(await usage.active == 0)
        #expect(await limiter.activeCount == 0)
        #expect(await limiter.waitingCount == 0)
        #expect(await limiter.acquire())
        await limiter.release()
        #expect(await limiter.activeCount == 0)
    }

    @Test func cancellationRemovesQueuedWaiterWithoutConsumingPermit() async {
        let limiter = ListImageLoadLimiter(limit: 2)
        #expect(await limiter.acquire())
        #expect(await limiter.acquire())

        let queued = Task { await limiter.acquire() }
        await waitForLimiter { await limiter.waitingCount == 1 }
        #expect(await limiter.waitingCount == 1)
        queued.cancel()
        #expect(await queued.value == false)
        #expect(await limiter.waitingCount == 0)
        #expect(await limiter.activeCount == 2)

        await limiter.release()
        #expect(await limiter.acquire())
        #expect(await limiter.activeCount == 2)
        await limiter.release()
        await limiter.release()
        #expect(await limiter.activeCount == 0)
    }

    @Test func visibleRequestsPassPrefetchAndPromotedRequestsKeepTheirPlace() async {
        let limiter = ListImageLoadLimiter(limit: 1)
        let order = PermitOrder()
        #expect(await limiter.acquire())
        let background = ListImageLoadLimiter.Request(priority: .prefetch)
        let promoted = ListImageLoadLimiter.Request(priority: .prefetch)
        let visible = ListImageLoadLimiter.Request(priority: .visible)
        let requests = [("background", background), ("promoted", promoted), ("visible", visible)]
        var tasks: [Task<Void, Never>] = []
        for (index, (name, request)) in requests.enumerated() {
            tasks.append(Task {
                guard await limiter.acquire(request) else { return }
                await order.append(name)
                await limiter.release()
            })
            await waitForLimiter { await limiter.waitingCount == index + 1 }
        }
        promoted.promoteToVisible()
        await limiter.release()
        for task in tasks { await task.value }
        #expect(await order.names == ["promoted", "visible", "background"])
        #expect(await limiter.activeCount == 0)
        #expect(await limiter.waitingCount == 0)
    }

    @Test func cancelledCallerDoesNotTakeAvailablePermit() async {
        let limiter = ListImageLoadLimiter(limit: 1)
        let gate = ArticleRequestGate()
        let task = Task {
            await gate.wait()
            return await limiter.acquire()
        }
        task.cancel()
        await gate.release()
        #expect(await task.value == false)
        #expect(await limiter.activeCount == 0)
    }

    private func waitForLimiter(_ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out waiting for limiter")
    }
}

private actor PermitOrder {
    private(set) var names: [String] = []
    func append(_ name: String) { names.append(name) }
}
