import MyRSSKit
import SwiftUI
import WebKit

struct ArticleWebView: View {
    let html: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0

    var body: some View {
        HTMLWebView(document: ArticleHTML.document(body: html, fontSize: fontSize, dark: colorScheme == .dark),
                    open: { openURL($0) })
            .accessibilityLabel("文章正文")
    }
}

@MainActor
private struct HTMLWebView {
    let document: String
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(open: open) }

    func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = false
        return view
    }

    func update(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.open = open
        guard coordinator.document != document else { return }
        coordinator.document = document
        coordinator.initialDocument = true
        view.loadHTMLString(document, baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var open: (URL) -> Void
        var document: String?
        var initialDocument = true

        init(open: @escaping (URL) -> Void) { self.open = open }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let decision = ArticleHTML.navigation(url: action.request.url,
                userActivated: action.navigationType == .linkActivated, initialDocument: initialDocument,
                mainFrame: action.targetFrame?.isMainFrame == true)
            switch decision {
            case .allowInitialDocument:
                initialDocument = false
                return .allow
            case .openInBrowser:
                if let url = action.request.url { open(url) }
                return .cancel
            case .cancel: return .cancel
            }
        }
    }
}

#if os(macOS)
extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        // The document scrolls inside WebKit. Its current native frame must not
        // become a minimum height that pushes the reader header/footer offscreen.
        return CGSize(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { view.stopLoading(); view.navigationDelegate = nil }
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { view.stopLoading(); view.navigationDelegate = nil }
}
#endif
