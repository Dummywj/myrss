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
        let limiter = ListImageLoadLimiter(limit: 2)
        let usage = PermitUsage()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    guard await limiter.acquire() else { return }
                    await usage.start()
                    try? await Task.sleep(for: .milliseconds(2))
                    await usage.finish()
                    await limiter.release()
                }
            }
        }

        #expect(await usage.maximum <= 2)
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
        for _ in 0..<100 where await limiter.waitingCount == 0 { await Task.yield() }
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
}
