import Foundation

public struct SidebarRow: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        case group(String)
        case subscription(parentID: String?, id: String)
    }

    public enum Kind: Equatable, Sendable {
        case group(FeedGroup)
        case subscription(Subscription)
    }

    public let depth: Int
    public let kind: Kind

    public var id: ID {
        switch kind {
        case .group(let group): .group(group.id)
        case .subscription(let subscription): .subscription(parentID: subscription.groupId, id: subscription.id)
        }
    }

    public static func ordinarySubscriptionIDs(in rows: [Self]) -> [String] {
        rows.compactMap { row in
            guard case .subscription(let subscription) = row.kind, !subscription.managed else { return nil }
            return subscription.id
        }
    }
}

public enum SidebarRowBuilder {
    public static func rows(groups: [FeedGroup], subscriptions: [Subscription], expandedGroupIDs: Set<String>) -> [SidebarRow] {
        let groupsByParent = Dictionary(grouping: groups, by: \.parentId)
        let subscriptionsByGroup = Dictionary(grouping: subscriptions, by: \.groupId)
        var result: [SidebarRow] = []
        var visited = Set<String>()

        func appendGroups(parentID: String?, depth: Int) {
            let children = (groupsByParent[parentID] ?? [])
                .sorted {
                    let order = $0.name.localizedStandardCompare($1.name)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }
            for group in children where visited.insert(group.id).inserted {
                result.append(SidebarRow(depth: depth, kind: .group(group)))
                guard expandedGroupIDs.contains(group.id) else { continue }
                appendGroups(parentID: group.id, depth: depth + 1)
                appendSubscriptions(groupID: group.id, depth: depth + 1)
            }
        }

        func appendSubscriptions(groupID: String?, depth: Int) {
            for subscription in subscriptionsByGroup[groupID] ?? [] {
                result.append(SidebarRow(depth: depth, kind: .subscription(subscription)))
            }
        }
        appendGroups(parentID: nil, depth: 0)
        appendSubscriptions(groupID: nil, depth: 0)
        return result
    }
}

public struct SidebarMultiSelection: Equatable, Sendable {
    private var batch: Set<String>?
    public var selectedSubscriptionIDs: Set<String> { batch ?? [] }
    public private(set) var anchorSubscriptionID: String?

    public init() {}

    public mutating func clear() {
        batch = nil
        anchorSubscriptionID = nil
    }

    public mutating func normalClick(subscriptionID: String?) {
        batch = nil
        anchorSubscriptionID = subscriptionID
    }

    public mutating func shiftClick(subscriptionID: String, visibleOrdinaryIDs: [String], currentSubscriptionID: String?) {
        guard let clicked = visibleOrdinaryIDs.firstIndex(of: subscriptionID) else { return }
        let anchor = anchorSubscriptionID.flatMap { visibleOrdinaryIDs.firstIndex(of: $0) }
            ?? currentSubscriptionID.flatMap { visibleOrdinaryIDs.firstIndex(of: $0) }
            ?? clicked
        let bounds = min(anchor, clicked)...max(anchor, clicked)
        batch = Set(visibleOrdinaryIDs[bounds])
        anchorSubscriptionID = visibleOrdinaryIDs[anchor]
    }

    public mutating func commandClick(subscriptionID: String, visibleOrdinaryIDs: [String], currentSubscriptionID: String?) {
        guard visibleOrdinaryIDs.contains(subscriptionID) else { return }
        var updated = batch ?? Set(visibleOrdinaryIDs.filter { $0 == currentSubscriptionID })
        if updated.remove(subscriptionID) == nil {
            updated.insert(subscriptionID)
        }
        batch = updated
        anchorSubscriptionID = subscriptionID
    }

    public mutating func retainVisibleSubscriptions(_ visibleOrdinaryIDs: [String]) {
        let visible = Set(visibleOrdinaryIDs)
        batch?.formIntersection(visible)
        if let anchorSubscriptionID, !visible.contains(anchorSubscriptionID) {
            self.anchorSubscriptionID = nil
        }
    }
}
