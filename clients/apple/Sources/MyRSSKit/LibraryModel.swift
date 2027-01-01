import Foundation
import Observation

public struct GroupNode: Identifiable, Sendable {
    public let group: FeedGroup
    public let children: [GroupNode]
    public var id: String { group.id }
}

@MainActor
@Observable
public final class LibraryModel {
    public private(set) var groups: [FeedGroup] = []
    public private(set) var subscriptions: [Subscription] = []
    public private(set) var isLoading = false
    public private(set) var isMutating = false
    public private(set) var message: String?
    public private(set) var duplicateSubscriptionId: String?
    public private(set) var isIncomplete = false
    package private(set) var completeLoadRevision: UUID?

    @ObservationIgnored private let client: APIClient
    @ObservationIgnored private let offlineStore: OfflineStore?
    @ObservationIgnored private let errorMessage: (Error) -> String
    @ObservationIgnored private var loadRevision = UUID()

    public init(client: APIClient, offlineStore: OfflineStore? = nil, message: @escaping (Error) -> String = { $0.localizedDescription }) {
        self.client = client
        self.offlineStore = offlineStore
        errorMessage = message
    }

    public func hydrateFromOfflineStore() async {
        let revision = loadRevision
        guard groups.isEmpty, subscriptions.isEmpty, let snapshot = await offlineStore?.loadLibrarySnapshot(),
              loadRevision == revision, !Task.isCancelled else { return }
        groups = snapshot.groups; subscriptions = snapshot.subscriptions
    }

    public var unreadCount: Int { subscriptions.reduce(0) { $0 + $1.unreadCount } }

    public func adjustUnreadCount(subscriptionId: String, by delta: Int) {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscriptionId }) else { return }
        subscriptions[index].unreadCount = max(0, subscriptions[index].unreadCount + delta)
    }

    public var groupTree: [GroupNode] {
        func nodes(parent: String?, ancestors: Set<String>) -> [GroupNode] {
            groups.filter { $0.parentId == parent && !ancestors.contains($0.id) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { GroupNode(group: $0, children: nodes(parent: $0.id, ancestors: ancestors.union([$0.id]))) }
        }
        return nodes(parent: nil, ancestors: [])
    }

    public func descendants(of id: String) -> Set<String> {
        var result: Set<String> = [id]
        var changed = true
        while changed {
            let old = result.count
            for group in groups where group.parentId.map(result.contains) == true { result.insert(group.id) }
            changed = old != result.count
        }
        return result
    }

    public func subscriptions(in groupId: String?, includingDescendants: Bool = false) -> [Subscription] {
        if let groupId, includingDescendants {
            let ids = descendants(of: groupId)
            return subscriptions.filter { $0.groupId.map(ids.contains) == true }
        }
        return subscriptions.filter { $0.groupId == groupId }
    }

    /// Keep the previous snapshot while loading; commit a complete list or the loaded pages on failure.
    public func load() async {
        guard !Task.isCancelled else { return }
        let revision = UUID()
        loadRevision = revision
        isLoading = true
        clearMessage()
        defer { if loadRevision == revision { isLoading = false } }
        var groupMessage: String?
        var groupsUnavailable = false
        do {
            let loaded = try await client.groups()
            guard loadRevision == revision, !Task.isCancelled else { return }
            groups = loaded
        } catch {
            guard loadRevision == revision, !Task.isCancelled else { return }
            groupsUnavailable = (error as? APIError)?.isUnavailable == true
            if !groupsUnavailable { groupMessage = errorMessage(error) }
        }
        do {
            let loaded = try await client.allSubscriptions()
            guard loadRevision == revision, !Task.isCancelled else { return }
            subscriptions = loaded
            isIncomplete = groupsUnavailable
            message = groupMessage
            guard !groupsUnavailable else { return }
            if groupMessage == nil && client.requests.isOnline { completeLoadRevision = revision }
            await offlineStore?.saveLibrarySnapshot(LibrarySnapshot(groups: groups, subscriptions: subscriptions))
        } catch let failure as PaginationFailure<Subscription> {
            guard loadRevision == revision, !Task.isCancelled else { return }
            isIncomplete = true
            if failure.underlying.isUnavailable {
                // Do not replace a complete offline snapshot with just the first page.
                if subscriptions.isEmpty { subscriptions = failure.items }
                message = groupMessage
                return
            }
            if !failure.items.isEmpty { subscriptions = failure.items }
            message = [groupMessage, "订阅未完整加载：" + errorMessage(failure.underlying)]
                .compactMap { $0 }.joined(separator: "\n")
        } catch {
            guard loadRevision == revision, !Task.isCancelled else { return }
            isIncomplete = true
            message = (error as? APIError)?.isUnavailable == true ? groupMessage : errorMessage(error)
        }
    }

    public func clearMessage() { message = nil; duplicateSubscriptionId = nil }

    @discardableResult
    public func addSubscription(feedURL: String, title: String, groupId: String?) async -> SubscriptionCreated? {
        guard !isMutating else { return nil }
        isMutating = true
        clearMessage()
        defer { isMutating = false }
        do {
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let created = try await client.createSubscription(SubscriptionCreate(
                feedUrl: feedURL.trimmingCharacters(in: .whitespacesAndNewlines),
                displayTitle: title.isEmpty ? nil : title, groupId: groupId))
            upsert(created.subscription)
            await saveMutation()
            return created
        } catch {
            duplicateSubscriptionId = (error as? APIError)?.problem?.subscriptionId
            message = errorMessage(error)
            return nil
        }
    }

    @discardableResult
    public func updateSubscription(id: String, title: String, groupId: String?, paused: Bool) async -> Bool {
        guard let current = subscriptions.first(where: { $0.id == id }) else { return false }
        let patch = SubscriptionPatch(
            displayTitle: title == current.displayTitle ? .unchanged : .set(title),
            groupId: current.managed || groupId == current.groupId ? .unchanged : .set(groupId),
            paused: paused == current.paused ? .unchanged : .set(paused))
        return await updateSubscription(id: id, patch: patch)
    }

    public func moveSubscription(id: String, toGroupId groupId: String?) async -> Bool {
        guard let subscription = subscriptions.first(where: { $0.id == id }), !subscription.managed else { return false }
        if let groupId, !groups.contains(where: { $0.id == groupId && !$0.managed }) { return false }
        guard subscription.groupId != groupId else { return true }
        return await updateSubscription(id: id, patch: SubscriptionPatch(groupId: .set(groupId)))
    }

    @discardableResult
    public func moveSubscriptions(ids: [String], toGroupId groupId: String?) async -> Bool {
        guard client.requests.isOnline, !isMutating, !isManagedGroup(id: groupId),
              groupId == nil || groups.contains(where: { $0.id == groupId }) else { return false }
        let movableIDs = Set(subscriptions.filter { !$0.managed && $0.groupId != groupId }.map(\.id))
        var seen = Set<String>()
        let eligible = ids.filter { movableIDs.contains($0) && seen.insert($0).inserted }
        guard !eligible.isEmpty else { return true }

        isMutating = true
        clearMessage()
        var succeeded = false
        var firstError: Error?
        defer { isMutating = false }
        for id in eligible {
            do {
                try Task.checkCancellation()
                let updated = try await client.patchSubscription(id: id, SubscriptionPatch(groupId: .set(groupId)))
                // Discard refreshes started before this PATCH while the batch continues.
                invalidateLoad()
                upsert(updated)
                succeeded = true
            } catch {
                if firstError == nil { firstError = error }
                if Task.isCancelled || !client.requests.canRequest { break }
            }
        }
        if succeeded { await saveMutation() }
        if let firstError { message = errorMessage(firstError) }
        return firstError == nil
    }

    private func updateSubscription(id: String, patch: SubscriptionPatch) async -> Bool {
        guard !patch.isEmpty else { return true }
        return await mutate {
            let updated = try await self.client.patchSubscription(id: id, patch)
            self.upsert(updated)
        }
    }

    @discardableResult
    public func deleteSubscription(id: String) async -> Bool {
        await mutate {
            try await self.client.deleteSubscription(id: id)
            self.subscriptions.removeAll { $0.id == id }
        }
    }

    @discardableResult
    public func addGroup(name: String, parentId: String?) async -> Bool {
        await createGroup(name: name, parentId: parentId) != nil
    }

    public func createGroup(name: String, parentId: String?) async -> FeedGroup? {
        guard !isManagedGroup(id: parentId) else { return nil }
        var created: FeedGroup?
        let success = await mutate {
            let group = try await self.client.createGroup(GroupCreate(name: name, parentId: parentId))
            self.upsert(group)
            created = group
        }
        return success ? created : nil
    }

    @discardableResult
    public func updateGroup(id: String, name: String, parentId: String?) async -> Bool {
        guard let current = groups.first(where: { $0.id == id }), !current.managed else { return false }
        if parentId != current.parentId, isManagedGroup(id: parentId) { return false }
        let patch = GroupPatch(name: name == current.name ? .unchanged : .set(name),
                               parentId: parentId == current.parentId ? .unchanged : .set(parentId))
        guard !patch.isEmpty else { return true }
        return await mutate {
            let updated = try await self.client.patchGroup(id: id, patch)
            self.upsert(updated)
        }
    }

    @discardableResult
    public func deleteGroup(id: String) async -> Bool {
        guard !isManagedGroup(id: id) else { return false }
        return await mutate {
            try await self.client.deleteGroup(id: id)
            self.groups.removeAll { $0.id == id }
        }
    }

    private func isManagedGroup(id: String?) -> Bool {
        groups.contains { $0.id == id && $0.managed }
    }

    private func mutate(_ operation: () async throws -> Void) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        clearMessage()
        defer { isMutating = false }
        do {
            try await operation()
            await saveMutation()
            return true
        } catch {
            message = errorMessage(error)
            return false
        }
    }

    private func saveMutation() async {
        invalidateLoad()
        await offlineStore?.saveLibrarySnapshot(LibrarySnapshot(groups: groups, subscriptions: subscriptions))
    }

    private func invalidateLoad() {
        loadRevision = UUID()
        isLoading = false
    }

    private func upsert(_ subscription: Subscription) {
        if let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) { subscriptions[index] = subscription }
        else { subscriptions.append(subscription) }
    }

    private func upsert(_ group: FeedGroup) {
        if let index = groups.firstIndex(where: { $0.id == group.id }) { groups[index] = group }
        else { groups.append(group) }
    }
}
