import Foundation
import Photos
import MyRSSSharedUI

nonisolated enum PhotoLibrarySaver {
    nonisolated static func saveToPhotos(data: Data, mime: String) async throws -> String {
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else {
            return "无法保存图片，请在系统设置中允许访问照片。"
        }
        try await ImageAssetTransaction.saveAsset(data: data, mime: mime, performer: { block in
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
}
