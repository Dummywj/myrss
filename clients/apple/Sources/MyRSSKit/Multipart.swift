import Foundation

public struct OPMLMultipart: Sendable {
    public static let maximumFileSize = 5 * 1024 * 1024
    public let boundary: String
    public let body: Data
    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    public init(data: Data, filename: String) throws {
        guard data.count <= Self.maximumFileSize else { throw OPMLFileError.tooLarge }
        boundary = "myrss-\(UUID().uuidString)"
        // Percent-escape header delimiters; backslashes must not escape the closing quote.
        let safeName = filename.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "\\", with: "%5C")
            .replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
        var encoded = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: application/xml\r\n\r\n".utf8)
        encoded.append(data)
        encoded.append(Data("\r\n--\(boundary)--\r\n".utf8))
        body = encoded
    }

    /// Read only the user-selected file and balance security-scoped access in the sandbox.
    public static func readFile(at url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, maximumFileSize + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maximumFileSize else { throw OPMLFileError.tooLarge }
        }
        return data
    }
}

public enum OPMLFileError: Error, LocalizedError, Sendable {
    case tooLarge
    public var errorDescription: String? { "OPML 文件不能超过 5 MiB，请拆分后导入。" }
}
