import Foundation
import Testing
@testable import MyRSSKit
#if os(macOS)
@testable import MyRSSMacUI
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
    @Test func cancelledLoadDoesNotPublishCompleteSnapshotForSelectionValidation() async {
        let gate = ArticleRequestGate()
        let reads = RequestCounter()
        let fixture = ArticleHTTPFixture { request in
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            if reads.next() == 1 { await gate.wait() }
            return json(200, "{\"items\":[\(subscriptionJSON())],\"next_cursor\":null}")
        }
        defer { fixture.close() }
        let library = LibraryModel(client: fixture.client)
        let first = Task { await library.load() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        first.cancel()
        await first.value
        #expect(library.completeLoadRevision == nil && !library.isLoading)
        await library.load()
        await gate.release()
        #expect(library.completeLoadRevision != nil && library.subscriptions.count == 1)
    }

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

    @Test func batchMoveFiltersIDsPreservesOrderAndPersistsSnapshot() async {
        let groups = #"{"items":[{"id":"system","name":"GitHub 热门","managed":true},{"id":"user","name":"技术"}]}"#
        let subscriptions = [
            subscriptionJSON(id: "first", group: nil),
            subscriptionJSON(id: "second", group: nil),
            subscriptionJSON(id: "already", group: "user"),
            subscriptionJSON(id: "managed", group: "system", managed: true),
        ].joined(separator: ",")
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH", let id = request.url?.lastPathComponent {
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                return json(200, subscriptionJSON(id: id, group: body == #"{"group_id":"user"}"# ? "user" : nil))
            }
            if request.url?.path == "/api/v1/groups" { return json(200, groups) }
            return json(200, "{\"items\":[\(subscriptions)]}")
        }
        defer { fixture.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineStore(directory: directory)
        let model = LibraryModel(client: fixture.client, offlineStore: store)
        await model.load()

        #expect(!(await model.moveSubscriptions(ids: ["first", "second"], toGroupId: "system")))
        fixture.client.requests.isOnline = false
        #expect(!(await model.moveSubscriptions(ids: ["first"], toGroupId: "user")))
        fixture.client.requests.isOnline = true
        #expect(await model.moveSubscriptions(ids: ["second", "managed", "first", "second", "missing", "already"],
                                             toGroupId: "user"))
        #expect(model.subscriptions.map(\.groupId) == ["user", "user", "user", "system"])
        #expect(await model.moveSubscriptions(ids: ["first", "second"], toGroupId: nil))
        #expect(model.subscriptions.map(\.groupId) == [nil, nil, "user", "system"])
        #expect(await store.loadLibrarySnapshot()?.subscriptions == model.subscriptions)

        let patches = fixture.requests.filter { $0.httpMethod == "PATCH" }
        #expect(patches.compactMap { $0.url?.lastPathComponent } == ["second", "first", "first", "second"])
        #expect(patches.compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
                == [#"{"group_id":"user"}"#, #"{"group_id":"user"}"#, #"{"group_id":null}"#, #"{"group_id":null}"#])
    }

    @Test func batchMovePersistsSuccessfulPatchesAndSurfacesFailure() async {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH", let id = request.url?.lastPathComponent {
                if id == "fails" { return json(409, problem(409, code: "conflict", detail: "Move failed")) }
                return json(200, subscriptionJSON(id: id, group: "group-1"))
            }
            if request.url?.path == "/api/v1/groups" { return json(200, testGroupsJSON) }
            let subs = ["first", "fails", "last"].map { subscriptionJSON(id: $0, group: nil) }.joined(separator: ",")
            return json(200, "{\"items\":[\(subs)]}")
        }
        defer { fixture.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineStore(directory: directory)
        let model = LibraryModel(client: fixture.client, offlineStore: store)
        await model.load()

        #expect(!(await model.moveSubscriptions(ids: ["first", "fails", "last"], toGroupId: "group-1")))
        #expect(model.message?.contains("Move failed") == true)
        #expect(model.subscriptions.map(\.groupId) == ["group-1", nil, "group-1"])
        #expect(await store.loadLibrarySnapshot()?.subscriptions == model.subscriptions)
        #expect(!model.isMutating)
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
    @Test func sidebarSubscriptionIconsAlignWithParentGroupIcons() {
        #expect(SidebarMetrics.subscriptionLeadingInset(depth: 0) == 0)

        for depth in 1...8 {
            #expect(SidebarMetrics.subscriptionIconLeading(depth: depth)
                    == SidebarMetrics.groupIconLeading(depth: depth - 1))
        }
    }

    @Test func subscriptionDragPayloadRequiresPrefixAndID() {
        #expect(SubscriptionDragPayload.encode(id: "sub-1") == "myrss-subscription:sub-1")
        #expect(SubscriptionDragPayload.subscriptionId(from: "myrss-subscription:sub-1") == "sub-1")
        #expect(SubscriptionDragPayload.subscriptionId(from: "myrss-subscription:") == nil)
        #expect(SubscriptionDragPayload.subscriptionId(from: "sub-1") == nil)
        #expect(SubscriptionDragPayload.subscriptionId(from: "text myrss-subscription:sub-1") == nil)
    }

    @Test func subscriptionDragPayloadRoundTripsSingleAndMultipleOpaqueIDs() {
        let ids = ["sub-2", "中文,:\"sub\""]
        #expect(SubscriptionDragPayload.encode(ids: ["sub-1"]) == SubscriptionDragPayload.encode(id: "sub-1"))
        #expect(SubscriptionDragPayload.subscriptionIDs(from: SubscriptionDragPayload.encode(id: "sub-1")) == ["sub-1"])
        #expect(SubscriptionDragPayload.subscriptionIDs(from: SubscriptionDragPayload.encode(ids: ids)) == ids)
        #expect(SubscriptionDragPayload.subscriptionIDs(from: #"myrss-subscriptions:[""]"#) == nil)
        #expect(SubscriptionDragPayload.subscriptionIDs(from: "myrss-subscriptions:[]") == nil)
    }
    #endif

    @Test func flatSidebarRowsFollowExpandedTreeAndChangeIdentityWhenMoved() throws {
        let groups = [
            FeedGroup(id: "closed", name: "Zebra", parentId: nil),
            FeedGroup(id: "root", name: "Apple", parentId: nil),
            FeedGroup(id: "nested", name: "Books", parentId: "root"),
            FeedGroup(id: "hidden", name: "Hidden", parentId: "closed"),
        ]
        let grouped = try makeSubscription(id: "grouped", group: "root")
        let nested = try makeSubscription(id: "nested", group: "nested")
        let hidden = try makeSubscription(id: "invisible", group: "closed")
        let ungrouped = try makeSubscription(id: "moving", group: nil)
        let subscriptions = [grouped, nested, hidden, ungrouped]
        let expanded: Set<String> = ["root", "nested"]
        let rows = SidebarRowBuilder.rows(groups: groups, subscriptions: subscriptions, expandedGroupIDs: expanded)
        #expect(rows.map(\.id) == [
            .group("root"), .group("nested"), .subscription(parentID: "nested", id: "nested"),
            .subscription(parentID: "root", id: "grouped"), .group("closed"), .subscription(parentID: nil, id: "moving"),
        ])
        #expect(rows.map(\.depth) == [0, 1, 2, 1, 0, 0])
        #expect(Set(rows.map(\.id)).count == rows.count)

        let moved = try makeSubscription(id: ungrouped.id, group: "root")
        let after = SidebarRowBuilder.rows(groups: groups, subscriptions: [grouped, nested, hidden, moved],
                                           expandedGroupIDs: expanded)
        #expect(after.map(\.id) == [
            .group("root"), .group("nested"), .subscription(parentID: "nested", id: "nested"),
            .subscription(parentID: "root", id: "grouped"), .subscription(parentID: "root", id: "moving"), .group("closed"),
        ])
        #expect(Set(after.map(\.id)).count == after.count)
        #expect(!after.contains { $0.id == rows.last?.id })
    }

    @Test func shiftSelectionUsesVisibleOrdinaryOrderInBothDirections() throws {
        let subscriptions = try [
            makeSubscription(id: "first", group: nil),
            makeSubscription(id: "managed", group: nil, managed: true),
            makeSubscription(id: "second", group: nil),
            makeSubscription(id: "third", group: nil),
        ]
        let rows = SidebarRowBuilder.rows(groups: [], subscriptions: subscriptions, expandedGroupIDs: [])
        let ordinary = SidebarRow.ordinarySubscriptionIDs(in: rows)
        var selection = SidebarMultiSelection()

        selection.shiftClick(subscriptionID: "third", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        #expect(selection.selectedSubscriptionIDs == ["first", "second", "third"])
        #expect(selection.anchorSubscriptionID == "first")

        selection.normalClick(subscriptionID: "third")
        selection.shiftClick(subscriptionID: "second", visibleOrdinaryIDs: ordinary, currentSubscriptionID: nil)
        #expect(selection.selectedSubscriptionIDs == ["second", "third"])
        #expect(selection.anchorSubscriptionID == "third")

        selection.clear()
        selection.shiftClick(subscriptionID: "second", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "managed")
        #expect(selection.selectedSubscriptionIDs == ["second"])
        #expect(selection.anchorSubscriptionID == "second")
    }

    @Test func commandSelectionSeedsActiveSubscriptionAndTracksToggleAnchor() {
        let ordinary = ["first", "second", "third"]
        var selection = SidebarMultiSelection()
        selection.normalClick(subscriptionID: "first")
        selection.commandClick(subscriptionID: "second", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        #expect(selection.selectedSubscriptionIDs == ["first", "second"])
        #expect(selection.anchorSubscriptionID == "second")
        selection.commandClick(subscriptionID: "first", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        #expect(selection.selectedSubscriptionIDs == ["second"])
        #expect(selection.anchorSubscriptionID == "first")
        selection.commandClick(subscriptionID: "second", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        selection.commandClick(subscriptionID: "third", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        #expect(selection.selectedSubscriptionIDs == ["third"])
        #expect(selection.anchorSubscriptionID == "third")
        selection.commandClick(subscriptionID: "managed", visibleOrdinaryIDs: ordinary, currentSubscriptionID: "first")
        #expect(selection.selectedSubscriptionIDs == ["third"])
        selection.retainVisibleSubscriptions(["second"])
        #expect(selection.selectedSubscriptionIDs.isEmpty)
        #expect(selection.anchorSubscriptionID == nil)
    }

    private func makeSubscription(id: String, group: String?, managed: Bool = false) throws -> Subscription {
        try JSONCoding.decoder().decode(Subscription.self, from: Data(subscriptionJSON(id: id, group: group, managed: managed).utf8))
    }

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
        #expect(model.message == nil && fixture.client.requests.prefersCachedContent)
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
