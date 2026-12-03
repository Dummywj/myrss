#if canImport(UIKit)
import MyRSSKit
import MyRSSSharedUI
import UIKit
import WebKit

/// WebKit's public UI delegate only supplies configurations for link hit tests. An interaction
/// on the containing web view also covers inline images without links and the full-screen image.
@MainActor
final class ReaderImageContextMenu: NSObject, UIContextMenuInteractionDelegate, WKScriptMessageHandler {
    private weak var webView: WKWebView?
    private var press: (source: String, timestamp: TimeInterval)?
    var client: () -> APIClient? = { nil }
    var feedback: (String) -> Void = { _ in }
    var zoom: ((String) -> Void)?
    /// Zoom renders the original URL, but actions can still use the inline variant if needed.
    var sourceOverride: String?

    func attach(to webView: WKWebView, contentController: WKUserContentController) {
        self.webView = webView
        contentController.add(self, contentWorld: .defaultClient, name: "readerImagePress")
        webView.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let source = message.body as? String, ReaderImageActions.resolveSource(source) != nil {
            press = (source, ProcessInfo.processInfo.systemUptime)
        } else {
            press = nil
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let press, ProcessInfo.processInfo.systemUptime - press.timestamp < 2 else { return nil }
        self.press = nil
        return configuration(source: press.source)
    }

    func configuration(source: String) -> UIContextMenuConfiguration {
        let source = sourceOverride ?? source
        let client = client()
        let zoomAction = zoom.map { zoom in { zoom(source) } }
        let preview: UIContextMenuContentPreviewProvider? = zoomAction.map { _ in
            { ReaderImageMenuPreview(source: source, client: client) }
        }
        return UIContextMenuConfiguration(identifier: source as NSString, previewProvider: preview) { [feedback] _ in
            ReaderImageActions.menu(source: source, client: client, feedback: feedback, zoom: zoomAction)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        webView?.evaluateJavaScript("window.__myrssSuppressImageClick = true", in: nil, in: .defaultClient) { _ in }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                                animator: any UIContextMenuInteractionCommitAnimating) {
        guard let source = configuration.identifier as? String, let zoom else { return }
        animator.addCompletion { zoom(source) }
    }
}

private final class ReaderImageMenuPreview: UIViewController {
    private let source: String
    private let client: APIClient?
    private var loadTask: Task<Void, Never>?

    init(source: String, client: APIClient?) {
        self.source = source
        self.client = client
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = CGSize(width: 320, height: 220)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let imageView = UIImageView(frame: view.bounds)
        imageView.backgroundColor = .secondarySystemBackground
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleAspectFit
        view.addSubview(imageView)
        guard let client else { return }
        loadTask = Task { [source, weak imageView] in
            guard let (data, _) = try? await ReaderImageActions.loadImageData(client: client, source: source), !Task.isCancelled else { return }
            imageView?.image = UIImage(data: data)
        }
    }

    deinit { loadTask?.cancel() }
}
#endif
