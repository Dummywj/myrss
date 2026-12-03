import Foundation
import UniformTypeIdentifiers

package nonisolated enum ImageAssetTransaction {
    package typealias ChangeBlock = @Sendable () -> Void
    package typealias Performer = @Sendable (@escaping ChangeBlock) async throws -> Void
    package typealias AddResource = @Sendable (Data, String?) -> Void


    package nonisolated static func saveAsset(data: Data, mime: String, performer: Performer,
                                     addResource: @escaping AddResource) async throws {
        let (bytes, identifier) = try ReaderImageActions.photoLibraryPayload(data: data, mime: mime)
        do {
            try await performAssetCreation(bytes: bytes, uniformTypeIdentifier: identifier,
                                           performer: performer, addResource: addResource)
        } catch {
            // A GIF must retain its animation. Retry static originals with ImageIO-encoded bytes.
            try Task.checkCancellation()
            guard identifier != UTType.gif.identifier else { throw error }
            let fallback = try ReaderImageActions.reencodedImage(data: data)
            try await performAssetCreation(bytes: fallback.bytes, uniformTypeIdentifier: nil,
                                           performer: performer, addResource: addResource)
        }
    }

    private nonisolated static func performAssetCreation(bytes: Data, uniformTypeIdentifier: String?,
                                                 performer: Performer, addResource: @escaping AddResource) async throws {
        try await performer {
            addResource(bytes, uniformTypeIdentifier)
        }
    }
}
