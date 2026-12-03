import Foundation
import ImageIO
import MyRSSKit
import UniformTypeIdentifiers

package enum ReaderImageActionError: Error, Sendable {
    case invalidSource
    case invalidImageData
    case unsupportedImage
}

package struct ReaderImageSource: Equatable {
    package let canonicalSource: String
    package let fallbackVariantSource: String?

    package init(canonicalSource: String, fallbackVariantSource: String?) {
        self.canonicalSource = canonicalSource
        self.fallbackVariantSource = fallbackVariantSource
    }
}

package enum ReaderImageActions {
    package static func resolveSource(_ raw: String) -> ReaderImageSource? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let extracted: String
        if let url = URLComponents(string: trimmed), url.scheme?.lowercased() == "myrss-image" {
            guard url.host?.lowercased() == "proxy",
                  let value = url.queryItems?.first(where: { $0.name == "url" })?.value else { return nil }
            extracted = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            extracted = trimmed
        }
        // The DOM supplies the image context. An HTTP image may be served at an extensionless URL;
        // APIClient also validates the response MIME type before returning bytes.
        guard ArticleHTML.isServerImagePath(extracted) ||
                (ArticleHTML.browserURL(extracted).map { $0.user == nil && $0.password == nil && $0.host?.isEmpty == false } == true)
        else { return nil }
        let canonical = ImageVariants.original(extracted)
        return ReaderImageSource(canonicalSource: canonical,
                                 fallbackVariantSource: extracted == canonical ? nil : extracted)
    }

    package static func loadImageData(client: APIClient, source: String) async throws -> (Data, String) {
        guard let resolved = resolveSource(source) else { throw ReaderImageActionError.invalidSource }
        var candidates = [resolved.canonicalSource]
        if let fallback = resolved.fallbackVariantSource { candidates.append(fallback) }
        let precache = ImageVariants.precacheURL(for: resolved.canonicalSource)
        if !candidates.contains(precache) { candidates.append(precache) }
        for (index, candidate) in candidates.enumerated() {
            do { return try await client.imageData(for: candidate) }
            catch {
                try Task.checkCancellation()
                if index == candidates.count - 1 { throw error }
            }
        }
        throw ReaderImageActionError.invalidImageData
    }

    package nonisolated static func photoLibraryPayload(data: Data, mime: String) throws -> (Data, String?) {
        let mime = normalizedMime(mime)
        if mime == "image/gif" { return (data, UTType.gif.identifier) }
        if ["image/jpeg", "image/png", "image/heic"].contains(mime) { return (data, nil) }
        guard mime.hasPrefix("image/") else { throw ReaderImageActionError.invalidImageData }
        return (try reencodedImage(data: data).bytes, nil)
    }

    package nonisolated static func reencodedImage(data: Data) throws -> (bytes: Data, type: UTType) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ReaderImageActionError.invalidImageData
        }
        let alpha = image.alphaInfo
        let hasAlpha = alpha != .none && alpha != .noneSkipFirst && alpha != .noneSkipLast
        let type: UTType = hasAlpha ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw ReaderImageActionError.unsupportedImage
        }
        var options: [CFString: Any] = [:]
        if !hasAlpha { options[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            options[kCGImagePropertyOrientation] = properties[kCGImagePropertyOrientation]
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ReaderImageActionError.unsupportedImage }
        return (output as Data, type)
    }

    nonisolated package static func normalizedMime(_ mime: String) -> String {
        mime.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
    }

    package enum ShareItem<Image> {
        case image(Image)
        case file(URL)
    }

    package static func shareItem<Image>(data: Data, mime: String, decode: (Data) -> Image?) throws -> ShareItem<Image> {
        let mime = normalizedMime(mime)
        guard mime.hasPrefix("image/"), !data.isEmpty else { throw ReaderImageActionError.invalidImageData }
        if mime != "image/gif", let image = decode(data) { return .image(image) }
        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "img"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("myrss-share", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("image").appendingPathExtension(ext)
        do { try data.write(to: url, options: .atomic) }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return .file(url)
    }
}
