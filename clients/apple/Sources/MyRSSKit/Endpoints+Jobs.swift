import Foundation

extension APIRequest {
    public static func importOPML(data: Data, filename: String, idempotencyKey: String) throws -> APIRequest {
        let multipart = try OPMLMultipart(data: data, filename: filename)
        return APIRequest(.post, "/api/v1/imports/opml", body: multipart.body,
                          contentType: multipart.contentType, idempotencyKey: idempotencyKey)
    }
}

extension APIClient {
    public func importOPML(data: Data, filename: String, idempotencyKey: String) async throws -> JobRef {
        try await send(APIRequest.importOPML(data: data, filename: filename, idempotencyKey: idempotencyKey))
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
