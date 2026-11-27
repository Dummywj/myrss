import Foundation
import ImageIO
import MyRSSKit
import UniformTypeIdentifiers
#if os(iOS)
import Photos
import SwiftUI
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum ReaderImageActionError: Error {
    case invalidSource
    case invalidImageData
    case unsupportedImage
}

struct ReaderImageSource: Equatable {
    let canonicalSource: String
    let fallbackVariantSource: String?
}

enum ReaderImageActions {
    static func resolveSource(_ raw: String) -> ReaderImageSource? {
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

    static func loadImageData(client: APIClient, source: String) async throws -> (Data, String) {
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

    static func photoLibraryPayload(data: Data, mime: String) throws -> (Data, String?) {
        let mime = normalizedMime(mime)
        if mime == "image/gif" { return (data, UTType.gif.identifier) }
        if ["image/jpeg", "image/png", "image/heic"].contains(mime) { return (data, nil) }
        guard mime.hasPrefix("image/") else { throw ReaderImageActionError.invalidImageData }
        #if os(iOS)
        guard let image = UIImage(data: data), let cgImage = image.cgImage else {
            throw ReaderImageActionError.invalidImageData
        }
        let converted = hasAlpha(cgImage) ? image.pngData() : image.jpegData(compressionQuality: 0.95)
        #else
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ReaderImageActionError.invalidImageData
        }
        let alpha = hasAlpha(image)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, (alpha ? UTType.png : .jpeg).identifier as CFString, 1, nil) else {
            throw ReaderImageActionError.unsupportedImage
        }
        let options = alpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        let converted = CGImageDestinationFinalize(destination) ? output as Data : nil
        #endif
        guard let converted else { throw ReaderImageActionError.unsupportedImage }
        return (converted, nil)
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        let alpha = image.alphaInfo
        return alpha != .none && alpha != .noneSkipFirst && alpha != .noneSkipLast
    }

    private static func normalizedMime(_ mime: String) -> String {
        mime.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
    }

    #if os(iOS)
    typealias ShareImage = UIImage
    #else
    typealias ShareImage = NSImage
    #endif

    enum ShareItem {
        case image(ShareImage)
        case file(URL)
    }

    static func shareItem(data: Data, mime: String) throws -> ShareItem {
        let mime = normalizedMime(mime)
        guard mime.hasPrefix("image/"), !data.isEmpty else { throw ReaderImageActionError.invalidImageData }
        if mime != "image/gif", let image = ShareImage(data: data) { return .image(image) }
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

    #if os(iOS)
    static let actionFailed = "图片处理失败，请稍后重试。"

    @MainActor private static func saveToPhotos(data: Data, mime: String) async throws -> String {
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard authorization == .authorized || authorization == .limited else {
            return "无法保存图片，请在系统设置中允许访问照片。"
        }
        let (bytes, type) = try photoLibraryPayload(data: data, mime: mime)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = type.map { type in
                    let options = PHAssetResourceCreationOptions()
                    options.uniformTypeIdentifier = type
                    return options
                }
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: options)
            }
        } catch {
            // GIF must keep its animation. For static originals, Photos can retry via UIKit.
            guard type != UTType.gif.identifier, let image = UIImage(data: data) else { throw error }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
        }
        return "已保存到相册"
    }

    @MainActor private static func share(data: Data, mime: String) async throws {
        guard let presenter = await waitForTopPresenter() else { throw ReaderImageActionError.unsupportedImage }
        let item: Any
        let temporaryFile: URL?
        switch try shareItem(data: data, mime: mime) {
        case .image(let image):
            item = image
            temporaryFile = nil
        case .file(let url):
            item = url
            temporaryFile = url
        }
        let activity = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        if let temporaryFile {
            activity.completionWithItemsHandler = { _, _, _, _ in
                try? FileManager.default.removeItem(at: temporaryFile.deletingLastPathComponent())
            }
        }
        if let popover = activity.popoverPresentationController {
            let view = presenter.view!
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }

    @MainActor private static func copy(data: Data, mime: String) throws {
        if normalizedMime(mime) == "image/gif" {
            UIPasteboard.general.setData(data, forPasteboardType: UTType.gif.identifier)
        } else {
            guard let image = UIImage(data: data) else { throw ReaderImageActionError.invalidImageData }
            UIPasteboard.general.image = image
        }
    }

    @MainActor private static func waitForTopPresenter() async -> UIViewController? {
        try? await Task.sleep(for: .milliseconds(150))
        for _ in 0..<27 {
            if let presenter = topPresenter() { return presenter }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @MainActor private static func topPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        func window(in scene: UIWindowScene) -> UIWindow? {
            scene.windows.first(where: \.isKeyWindow) ??
                scene.windows.last(where: { !$0.isHidden && $0.windowLevel == .normal })
        }
        let activeWindows = scenes.filter { $0.activationState == .foregroundActive }.compactMap(window(in:))
        guard var presenter = (activeWindows.first ?? scenes.compactMap(window(in:)).first)?.rootViewController else { return nil }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed { presenter = presented }
        guard presenter.presentedViewController == nil, !presenter.isBeingDismissed,
              !presenter.isBeingPresented, presenter.viewIfLoaded?.window != nil,
              !(presenter is UIActivityViewController) else { return nil }
        return presenter
    }

    @MainActor static func menu(source: String, client: APIClient?, feedback: @escaping (String) -> Void,
                                zoom: (() -> Void)? = nil) -> UIMenu {
        var actions = Action.allCases.map { action in
            UIAction(title: action.title, image: UIImage(systemName: action.symbol)) { _ in
                Task { @MainActor in
                    guard let client else { feedback(actionFailed); return }
                    do {
                        let (data, mime) = try await loadImageData(client: client, source: source)
                        switch action {
                        case .share:
                            try await share(data: data, mime: mime)
                        case .save: feedback(try await saveToPhotos(data: data, mime: mime))
                        case .copy:
                            try copy(data: data, mime: mime)
                            feedback("已拷贝图片")
                        }
                    } catch { feedback(actionFailed) }
                }
            }
        }
        if let zoom {
            actions.append(UIAction(title: "查看大图", image: UIImage(systemName: "plus.magnifyingglass")) { _ in zoom() })
        }
        return UIMenu(children: actions)
    }

    private enum Action: CaseIterable {
        case share, save, copy

        var title: String {
            switch self {
            case .share: "转发…"
            case .save: "保存到相册"
            case .copy: "拷贝图片"
            }
        }

        var symbol: String {
            switch self {
            case .share: "square.and.arrow.up"
            case .save: "square.and.arrow.down"
            case .copy: "doc.on.doc"
            }
        }
    }
    #endif
}

#if os(iOS)
struct ImageFeedbackToast: View {
    struct Message: Identifiable {
        let id = UUID()
        let text: String
    }

    @Binding var message: Message?

    var body: some View {
        if let message {
            Text(message.text).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 10).background(.black.opacity(0.8), in: Capsule())
                .padding(.top, 18).padding(.horizontal, 12).allowsHitTesting(false)
                .task(id: message.id) {
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled, self.message?.id == message.id { self.message = nil }
                }
        }
    }
}
#endif
