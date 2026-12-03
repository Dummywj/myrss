#if canImport(UIKit)
import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import WebKit
import UIKit

extension EnvironmentValues {
    @Entry var readerFindBarFrame: CGRect?
}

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
    @Environment(\.readerFindBarFrame) private var findBarFrame
    @State private var actionFrames: [CGRect] = []

    var body: some View {
        let host = ReaderWebHost.shared
        GeometryReader { viewport in
            let layout = ReaderLayout(viewportWidth: viewport.size.width, fontSize: fontSize)
            let origin = viewport.frame(in: .global).origin
            let findBarHitRegion = findBarFrame?.offsetBy(dx: -origin.x, dy: -origin.y)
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
                    .zIndex(1)
            }
            .onPreferenceChange(ReaderHeaderActionFrames.self) { actionFrames = $0 }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }
}

/// Reads the scroll offset itself, so scrolling re-renders only this small view and never the reader.
private struct HeaderOverlay<Content: View>: View {
    let scroll: ReaderScrollState
    let host: ReaderWebHost
    let active: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HeaderPlacement(y: scroll.reserve - scroll.offset) { measuredHeader }
    }

    private var measuredHeader: some View {
        content()
            .coordinateSpace(name: ReaderHeaderActionFrames.coordinateSpace)
            .onGeometryChange(for: Double?.self) { [active] geometry in
                active ? geometry.size.height : nil
            } action: { height in
                if let height { host.setHeadHeight(height) }
            }
    }
}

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
        host.onImageFeedback = onImageFeedback
        host.apply(content, paneWidth: paneWidth)
        if let findSession {
            host.updateFind(.init(session: findSession, articleID: content.id, query: findQuery), onResult: onFindResult)
        }
    }
}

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
            host.beginPresentation()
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

private struct ReaderHeaderActionFrames: PreferenceKey {
    static let coordinateSpace = "readerHeader"
    static let defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value += nextValue()
    }
}

extension View {
    func readerHeaderActionHitRegion() -> some View {
        contentShape(Rectangle())
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: ReaderHeaderActionFrames.self,
                                           value: [geometry.frame(in: .named(ReaderHeaderActionFrames.coordinateSpace))])
                }
                .allowsHitTesting(false)
            }
    }
}

#endif
