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
        guard groups.isEmpty && subscriptions.isEmpty, let snapshot = await offlineStore?.loadLibrarySnapshot() else { return }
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
        let revision = UUID()
        loadRevision = revision
        isLoading = true
        clearMessage()
        defer { if loadRevision == revision { isLoading = false } }
        var groupMessage: String?
        do {
            let loaded = try await client.groups()
            guard loadRevision == revision, !Task.isCancelled else { return }
            groups = loaded
        } catch {
            guard loadRevision == revision, !Task.isCancelled else { return }
            groupMessage = errorMessage(error)
        }
        do {
            let loaded = try await client.allSubscriptions()
            guard loadRevision == revision, !Task.isCancelled else { return }
            subscriptions = loaded
            await offlineStore?.saveLibrarySnapshot(LibrarySnapshot(groups: groups, subscriptions: subscriptions))
            isIncomplete = false
            message = groupMessage
        } catch let failure as PaginationFailure<Subscription> {
            guard loadRevision == revision, !Task.isCancelled else { return }
            if !failure.items.isEmpty { subscriptions = failure.items }
            isIncomplete = true
            message = [groupMessage, "订阅未完整加载：" + errorMessage(failure.underlying)]
                .compactMap { $0 }.joined(separator: "\n")
        } catch {
            guard loadRevision == revision, !Task.isCancelled else { return }
            if (error as? APIError) == .offline, !(groups.isEmpty && subscriptions.isEmpty) { message = nil; return }
            message = errorMessage(error)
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
            invalidateLoad()
            upsert(created.subscription)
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
            groupId: groupId == current.groupId ? .unchanged : .set(groupId),
            paused: paused == current.paused ? .unchanged : .set(paused))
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
        await mutate {
            let created = try await self.client.createGroup(GroupCreate(name: name, parentId: parentId))
            self.upsert(created)
        }
    }

    @discardableResult
    public func updateGroup(id: String, name: String, parentId: String?) async -> Bool {
        guard let current = groups.first(where: { $0.id == id }) else { return false }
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
        await mutate {
            try await self.client.deleteGroup(id: id)
            self.groups.removeAll { $0.id == id }
        }
    }

    private func mutate(_ operation: () async throws -> Void) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        clearMessage()
        defer { isMutating = false }
        do {
            try await operation()
            invalidateLoad()
            return true
        } catch {
            message = errorMessage(error)
            return false
        }
    }

    private func invalidateLoad() {
        loadRevision = UUID(); isLoading = false
        if let offlineStore { Task { await offlineStore.saveLibrarySnapshot(LibrarySnapshot(groups: groups, subscriptions: subscriptions)) } }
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
