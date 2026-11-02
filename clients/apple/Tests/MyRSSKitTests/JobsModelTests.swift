import Foundation
import Testing
@testable import MyRSSKit

@Suite("Tracked imports and refresh operations")
@MainActor
struct JobsModelTests {
    @Test func retriesReuseKeyAndNewOperationsGenerateNewKeys() async throws {
        let posts = RequestCounter()
        let fixture = HTTPFixture { request in
            #expect(request.httpMethod == "POST")
            let count = posts.next()
            if count <= 2 { throw URLError(.networkConnectionLost) }
            return json(202, #"{"id":"job-\#(count)","type":"refresh","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        #expect(await model.refresh() == nil)
        #expect(model.canRetrySubmission)
        let first = await model.retrySubmission()
        #expect(first != nil)
        #expect(!model.canRetrySubmission)
        #expect(await model.refresh(subscriptionIds: ["sub-1"]) != nil)
        let keys = fixture.requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        #expect(keys.count == 4)
        #expect(keys[0] != nil && keys[0] == keys[1] && keys[1] == keys[2])
        #expect(keys[2] != keys[3])
        #expect(fixture.requests.prefix(3).allSatisfy { $0.httpBody == Data("{}".utf8) })
    }

    @Test func rateLimitedSubmissionDisablesRetryUntilDeadlineAndKeepsKey() async throws {
        let attempts = RequestCounter()
        let clock = TestClock()
        let control = RequestControl(now: { clock.now() })
        let fixture = HTTPFixture(requests: control) { _ in
            if attempts.next() == 1 {
                return json(429, problem(429, code: "rate_limited", detail: "稍后重试"), headers: ["Retry-After": "19"])
            }
            return json(202, #"{"id":"job-1","type":"refresh","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        #expect(await model.refresh() == nil)
        #expect(!model.canRetrySubmission)
        #expect(model.retryRemainingSeconds == 19)
        #expect(await model.retrySubmission() == nil)
        #expect(fixture.requests.count == 1)
        clock.advance(18.2)
        #expect(model.retryRemainingSeconds == 1)
        #expect(!model.canRetrySubmission)
        clock.advance(0.8)
        #expect(model.retryRemainingSeconds == 0)
        #expect(model.canRetrySubmission)
        #expect(await model.retrySubmission() != nil)
        try #require(fixture.requests.count == 2)
        #expect(fixture.requests[0].value(forHTTPHeaderField: "Idempotency-Key") == fixture.requests[1].value(forHTTPHeaderField: "Idempotency-Key"))
    }

    @Test func importModelUsesNewKeyForEachUserOperation() async {
        let posts = RequestCounter()
        let fixture = HTTPFixture { _ in
            json(202, #"{"id":"import-\#(posts.next())","type":"opml_import","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        #expect(await model.importOPML(data: Data("<opml/>".utf8), filename: "one.opml") != nil)
        #expect(await model.importOPML(data: Data("<opml/>".utf8), filename: "two.opml") != nil)
        let keys = fixture.requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        #expect(keys.count == 2 && keys[0] != nil && keys[1] != nil && keys[0] != keys[1])
    }

    @Test func restartingAcceptedJobPreservesTargetButUsesNewOperationKey() async throws {
        let posts = RequestCounter()
        let fixture = HTTPFixture { _ in
            json(202, #"{"id":"job-\#(posts.next())","type":"refresh","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        let first = try #require(await model.refresh(subscriptionIds: ["sub-1"]))
        #expect(await model.restartJob(id: first.id) != nil)
        try #require(fixture.requests.count == 2)
        #expect(fixture.requests[0].httpBody == fixture.requests[1].httpBody)
        #expect(fixture.requests[0].value(forHTTPHeaderField: "Idempotency-Key") != fixture.requests[1].value(forHTTPHeaderField: "Idempotency-Key"))
    }

    @Test func completedImportTracksFirstRefreshReloadsAndLoadsPaginatedFailures() async throws {
        let fixture = HTTPFixture { request in
            switch request.url?.path {
            case "/api/v1/imports/opml":
                return json(202, #"{"id":"import-1","type":"opml_import","status":"queued","poll_after_seconds":2}"#)
            case "/api/v1/jobs/import-1":
                return json(200, jobJSON(id: "import-1", status: "partial_failed", type: "opml_import",
                                         result: #"{"created":1,"existing":0,"duplicates":0,"invalid":1,"refresh_job_id":"refresh-first"}"#))
            case "/api/v1/jobs/refresh-first":
                return json(200, jobJSON(id: "refresh-first", status: "succeeded"))
            case "/api/v1/groups": return json(200, testGroupsJSON)
            case "/api/v1/subscriptions": return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
            case "/api/v1/jobs/import-1/items":
                if request.url?.query?.contains("cursor=") == true {
                    return json(200, #"{"items":[{"id":"item-2","subscription_id":null,"source_index":1,"status":"failed","outcome":"invalid","new_articles":0,"error":{"code":"invalid_feed","message":"无效订阅地址"}}],"next_cursor":null}"#)
                }
                return json(200, #"{"items":[{"id":"item-1","subscription_id":"sub-1","source_index":0,"status":"succeeded","outcome":"created","new_articles":0,"error":null}],"next_cursor":"items-page2"}"#)
            case "/api/v1/jobs/refresh-first/items": return json(200, #"{"items":[],"next_cursor":null}"#)
            default: Issue.record("Unexpected endpoint"); return json(404, "{}")
            }
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in await Task.yield(); try Task.checkCancellation() })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        let reference = try #require(await model.importOPML(data: Data("<opml/>".utf8), filename: "test.opml"))
        await model.track(reference).value
        await model.track(JobRef(id: "refresh-first", type: .refresh)).value
        #expect(model.jobIds.contains("refresh-first"))
        #expect(library.subscriptions.map(\.id) == ["sub-1"])
        #expect(poller.states["import-1"]?.items.count == 2)
        #expect(poller.states["import-1"]?.failedItems.first?.error?.message == "无效订阅地址")
        #expect(poller.states["refresh-first"]?.isTerminal == true)
        // A newer library load supersedes an older in-flight one, so the exact count is timing-dependent.
        #expect(fixture.requests.filter { $0.url?.path == "/api/v1/subscriptions" }.count >= 1)
    }

    @Test func jobItemPageFailureRetainsSuccessfulPages() async {
        let fixture = HTTPFixture { request in
            if request.url?.query?.contains("cursor=") == true { return json(503, problem(503, code: "unavailable", detail: "子项暂不可用")) }
            return json(200, #"{"items":[{"id":"item-1","subscription_id":null,"source_index":0,"status":"failed","outcome":"invalid","new_articles":0,"error":{"code":"invalid_feed","message":"无效源"}}],"next_cursor":"next"}"#)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let poller = JobPoller(client: fixture.client, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        let model = JobsModel(client: fixture.client, library: library, poller: poller)
        defer { model.stopAll() }
        model.track(JobRef(id: "job-1", type: .opmlImport))
        model.stopAll()
        await model.loadItems(id: "job-1")
        #expect(poller.states["job-1"]?.items.count == 1)
        #expect(poller.states["job-1"]?.itemsMessage == "服务暂时不可用，请稍后重试。")
    }
}
