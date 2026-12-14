import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ReaderImageActions {
    static let actionFailed = "图片处理失败，请稍后重试。"

    @MainActor private static func share(data: Data, mime: String, anchor: UIView,
                                        feedback: @escaping (String) -> Void) async throws {
        guard let presenter = await waitForTopPresenter(from: anchor),
              let view = presenter.viewIfLoaded else { throw ReaderImageActionError.unsupportedImage }
        let item: Any
        let temporaryFile: URL?
        switch try shareItem(data: data, mime: mime, decode: UIImage.init(data:)) {
        case .image(let image):
            item = image
            temporaryFile = nil
        case .file(let url):
            item = url
            temporaryFile = url
        }
        let activity = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, error in
            if let temporaryFile {
                try? FileManager.default.removeItem(at: temporaryFile.deletingLastPathComponent())
            }
            if error != nil { feedback(actionFailed) }
        }
        if let popover = activity.popoverPresentationController {
            let visibleImage = anchor.convert(anchor.bounds, to: view).intersection(view.safeAreaLayoutGuide.layoutFrame)
            let rect = visibleImage.isEmpty ? view.safeAreaLayoutGuide.layoutFrame : visibleImage
            popover.sourceView = view
            popover.sourceRect = CGRect(x: rect.midX, y: rect.midY, width: 1, height: 1)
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

    @MainActor private static func waitForTopPresenter(from anchor: UIView) async -> UIViewController? {
        try? await Task.sleep(for: .milliseconds(150))
        for _ in 0..<27 {
            guard let window = anchor.window else { return nil }
            if let presenter = topPresenter(in: window),
               let view = presenter.viewIfLoaded, anchor.isDescendant(of: view) { return presenter }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @MainActor static func topPresenter(in window: UIWindow) -> UIViewController? {
        guard var presenter = window.rootViewController else { return nil }
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed { presenter = presented }
        guard presenter.presentedViewController == nil, !presenter.isBeingDismissed,
              !presenter.isBeingPresented, presenter.viewIfLoaded?.window != nil,
              !(presenter is UIActivityViewController) else { return nil }
        return presenter
    }

    @MainActor static func menu(source: String, client: APIClient?, anchor: UIView, feedback: @escaping (String) -> Void,
                                zoom: (() -> Void)? = nil) -> UIMenu {
        var actions = Action.allCases.map { action in
            UIAction(title: action.title, image: UIImage(systemName: action.symbol)) { [weak anchor] _ in
                Task { @MainActor in
                    guard let client else { feedback(actionFailed); return }
                    do {
                        let (data, mime) = try await loadImageData(client: client, source: source)
                        switch action {
                        case .share:
                            guard let anchor else { return }
                            try await share(data: data, mime: mime, anchor: anchor, feedback: feedback)
                        case .save: feedback(try await PhotoLibrarySaver.saveToPhotos(data: data, mime: mime))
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
}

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
