import MyRSSKit
import SwiftUI
import WebKit

struct ArticleWebView: View {
    let html: String
    var lead: String?
    var embed: VideoEmbed?
    let baseURL: URL?
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0

    var body: some View {
        HTMLWebView(document: ArticleHTML.document(body: ArticleHTML.proxyImages(in: html, baseURL: baseURL), fontSize: fontSize, dark: colorScheme == .dark, lead: lead, embed: embed),
                    embedding: embed != nil, client: connection.client, open: { openURL($0) })
            .accessibilityLabel("文章正文")
    }
}

@MainActor
private struct HTMLWebView {
    let document: String
    let embedding: Bool
    let client: APIClient?
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(client: client, open: open) }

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
        return view
    }

    func update(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.open = open
        coordinator.embedding = embedding
        guard coordinator.document != document else { return }
        coordinator.document = document
        coordinator.initialDocument = true
        view.loadHTMLString(document, baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        let client: APIClient?
        var imageTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var open: (URL) -> Void
        var document: String?
        var initialDocument = true
        var embedding = false

        init(client: APIClient?, open: @escaping (URL) -> Void) { self.client = client; self.open = open }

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
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { view.stopLoading(); view.navigationDelegate = nil }
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { view.stopLoading(); view.navigationDelegate = nil }
}
#endif
