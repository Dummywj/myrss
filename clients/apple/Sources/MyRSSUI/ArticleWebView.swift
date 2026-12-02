import MyRSSKit
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit

extension EnvironmentValues {
    @Entry var readerFindBarFrame: CGRect?
}
#endif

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
    var readingMode: ReaderReadingMode = .scroll
    var columnsPerSpread = 1
    var pagedTitle = ""
    var pagedMeta = ""
    var onCenterTap: () -> Void = {}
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
    #if os(iOS)
    @Environment(\.readerFindBarFrame) private var findBarFrame
    @State private var actionFrames: [CGRect] = []
    #else
    private let actionFrames: [CGRect] = []
    #endif

    var body: some View {
        let host = ReaderWebHost.shared
        GeometryReader { viewport in
            let layout = ReaderLayout(viewportWidth: viewport.size.width, fontSize: fontSize)
            #if os(iOS)
            let origin = viewport.frame(in: .global).origin
            let findBarHitRegion = findBarFrame?.offsetBy(dx: -origin.x, dy: -origin.y)
            #else
            let findBarHitRegion: CGRect? = nil
            #endif
            ZStack(alignment: .topLeading) {
                HTMLWebView(host: host,
                            content: ReaderWebContent(id: id, html: html, lead: lead, embed: embed, baseURL: baseURL,
                                                      fontSize: fontSize, dark: colorScheme == .dark, readingMode: readingMode,
                                                      columnsPerSpread: columnsPerSpread, pagedTitle: pagedTitle, pagedMeta: pagedMeta),
                            onImage: onImage,
                            onImageFeedback: onImageFeedback,
                            findSession: findSession, findQuery: findQuery, onFindResult: onFindResult,
                            paneWidth: layout.width, client: connection.client, open: { openURL($0) },
                            onScroll: onScroll, onCenterTap: onCenterTap, active: active,
                            actionFrames: readingMode == .scroll ? actionFrames : [],
                            findBarHitRegion: findBarHitRegion)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .accessibilityLabel("文章正文")
                if readingMode == .scroll {
                    HeaderOverlay(scroll: host.scroll, host: host, active: active) { header(layout) }
                        .frame(width: viewport.size.width, alignment: .topLeading)
                        #if os(iOS)
                        .zIndex(1)
                        #endif
                }
            }
            #if os(iOS)
            .onPreferenceChange(ReaderHeaderActionFrames.self) { actionFrames = $0 }
            #endif
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
            .overlay(alignment: .bottom) {
                if readingMode == .paged { ReaderPageIndicator(state: host.pages) }
            }
        }
        #if os(iOS)
        .ignoresSafeArea(.container, edges: readingMode == .scroll ? [.top, .bottom] : [])
        #endif
    }
}

private struct ReaderPageIndicator: View {
    let state: ReaderPageState

    var body: some View {
        if let pagination = state.pagination {
            Text(pagination.pageLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.bottom, 9)
                .allowsHitTesting(false)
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
        #if os(macOS)
        // AppKit has no top reserve. Preserve the selectable header's native wheel-bridge geometry.
        measuredHeader.offset(y: scroll.reserve - scroll.offset)
        #else
        HeaderPlacement(y: scroll.reserve - scroll.offset) { measuredHeader }
        #endif
    }

    private var measuredHeader: some View {
        content()
            #if os(macOS)
            .background(ReaderHeaderWheelBridge(web: host.web))
            #else
            .coordinateSpace(name: ReaderHeaderActionFrames.coordinateSpace)
            #endif
            .onGeometryChange(for: Double?.self) { [active] geometry in
                active ? geometry.size.height : nil
            } action: { height in
                if let height { host.setHeadHeight(height) }
            }
    }
}

#if os(iOS)
/// Place the header in layout coordinates so the visible buttons stay in the overlay's hit-test bounds.
private struct HeaderPlacement: Layout {
    let y: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let header = subviews.first else { return .zero }
        let size = header.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: max(0, size.height + y))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.minY + y), anchor: .topLeading,
                              proposal: ProposedViewSize(width: proposal.width, height: nil))
    }
}
#endif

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
    let onCenterTap: () -> Void
    let active: Bool
    let actionFrames: [CGRect]
    let findBarHitRegion: CGRect?

    func update() {
        guard active else { return }
        host.client = client
        host.open = open
        host.onScroll = onScroll
        host.onCenterTap = onCenterTap
        host.onImage = onImage
        #if os(iOS)
        host.onImageFeedback = onImageFeedback
        #endif
        host.apply(content, paneWidth: paneWidth)
        if let findSession {
            host.updateFind(.init(session: findSession, articleID: content.id, query: findQuery), onResult: onFindResult)
        }
    }
}

#if os(macOS)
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
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderWebContainerView {
        ReaderWebContainerView(host: host)
    }

    func updateUIView(_ view: ReaderWebContainerView, context: Context) {
        view.updateContent = active ? { update() } : nil
        view.actionFrames = active ? actionFrames : []
        view.findBarHitRegion = active ? findBarHitRegion : nil
        view.presentIfActive()
    }

    static func dismantleUIView(_ view: ReaderWebContainerView, coordinator: ()) {
        // Keep the old hierarchy untouched. Another container may own the web view already.
        view.updateContent = nil
        view.actionFrames = []
        view.findBarHitRegion = nil
    }
}

private final class ReaderWebContainerView: UIView {
    private let host: ReaderWebHost
    private var lastViewportSize: CGSize?
    private var hasPresentedInWindow = false
    var updateContent: (() -> Void)?
    var actionFrames: [CGRect] = []
    var findBarHitRegion: CGRect?

    init(host: ReaderWebHost) {
        self.host = host
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // The native web view yields to the floating card and header buttons.
        if findBarHitRegion?.contains(point) == true { return false }
        let headerPoint = CGPoint(x: point.x, y: point.y - host.scroll.reserve + host.scroll.offset)
        if actionFrames.contains(where: { $0.contains(headerPoint) }) { return false }
        return super.point(inside: point, with: event)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        hasPresentedInWindow = false
        presentIfActive()
    }

    func presentIfActive() {
        guard let updateContent, window != nil else { return }
        if host.web.superview !== self {
            // An outgoing container can still receive updates during a transition.
            guard !hasPresentedInWindow else { return }
            host.beginPresentation(preserveProgress: UIDevice.current.userInterfaceIdiom == .pad)
            host.web.frame = bounds
            host.web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(host.web)
        }
        hasPresentedInWindow = true
        updateContent()
        host.viewportDidResize()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard host.web.superview === self, lastViewportSize != bounds.size else { return }
        lastViewportSize = bounds.size
        host.viewportDidResize()
    }
}
#endif

#if os(iOS)
private struct ReaderHeaderActionFrames: PreferenceKey {
    static let coordinateSpace = "readerHeader"
    static let defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value += nextValue()
    }
}
#endif

extension View {
    func readerHeaderActionHitRegion() -> some View {
        contentShape(Rectangle())
            #if os(iOS)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: ReaderHeaderActionFrames.self,
                                           value: [geometry.frame(in: .named(ReaderHeaderActionFrames.coordinateSpace))])
                }
                .allowsHitTesting(false)
            }
            #endif
    }
}

#if os(macOS)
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
