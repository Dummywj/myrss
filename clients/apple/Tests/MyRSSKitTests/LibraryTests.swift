import Foundation
import Testing
@testable import MyRSSKit
#if os(macOS)
@testable import MyRSSUI
#endif

// Test-only JSON fixtures. Production views never use these values.
func subscriptionJSON(id: String = "sub-1", title: String = "测试源", group: String? = "group-1",
                      paused: Bool = false, managed: Bool? = nil) -> String {
    var value: [String: Any] = [
        "id": id, "feed_id": "feed-1", "feed_url": "https://feed.test/rss", "display_title": title,
        "group_id": group as Any? ?? NSNull(), "paused": paused, "unread_count": 8,
        "refresh_status": "ok", "last_attempt_at": NSNull(), "last_success_at": NSNull(),
        "next_refresh_at": "2026-11-03T03:00:00Z", "last_error": NSNull(),
    ]
    value["managed"] = managed
    return String(data: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8)!
}

let testGroupsJSON = #"{"items":[{"id":"group-1","name":"技术","parent_id":null}],"next_cursor":null}"#

func jobJSON(id: String = "job-1", status: String, poll: Int? = 2, type: String = "refresh", result: String = "{}") -> String {
    #"{"id":"\#(id)","type":"\#(type)","trigger":"manual","status":"\#(status)","progress":{"total":2,"completed":1,"succeeded":1,"failed":0},"result":\#(result),"error":null,"created_at":"2026-11-02T08:00:00Z","started_at":null,"finished_at":null,"poll_after_seconds":\#(poll.map(String.init) ?? "null")}"#
}

@Suite("Library endpoints and state")
@MainActor
struct LibraryTests {
    @Test(arguments: [nil, false, true] as [Bool?])
    func managedFlagDefaultsAndSurvivesSnapshotEncoding(managed: Bool?) throws {
        let groupFields = managed.map { #","managed":\#($0)"# } ?? ""
        let group = try JSONCoding.decoder().decode(
            FeedGroup.self, from: Data(#"{"id":"group-1","name":"技术"\#(groupFields)}"#.utf8))
        let subscription = try JSONCoding.decoder().decode(
            Subscription.self, from: Data(subscriptionJSON(managed: managed).utf8))
        #expect(group.managed == (managed ?? false))
        #expect(subscription.managed == (managed ?? false))

        let snapshot = LibrarySnapshot(groups: [group], subscriptions: [subscription])
        let data = try JSONCoding.encoder().encode(snapshot)
        let decoded = try JSONCoding.decoder().decode(LibrarySnapshot.self, from: data)
        #expect(decoded.groups == [group])
        #expect(decoded.subscriptions == [subscription])
    }

    @Test func moveSubscriptionPatchesOnlyGroupAndPersistsServerSnapshot() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                return json(200, subscriptionJSON(group: body == #"{"group_id":"group-1"}"# ? "group-1" : nil))
            }
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            return json(200, "{\"items\":[\(subscriptionJSON(group: nil))],\"next_cursor\":null}")
        }
        defer { fixture.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineStore(directory: directory)
        let model = LibraryModel(client: fixture.client, offlineStore: store)
        await model.load()

        #expect(await model.moveSubscription(id: "sub-1", toGroupId: "group-1"))
        #expect(model.subscriptions.first?.groupId == "group-1")
        #expect(await store.loadLibrarySnapshot()?.subscriptions == model.subscriptions)
        #expect(await model.moveSubscription(id: "sub-1", toGroupId: "group-1"))
        #expect(await model.moveSubscription(id: "sub-1", toGroupId: nil))
        #expect(model.subscriptions.first?.groupId == nil)
        #expect(await store.loadLibrarySnapshot()?.subscriptions == model.subscriptions)
        #expect(await model.moveSubscription(id: "sub-1", toGroupId: nil))

        let patches = fixture.requests.filter { $0.httpMethod == "PATCH" }
        #expect(patches.map { $0.url?.path } == Array(repeating: "/api/v1/subscriptions/sub-1", count: 2))
        #expect(patches.compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
                == [#"{"group_id":"group-1"}"#, #"{"group_id":null}"#])
    }

    @Test func moveSubscriptionRefusesManagedAndMissingResources() async {
        let fixture = HTTPFixture { request in
            if request.url?.path == "/api/v1/groups" {
                return json(200, #"{"items":[{"id":"system","name":"GitHub 热门","managed":true},{"id":"user","name":"技术"}]}"#)
            }
            let ordinary = subscriptionJSON(group: nil)
            let managed = subscriptionJSON(id: "managed-sub", group: "system", managed: true)
            return json(200, "{\"items\":[\(ordinary),\(managed)]}")
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()

        #expect(!(await model.moveSubscription(id: "managed-sub", toGroupId: "user")))
        #expect(!(await model.moveSubscription(id: "managed-sub", toGroupId: nil)))
        #expect(!(await model.moveSubscription(id: "sub-1", toGroupId: "system")))
        #expect(!(await model.moveSubscription(id: "sub-1", toGroupId: "missing")))
        #expect(!(await model.moveSubscription(id: "missing", toGroupId: "user")))
        #expect(fixture.requests.map(\.httpMethod) == ["GET", "GET"])
        #expect(model.subscriptions.map(\.groupId) == [nil, "system"])
    }

    @Test func createdGroupCanBeUsedToRetryAFailedMove() async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/groups"):
                return json(200, testGroupsJSON)
            case ("POST", "/api/v1/groups"):
                return json(201, #"{"id":"created","name":"服务端分组"}"#)
            case ("PATCH", "/api/v1/subscriptions/sub-1"):
                if attempts.next() == 1 { return json(409, problem(409, code: "conflict", detail: "conflict")) }
                return json(200, subscriptionJSON(group: "created"))
            default:
                return json(200, "{\"items\":[\(subscriptionJSON(group: nil))]}")
            }
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()

        let group = try #require(await model.createGroup(name: "分组", parentId: nil))
        #expect(!(await model.moveSubscription(id: "sub-1", toGroupId: group.id)))
        #expect(model.groups.contains(group) && model.subscriptions.first?.groupId == nil)
        #expect(await model.moveSubscription(id: "sub-1", toGroupId: group.id))
        #expect(model.subscriptions.first?.groupId == group.id)
        #expect(fixture.requests.map(\.httpMethod) == ["GET", "GET", "POST", "PATCH", "PATCH"])
    }

    #if os(macOS)
    @Test func subscriptionDragPayloadRequiresPrefixAndID() {
        #expect(SubscriptionDragPayload.encode(id: "sub-1") == "myrss-subscription:sub-1")
        #expect(SubscriptionDragPayload.subscriptionId(from: "myrss-subscription:sub-1") == "sub-1")
        #expect(SubscriptionDragPayload.subscriptionId(from: "myrss-subscription:") == nil)
        #expect(SubscriptionDragPayload.subscriptionId(from: "sub-1") == nil)
        #expect(SubscriptionDragPayload.subscriptionId(from: "text myrss-subscription:sub-1") == nil)
    }
    #endif

    @Test func subscriptionsFollowEveryCursorAndKeepFilters() async throws {
        let fixture = HTTPFixture { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(query.contains(URLQueryItem(name: "group_id", value: "group-1")))
            #expect(query.contains(URLQueryItem(name: "paused", value: "false")))
            #expect(query.contains(URLQueryItem(name: "limit", value: "200")))
            if query.contains(URLQueryItem(name: "cursor", value: "next +/=")) {
                return json(200, "{\"items\":[\(subscriptionJSON(id: "sub-2"))],\"next_cursor\":null}")
            }
            return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":\"next +/=\"}")
        }
        defer { fixture.close() }
        let items = try await fixture.client.allSubscriptions(groupId: "group-1", paused: false)
        #expect(items.map(\.id) == ["sub-1", "sub-2"])
        #expect(fixture.requests.count == 2)
    }

    @Test func partialFailurePreservesPagesAndModelCanRetry() async {
        let pages = RequestCounter()
        let fixture = HTTPFixture { request in
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            let attempt = pages.next()
            if attempt == 2 { return json(503, problem(503, code: "unavailable", detail: "稍后重试")) }
            if attempt == 1 { return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":\"page2\"}") }
            return json(200, "{\"items\":[\(subscriptionJSON()),\(subscriptionJSON(id: "sub-2"))],\"next_cursor\":null}")
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()
        #expect(model.subscriptions.map(\.id) == ["sub-1"])
        #expect(model.isIncomplete)
        #expect(model.message?.contains("稍后重试") == true)
        #expect(!model.isLoading)
        await model.load()
        #expect(model.subscriptions.count == 2)
        #expect(!model.isIncomplete)
        #expect(model.message == nil)
    }

    @Test func deletingNonemptyGroupKeepsSnapshot() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "DELETE" { return json(409, problem(409, code: "group_not_empty", detail: "not empty")) }
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()
        let groups = model.groups
        let subscriptions = model.subscriptions
        #expect(await model.deleteGroup(id: "group-1") == false)
        #expect(model.groups == groups)
        #expect(model.subscriptions == subscriptions)
        #expect(model.message?.contains("分组不为空") == true)
    }

    @Test func patchesContainOnlyChangedFieldsAndCommitServerResponse() async throws {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                if request.url?.path.contains("subscriptions") == true {
                    return json(200, subscriptionJSON(title: "服务端名称", group: nil))
                }
                return json(200, #"{"id":"group-1","name":"技术","parent_id":"other"}"#)
            }
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()
        #expect(await model.updateSubscription(id: "sub-1", title: "测试源", groupId: nil, paused: false))
        #expect(model.subscriptions.first?.displayTitle == "服务端名称")
        #expect(model.subscriptions.first?.groupId == nil)
        #expect(await model.updateGroup(id: "group-1", name: "技术", parentId: "other"))
        let patches = fixture.requests.filter { $0.httpMethod == "PATCH" }
        let subBody = try #require(patches.first?.httpBody)
        #expect(String(data: subBody, encoding: .utf8) == #"{"group_id":null}"#)
        let groupBody = try #require(patches.last?.httpBody)
        #expect(String(data: groupBody, encoding: .utf8) == #"{"parent_id":"other"}"#)
    }

    @Test func duplicateSubscriptionIncludesExistingId() async {
        let fixture = HTTPFixture { _ in
            json(409, #"{"code":"subscription_exists","status":409,"subscription_id":"existing-sub","detail":"already exists"}"#)
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        #expect(await model.addSubscription(feedURL: "https://feed.test/rss", title: "", groupId: nil) == nil)
        #expect(model.duplicateSubscriptionId == "existing-sub")
        #expect(model.message?.contains("已存在") == true)
        #expect(model.subscriptions.isEmpty)
    }

    @Test func failedPatchKeepsOriginalAndCycleMessage() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(409, problem(409, code: "group_cycle", detail: "cycle")) }
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            return json(200, #"{"items":[],"next_cursor":null}"#)
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        await model.load()
        let before = model.groups
        #expect(await model.updateGroup(id: "group-1", name: "技术", parentId: "group-1") == false)
        #expect(model.groups == before)
        #expect(model.message?.contains("自身或其子分组") == true)
    }

    @Test(arguments: [true, false])
    func absentInitialRefreshDoesNotPoll(explicitNull: Bool) async throws {
        let fixture = HTTPFixture { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/api/v1/subscriptions")
            let base = subscriptionJSON(group: nil)
            return json(201, explicitNull ? String(base.dropLast()) + #","initial_refresh_job_id":null}"# : base)
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let jobs = JobsModel(client: fixture.client, library: library)
        defer { jobs.stopAll() }
        let created = try #require(await library.addSubscription(feedURL: "https://feed.test/rss", title: "", groupId: nil))
        #expect(created.initialRefreshJobId == nil)
        jobs.trackInitialRefresh(id: created.initialRefreshJobId)
        await Task.yield()
        #expect(jobs.jobIds.isEmpty && jobs.poller.states.isEmpty)
        #expect(fixture.requests.count == 1)
    }

    @Test func createsAndDeletesUseReturnedResources() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "DELETE" { return (204, [:], Data()) }
            if request.url?.path == "/api/v1/groups" { return json(201, #"{"id":"new-group","name":"服务端分组","parent_id":null}"#) }
            let subscription = subscriptionJSON(group: nil)
            return json(201, String(subscription.dropLast()) + #","initial_refresh_job_id":"initial-job"}"#)
        }
        defer { fixture.close() }
        let model = LibraryModel(client: fixture.client)
        #expect(await model.addGroup(name: "分组", parentId: nil))
        #expect(model.groups.first?.name == "服务端分组")
        let created = await model.addSubscription(feedURL: "https://feed.test/rss", title: "", groupId: nil)
        #expect(created?.initialRefreshJobId == "initial-job")
        #expect(model.subscriptions.first == created?.subscription)
        #expect(await model.deleteSubscription(id: "sub-1"))
        #expect(await model.deleteGroup(id: "new-group"))
        #expect(model.subscriptions.isEmpty && model.groups.isEmpty)
    }
}
