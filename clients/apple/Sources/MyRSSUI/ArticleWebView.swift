import MyRSSKit
import SwiftUI
import WebKit

/// The article body in the shared web view, with a native header laid over the top of the document.
/// The web view renders only the body; the header is SwiftUI, never reloaded when the body arrives, and
/// follows the document's scroll offset so it moves as if it were part of the page.
struct ArticleWebView<Header: View>: View {
    let id: String
    let html: String
    var lead: String?
    var embed: VideoEmbed?
    let baseURL: URL?
    /// Reports the content offset (0 at the top) and the largest in-bounds offset, when known.
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    var annotations: [Annotation] = []
    var annotationEnabled = false
    var targetAnnotation: Annotation?
    var onInteraction: ([String: Any]) -> Void = { _ in }
    @ViewBuilder let header: (ReaderLayout) -> Header
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0

    var body: some View {
        let host = ReaderWebHost.shared
        GeometryReader { viewport in
            let layout = ReaderLayout(viewportWidth: viewport.size.width, fontSize: fontSize)
            ZStack(alignment: .topLeading) {
                HTMLWebView(host: host,
                            content: ReaderWebContent(id: id, html: html, lead: lead, embed: embed, baseURL: baseURL,
                                                      fontSize: fontSize, dark: colorScheme == .dark),
                            annotations: annotations, annotationEnabled: annotationEnabled, targetAnnotation: targetAnnotation, onInteraction: onInteraction, paneWidth: layout.width, client: connection.client, open: { openURL($0) }, onScroll: onScroll)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .accessibilityLabel("文章正文")
                HeaderOverlay(scroll: host.scroll, host: host) { header(layout) }
                    .frame(width: viewport.size.width, alignment: .topLeading)
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
        }
        #if os(iOS)
        .ignoresSafeArea(.container, edges: .top)
        #endif
    }
}

/// Reads the scroll offset itself, so scrolling re-renders only this small view and never the reader.
private struct HeaderOverlay<Content: View>: View {
    let scroll: ReaderScrollState
    let host: ReaderWebHost
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .onGeometryChange(for: Double.self) { $0.size.height } action: { host.setHeadHeight($0) }
            .offset(y: scroll.reserve - scroll.offset)
    }
}

@MainActor
private struct HTMLWebView {
    let host: ReaderWebHost
    let content: ReaderWebContent
    let annotations: [Annotation]
    let annotationEnabled: Bool
    let targetAnnotation: Annotation?
    let onInteraction: ([String: Any]) -> Void
    let paneWidth: Double
    let client: APIClient?
    let open: (URL) -> Void
    let onScroll: (Double, Double?) -> Void

    func update() {
        host.client = client
        host.open = open
        host.onScroll = onScroll
        host.onInteraction = onInteraction
        host.annotations = annotations
        host.annotationEnabled = annotationEnabled
        if let targetAnnotation, host.lastAnnotationJumpID != targetAnnotation.id {
            host.lastAnnotationJumpID = targetAnnotation.id
            host.pendingAnnotationJump = targetAnnotation.anchor
        }
        host.apply(content, paneWidth: paneWidth)
        host.updateAnnotations()
    }
}

#if os(macOS)
extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { host.web }
    func updateNSView(_ view: WKWebView, context: Context) { update() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        // The document scrolls inside WebKit. Its current native frame must not
        // become a minimum height that pushes the reader header/footer offscreen.
        CGSize(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }
    // The web view is shared; leaving it alone lets the next reader adopt it without a reload.
    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {}
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        host.beginPresentation()
        return host.web
    }
    func updateUIView(_ view: WKWebView, context: Context) { update() }
    static func dismantleUIView(_ view: WKWebView, coordinator: ()) {}
}
#endif
