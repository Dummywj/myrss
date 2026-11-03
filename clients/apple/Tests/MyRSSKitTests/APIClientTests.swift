import Foundation
import Testing
@testable import MyRSSKit

@Suite("URLSession API behavior")
struct APIClientTests {
    @Test func authenticatedAndHealthRequests() async throws {
        let fixture = HTTPFixture { request in
            switch request.url?.path {
            case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"opaque:user/1"}"#)
            default: throw URLError(.badURL)
            }
        }
        defer { fixture.close() }
        let report = try await fixture.client.checkConnection()
        #expect(report == ConnectionReport(live: true, ready: true, userId: "opaque:user/1"))
        #expect(fixture.requests.map { $0.url?.path } == ["/health/live", "/health/ready", "/api/v1/me"])
        #expect(fixture.requests.prefix(2).allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        #expect(fixture.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    }

    @Test func keyedPostRetriesWithTheSameKeyAndBody() async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(.networkConnectionLost) }
            return json(202, #"{"id":"job-test","type":"opml_import","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let key = IdempotencyKey.make()
        let request = APIRequest(.post, "/api/v1/imports/opml", body: Data("{}".utf8),
                                 contentType: "application/json", idempotencyKey: key)
        let job: JobRef = try await fixture.client.send(request)
        #expect(job.id == "job-test")
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.allSatisfy { $0.httpMethod == "POST" })
        #expect(fixture.requests.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == key })
        #expect(fixture.requests.allSatisfy { $0.httpBody == Data("{}".utf8) })
        #expect(IdempotencyKey.make() != key)
    }

    @Test func unkeyedPostDoesNotRetry() async {
        let fixture = HTTPFixture { _ in throw URLError(.networkConnectionLost) }
        defer { fixture.close() }
        await #expect(throws: APIError.offline) {
            let _: APIResponse = try await fixture.client.send(APIRequest(.post, "/api/v1/imports/opml"))
        }
        #expect(fixture.requests.count == 1)
        #expect(fixture.requests.first?.value(forHTTPHeaderField: "Idempotency-Key") == nil)
    }

    @Test func getRetriesAfterNetworkFailure() async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(.timedOut) }
            return json(200, #"{"id":"user-test"}"#)
        }
        defer { fixture.close() }
        let me = try await fixture.client.me()
        #expect(me.id == "user-test")
        #expect(fixture.requests.count == 2)
    }

    @Test func retriesStopAtConfiguredLimit() async {
        let fixture = HTTPFixture { _ in throw URLError(.timedOut) }
        defer { fixture.close() }
        await #expect(throws: APIError.timedOut) { try await fixture.client.me() }
        #expect(fixture.requests.count == 2)
    }

    @Test func http500DoesNotRetry() async {
        let fixture = HTTPFixture { _ in json(500, problem(500, code: "internal_error", detail: "暂不可用")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.me()
            Issue.record("Expected HTTP 500")
        } catch let error as APIError {
            #expect(error.status == 500)
            #expect(error.code == "internal_error")
        } catch { Issue.record(error) }
        #expect(fixture.requests.count == 1)
    }

    @Test func urlSessionCancellationIsMapped() async {
        let fixture = HTTPFixture { _ in throw URLError(.cancelled) }
        defer { fixture.close() }
        await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        #expect(fixture.requests.count == 1)
    }

    @Test func alreadyCancelledTaskMakesNoRequest() async {
        let fixture = HTTPFixture { _ in json(200, #"{"id":"user-test"}"#) }
        defer { fixture.close() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        }
        _ = await task.value
        #expect(fixture.requests.isEmpty)
    }

    @Test func cancellationStopsRetryBackoff() async {
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let fixture = HTTPFixture(retryBaseDelay: .seconds(30)) { _ in
            signal.yield(())
            throw URLError(.timedOut)
        }
        defer { signal.finish(); fixture.close() }
        let task = Task {
            await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        }
        for await _ in started { break }
        task.cancel()
        _ = await task.value
        #expect(fixture.requests.count == 1)
    }
}
