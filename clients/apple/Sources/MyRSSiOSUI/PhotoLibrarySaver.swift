#if canImport(UIKit)
import Foundation
import MyRSSSharedUI
import UniformTypeIdentifiers
import Photos

nonisolated enum PhotoLibrarySaver {
    typealias ChangeBlock = @Sendable () -> Void
    typealias Performer = @Sendable (@escaping ChangeBlock) async throws -> Void
    typealias AddResource = @Sendable (Data, String?) -> Void

    nonisolated static func saveToPhotos(data: Data, mime: String) async throws -> String {
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else {
            return "无法保存图片，请在系统设置中允许访问照片。"
        }
        try await saveAsset(data: data, mime: mime, performer: { block in
            try await PHPhotoLibrary.shared().performChanges(block)
        }, addResource: { bytes, identifier in
            let options = identifier.map { identifier in
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = identifier
                return options
            }
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: options)
        })
        return "已保存到相册"
    }

    nonisolated static func saveAsset(data: Data, mime: String, performer: Performer,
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

    nonisolated static func performAssetCreation(bytes: Data, uniformTypeIdentifier: String?,
                                                 performer: Performer, addResource: @escaping AddResource) async throws {
        try await performer {
            addResource(bytes, uniformTypeIdentifier)
        }
    }
}
#endif
