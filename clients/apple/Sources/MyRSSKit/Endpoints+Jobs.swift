import Foundation

public struct RefreshJobCreate: Encodable, Sendable {
    public var subscriptionIds: [String]?
    public init(subscriptionIds: [String]? = nil) { self.subscriptionIds = subscriptionIds }
    enum CodingKeys: String, CodingKey { case subscriptionIds = "subscription_ids" }
}

extension APIRequest {
    public static func importOPML(data: Data, filename: String, idempotencyKey: String) throws -> APIRequest {
        let multipart = try OPMLMultipart(data: data, filename: filename)
        return APIRequest(.post, "/api/v1/imports/opml", body: multipart.body,
                          contentType: multipart.contentType, idempotencyKey: idempotencyKey)
    }

    public static func refresh(subscriptions: [String]? = nil, idempotencyKey: String) throws -> APIRequest {
        try .json(.post, "/api/v1/refresh-jobs", body: RefreshJobCreate(subscriptionIds: subscriptions),
                  idempotencyKey: idempotencyKey)
    }
}

extension APIClient {
    public func importOPML(data: Data, filename: String, idempotencyKey: String) async throws -> JobRef {
        try await send(APIRequest.importOPML(data: data, filename: filename, idempotencyKey: idempotencyKey))
    }

    public func createRefreshJob(subscriptionIds: [String]? = nil, idempotencyKey: String) async throws -> JobRef {
        try await send(APIRequest.refresh(subscriptions: subscriptionIds, idempotencyKey: idempotencyKey))
    }

    public func job(id: String) async throws -> Job {
        try await send(APIRequest(.get, "/api/v1/jobs/\(id)"))
    }

    public func jobItems(id: String, limit: Int = 200, cursor: String? = nil) async throws -> Page<JobItem> {
        try await send(APIRequest(.get, "/api/v1/jobs/\(id)/items", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "cursor", value: cursor),
        ]))
    }

    public func allJobItems(id: String) async throws -> [JobItem] {
        try await collectPages { cursor in try await self.jobItems(id: id, cursor: cursor) }
    }
}
