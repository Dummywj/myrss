#if canImport(AppKit)
import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import WebKit
import AppKit

/// The article body in the shared web view, with a native header laid over the top of the document.
/// The web view renders only the body; the header is SwiftUI, never reloaded when the body arrives, and
/// follows the document's scroll offset so it moves as if it were part of the page.
struct ArticleWebView<Header: View>: View {
    let id: String
    let html: String
    var lead: String?
    var embed: VideoEmbed?
    let baseURL: URL?
    /// A cold detail can keep the mounted host idle while the loading UI is shown.
    var active = true
    var findSession: UUID?
    var findQuery = ""
    var onFindResult: (ReaderFindResult) -> Void = { _ in }
    /// Reports the content offset (0 at the top) and the largest in-bounds offset, when known.
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    var onImage: (String) -> Void = { _ in }
    var onImageFeedback: (String) -> Void = { _ in }
    @ViewBuilder let header: (ReaderLayout) -> Header
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 17.0
    private let actionFrames: [CGRect] = []

    var body: some View {
        let host = ReaderWebHost.shared
        GeometryReader { viewport in
            let layout = ReaderLayout(viewportWidth: viewport.size.width, fontSize: fontSize)
            let findBarHitRegion: CGRect? = nil
            ZStack(alignment: .topLeading) {
                HTMLWebView(host: host,
                            content: ReaderWebContent(id: id, html: html, lead: lead, embed: embed, baseURL: baseURL,
                                                      fontSize: fontSize, dark: colorScheme == .dark),
                            onImage: onImage,
                            onImageFeedback: onImageFeedback,
                            findSession: findSession, findQuery: findQuery, onFindResult: onFindResult,
                            paneWidth: layout.width, client: connection.client, open: { openURL($0) },
                            onScroll: onScroll, active: active, actionFrames: actionFrames,
                            findBarHitRegion: findBarHitRegion)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .accessibilityLabel("文章正文")
                HeaderOverlay(scroll: host.scroll, host: host, active: active) { header(layout) }
                    .frame(width: viewport.size.width, alignment: .topLeading)
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
        }
    }
}

/// Reads the scroll offset itself, so scrolling re-renders only this small view and never the reader.
private struct HeaderOverlay<Content: View>: View {
    let scroll: ReaderScrollState
    let host: ReaderWebHost
    let active: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        // AppKit has no top reserve. Preserve the selectable header's native wheel-bridge geometry.
        measuredHeader.offset(y: scroll.reserve - scroll.offset)
    }

    private var measuredHeader: some View {
        content()
            .background(ReaderHeaderWheelBridge(web: host.web))
            .onGeometryChange(for: Double?.self) { [active] geometry in
                active ? geometry.size.height : nil
            } action: { height in
                if let height { host.setHeadHeight(height) }
            }
    }
}


@MainActor
private struct HTMLWebView {
    let host: ReaderWebHost
    let content: ReaderWebContent
    let onImage: (String) -> Void
    let onImageFeedback: (String) -> Void
    let findSession: UUID?
    let findQuery: String
    let onFindResult: (ReaderFindResult) -> Void
    let paneWidth: Double
    let client: APIClient?
    let open: (URL) -> Void
    let onScroll: (Double, Double?) -> Void
    let active: Bool
    let actionFrames: [CGRect]
    let findBarHitRegion: CGRect?

    func update() {
        guard active else { return }
        host.client = client
        host.open = open
        host.onScroll = onScroll
        host.onImage = onImage
        host.apply(content, paneWidth: paneWidth)
        if let findSession {
            host.updateFind(.init(session: findSession, articleID: content.id, query: findQuery), onResult: onFindResult)
        }
    }
}

extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { host.web }
    func updateNSView(_ view: WKWebView, context: Context) { update(); host.viewportDidResize() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        // The document scrolls inside WebKit. Its current native frame must not
        // become a minimum height that pushes the reader header/footer offscreen.
        CGSize(width: proposal.width ?? 10, height: proposal.height ?? 10)
    }
    // The web view is shared; leaving it alone lets the next reader adopt it without a reload.
    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {}
}


extension View {
    func readerHeaderActionHitRegion() -> some View {
        contentShape(Rectangle())
    }
}

/// Selection makes the header an AppKit hit target above, rather than inside, the web view.
/// Route only wheel events in the visible overlap to WebKit, preserving their deltas and phases.
struct ReaderHeaderWheelBridge: NSViewRepresentable {
    let web: WKWebView

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.web = web }

    final class WheelView: NSView {
        weak var web: WKWebView?
        private var monitor: Any?
        private var forwardingGesture = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            forwardingGesture = false
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.forwardWheel(event, in: event.window) == true ? nil : event
            }
        }

        func forwardWheel(_ event: NSEvent, in eventWindow: NSWindow?) -> Bool {
            guard let web, let window, eventWindow === window, web.window === window, !web.isHidden else { return false }
            let point = event.locationInWindow
            // SwiftUI's clipping ancestor may report its viewport as our visibleRect.
            let overHeader = bounds.intersection(visibleRect).contains(convert(point, from: nil))
                && web.bounds.intersection(web.visibleRect).contains(web.convert(point, from: nil))
            if event.phase.isEmpty && event.momentumPhase.isEmpty {
                // Discrete mouse wheel ticks are independent of a trackpad gesture.
                guard overHeader else { return false }
            } else {
                // Keep sending the sequence to WebKit even after the header moves offscreen.
                if event.phase == .mayBegin || event.phase == .began { forwardingGesture = overHeader }
                guard forwardingGesture else { return false }
                if event.phase == .cancelled || event.momentumPhase == .ended { forwardingGesture = false }
            }
            web.scrollWheel(with: event)
            return true
        }
    }
}
#endif
