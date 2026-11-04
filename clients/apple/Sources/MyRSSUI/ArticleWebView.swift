import MyRSSKit
import SwiftUI
import WebKit

struct ArticleWebView: View {
    let html: String
    var lead: String?
    var embed: VideoEmbed?
    let baseURL: URL?
    var header: ReaderHeader?
    /// Space reserved at the top for a bar floating over the web view.
    var topInset: Double = 0
    /// Reports the content offset (0 at the top) and the largest in-bounds offset, when known.
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0

    var body: some View {
        HTMLWebView(document: ArticleHTML.document(body: ArticleHTML.proxyImages(in: html, baseURL: baseURL), fontSize: fontSize, dark: colorScheme == .dark, lead: lead, embed: embed, header: header, topInset: topInset),
                    embedding: embed != nil, client: connection.client, open: { openURL($0) }, onScroll: onScroll)
            .accessibilityLabel("文章正文")
    }
}

@MainActor
private struct HTMLWebView {
    let document: String
    let embedding: Bool
    let client: APIClient?
    let open: (URL) -> Void
    let onScroll: (Double, Double?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(client: client, open: open, onScroll: onScroll) }

    func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "myrss-image")
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = false
        context.coordinator.observeScrolling(of: view)
        return view
    }

    func update(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.open = open
        coordinator.onScroll = onScroll
        coordinator.embedding = embedding
        guard coordinator.document != document else { return }
        coordinator.document = document
        coordinator.initialDocument = true
        view.loadHTMLString(document, baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler, WKScriptMessageHandler {
        let client: APIClient?
        var imageTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var open: (URL) -> Void
        var onScroll: (Double, Double?) -> Void
        #if os(iOS)
        private var offsetObservation: NSKeyValueObservation?
        #endif
        var document: String?
        var initialDocument = true
        var embedding = false

        init(client: APIClient?, open: @escaping (URL) -> Void, onScroll: @escaping (Double, Double?) -> Void) {
            self.client = client; self.open = open; self.onScroll = onScroll
        }

        /// iOS reads the scroll view directly; macOS has no public scroll view, so an app-injected
        /// script (isolated from the article and its CSP) reports the offset.
        func observeScrolling(of view: WKWebView) {
            #if os(iOS)
            offsetObservation = view.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                MainActor.assumeIsolated {
                    let top = scrollView.adjustedContentInset.top
                    let maxOffset = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom + top
                    self?.onScroll(scrollView.contentOffset.y + top, maxOffset > 0 ? maxOffset : nil)
                }
            }
            #else
            let controller = view.configuration.userContentController
            controller.addUserScript(WKUserScript(source: ReaderChromeTracker.reporterScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            controller.add(self, contentWorld: .defaultClient, name: "reader")
            #endif
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let values = message.body as? [Double], values.count == 2 else { return }
            onScroll(values[0], values[1])
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onScroll(0, nil)
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
            let key = ObjectIdentifier(urlSchemeTask)
            imageTasks[key] = Task { [weak self] in
                defer { self?.imageTasks[key] = nil }
                do {
                    guard let client = self?.client, let url = urlSchemeTask.request.url,
                          let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else {
                        throw URLError(.badURL)
                    }
                    let (data, mime) = try await client.imageData(for: source)
                    guard !Task.isCancelled else { return }
                    urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                } catch {
                    guard !Task.isCancelled else { return }
                    urlSchemeTask.didFailWithError(error)
                }
            }
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
            imageTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            // Article scripts stay blocked by the document CSP; JavaScript is enabled only so a framed player can run.
            preferences.allowsContentJavaScript = embedding
            #if os(iOS)
            preferences.preferredContentMode = embedding ? .desktop : .recommended
            #endif
            let decision = ArticleHTML.navigation(url: action.request.url,
                userActivated: action.navigationType == .linkActivated, initialDocument: initialDocument,
                mainFrame: action.targetFrame?.isMainFrame == true, embedding: embedding)
            switch decision {
            case .allowInitialDocument:
                initialDocument = false
                return (.allow, preferences)
            case .allowEmbed: return (.allow, preferences)
            case .openInBrowser:
                if let url = action.request.url { open(url) }
                return (.cancel, preferences)
            case .cancel: return (.cancel, preferences)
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
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading(); view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "reader", contentWorld: .defaultClient)
    }
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { view.stopLoading(); view.navigationDelegate = nil }
}
#endif
