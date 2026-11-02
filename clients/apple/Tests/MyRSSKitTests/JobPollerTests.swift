import Foundation
import Testing
@testable import MyRSSKit

actor PollScript {
    var responses: [Result<Job, APIError>]
    private(set) var requests = 0
    private(set) var delays: [TimeInterval] = []

    init(_ responses: [Result<Job, APIError>]) { self.responses = responses }
    func fetch(_ id: String) throws -> Job {
        requests += 1
        guard !responses.isEmpty else { throw APIError.decoding("Unexpected extra poll") }
        return try responses.removeFirst().get()
    }
    func sleep(_ delay: TimeInterval) async throws {
        delays.append(delay)
        await Task.yield()
        try Task.checkCancellation()
    }
}

func testJob(status: String, poll: Int? = 2) throws -> Job {
    try JSONCoding.decoder().decode(Job.self, from: Data(jobJSON(status: status, poll: poll).utf8))
}

@Suite("Job polling lifecycle")
@MainActor
struct JobPollerTests {
    @Test func queuedRunningSucceededStopsAtKnownTerminal() async throws {
        let script = PollScript([
            .success(try testJob(status: "queued", poll: 3)),
            .success(try testJob(status: "running", poll: 4)),
            .success(try testJob(status: "succeeded")),
        ])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        var terminalCalls = 0
        await poller.start(JobRef(id: "job-1", type: .refresh, pollAfterSeconds: 7), onTerminal: { _ in terminalCalls += 1 }).value
        #expect(await script.delays == [7, 3, 4])
        #expect(await script.requests == 3)
        #expect(poller.states["job-1"]?.job?.status == .succeeded)
        #expect(poller.states["job-1"]?.isPolling == false)
        #expect(terminalCalls == 1)
        await poller.start(JobRef(id: "job-1", type: .refresh)).value
        #expect(await script.requests == 3)
    }

    @Test(arguments: ["partial_failed", "failed"])
    func otherTerminalStatesStop(status: String) async throws {
        let script = PollScript([.success(try testJob(status: status))])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        await poller.start(JobRef(id: "job-1", type: .refresh)).value
        #expect(await script.requests == 1)
        #expect(poller.states["job-1"]?.isTerminal == true)
    }

    @Test func unknownStatesAndMissingOrNonpositiveIntervalsKeepPolling() async throws {
        let script = PollScript([
            .success(try testJob(status: "future_state", poll: nil)),
            .success(try testJob(status: "running", poll: 0)),
            .success(try testJob(status: "running", poll: -1)),
            .success(try testJob(status: "succeeded")),
        ])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        await poller.start(JobRef(id: "job-1", type: .refresh, pollAfterSeconds: nil)).value
        #expect(await script.requests == 4)
        #expect(await script.delays == [2, 2, 2, 2])
        #expect(poller.states["job-1"]?.job?.status == .succeeded)
    }

    @Test func networkBackoffCapsAndResetsAfterRecovery() async throws {
        let script = PollScript([
            .failure(.offline), .failure(.timedOut), .failure(.offline),
            .failure(.offline), .failure(.offline), .failure(.offline),
            .success(try testJob(status: "running", poll: 5)), .failure(.offline),
            .success(try testJob(status: "succeeded")),
        ])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        await poller.start(JobRef(id: "job-1", type: .refresh, pollAfterSeconds: 1)).value
        #expect(await script.delays == [1, 2, 4, 8, 16, 30, 30, 5, 2])
        #expect(poller.states["job-1"]?.message == nil)
        #expect(poller.states["job-1"]?.job?.status == .succeeded)
    }

    @Test func rateLimitWaitsForRetryAfter() async throws {
        let script = PollScript([.failure(.rateLimited(retryAfter: 17, nil)), .success(try testJob(status: "succeeded"))])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        await poller.start(JobRef(id: "job-1", type: .refresh, pollAfterSeconds: 1)).value
        #expect(await script.delays == [1, 17])
        #expect(await script.requests == 2)
    }

    @Test func expiredJobStopsWithMessageAndLastSnapshot() async throws {
        let script = PollScript([.success(try testJob(status: "running")), .failure(.server(status: 404, nil))])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        await poller.start(JobRef(id: "job-1", type: .refresh)).value
        #expect(await script.requests == 2)
        #expect(poller.states["job-1"]?.job?.status == .running)
        #expect(poller.states["job-1"]?.message?.contains("已过期") == true)
        #expect(poller.states["job-1"]?.isPolling == false)
    }

    @Test func unauthorizedIsRoutedAndStops() async {
        let script = PollScript([.failure(.unauthorized(nil))])
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { try await script.sleep($0) })
        var routed: APIError?
        await poller.start(JobRef(id: "job-1", type: .refresh), onError: { routed = $0; return "令牌失效" }).value
        #expect(routed == .unauthorized(nil))
        #expect(await script.requests == 1)
        #expect(poller.states["job-1"]?.isPolling == false)
    }

    @Test func resumingUsesSnapshotDefaultInsteadOfOriginalReferenceInterval() async throws {
        let script = PollScript([.success(try testJob(status: "running", poll: nil)), .success(try testJob(status: "succeeded"))])
        let sleeps = RequestCounter()
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        defer { signal.finish() }
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { delay in
            try await script.sleep(delay)
            if sleeps.next() == 2 {
                signal.yield(())
                try await Task.sleep(for: .seconds(600))
            }
        })
        let reference = JobRef(id: "job-1", type: .refresh, pollAfterSeconds: 7)
        let first = poller.start(reference)
        for await _ in started { break }
        poller.cancel(id: "job-1")
        await first.value
        #expect(poller.states["job-1"]?.job?.status == .running)
        await poller.start(reference).value
        #expect(await script.delays == [7, 2, 2])
        #expect(await script.requests == 2)
    }

    @Test func duplicateStartReusesPollingAndCancellationPreventsRequest() async throws {
        let script = PollScript([.success(try testJob(status: "succeeded"))])
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let poller = JobPoller(fetch: { try await script.fetch($0) }, sleep: { delay in
            try await script.sleep(delay)
            signal.yield(())
            try await Task.sleep(for: .seconds(600))
        })
        defer { signal.finish() }
        let reference = JobRef(id: "job-1", type: .refresh)
        let first = poller.start(reference)
        let second = poller.start(reference)
        for await _ in started { break }
        poller.cancel(id: "job-1")
        await first.value
        await second.value
        #expect(await script.delays == [2])
        #expect(await script.requests == 0)
        #expect(poller.states["job-1"]?.isPolling == false)
    }
}
