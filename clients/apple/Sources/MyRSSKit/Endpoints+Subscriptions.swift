import Foundation

/// A failed later page carries the successfully loaded pages for an inline, retryable error.
public struct PaginationFailure<Item: Sendable>: Error, Sendable {
    public let items: [Item]
    public let nextCursor: String?
    public let underlying: APIError
}

extension APIClient {
    public func groups() async throws -> [FeedGroup] {
        let page: Page<FeedGroup> = try await send(APIRequest(.get, "/api/v1/groups"))
        return page.items
    }

    public func createGroup(_ body: GroupCreate) async throws -> FeedGroup {
        try await send(APIRequest.json(.post, "/api/v1/groups", body: body))
    }

    public func patchGroup(id: String, _ body: GroupPatch) async throws -> FeedGroup {
        try await send(APIRequest.json(.patch, "/api/v1/groups/\(id)", body: body))
    }

    public func deleteGroup(id: String) async throws {
        let _: APIResponse = try await send(APIRequest(.delete, "/api/v1/groups/\(id)"))
    }

    public func subscriptions(
        limit: Int = 200, cursor: String? = nil, groupId: String? = nil, paused: Bool? = nil
    ) async throws -> Page<Subscription> {
        try await send(APIRequest(.get, "/api/v1/subscriptions", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "group_id", value: groupId),
            URLQueryItem(name: "paused", value: paused.map { $0 ? "true" : "false" }),
        ]))
    }

    public func allSubscriptions(groupId: String? = nil, paused: Bool? = nil) async throws -> [Subscription] {
        try await collectPages { cursor in
            try await self.subscriptions(cursor: cursor, groupId: groupId, paused: paused)
        }
    }

    public func createSubscription(_ body: SubscriptionCreate) async throws -> SubscriptionCreated {
        try await send(APIRequest.json(.post, "/api/v1/subscriptions", body: body))
    }

    public func patchSubscription(id: String, _ body: SubscriptionPatch) async throws -> Subscription {
        try await send(APIRequest.json(.patch, "/api/v1/subscriptions/\(id)", body: body))
    }

    public func deleteSubscription(id: String) async throws {
        let _: APIResponse = try await send(APIRequest(.delete, "/api/v1/subscriptions/\(id)"))
    }

    func collectPages<Item: Decodable & Sendable>(
        _ fetch: (String?) async throws -> Page<Item>
    ) async throws -> [Item] {
        var items: [Item] = []
        var cursor: String?
        var seen: Set<String> = []
        do {
            repeat {
                try Task.checkCancellation()
                let page = try await fetch(cursor)
                items.append(contentsOf: page.items)
                cursor = page.nextCursor
                if let cursor, !seen.insert(cursor).inserted {
                    throw APIError.decoding("分页游标重复")
                }
            } while cursor != nil
            return items
        } catch {
            let mapped = error is CancellationError ? APIError.cancelled
                : (error as? APIError ?? .transport(error.localizedDescription))
            throw PaginationFailure(items: items, nextCursor: cursor, underlying: mapped)
        }
    }
}
