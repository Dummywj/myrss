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
    var onImageFeedback: (String) -> Void = { _ in }
    @ViewBuilder let header: (ReaderLayout) -> Header
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @Environment(\.openURL) private var openURL
    @Environment(\.readerFontSize) private var fontSize
    @Environment(\.readerFindBarFrame) private var findBarFrame
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let host = ReaderWebHost.shared
        let showsRetry = active && host.showsDocumentRetry(for: id)
        GeometryReader { viewport in
            let layout = ReaderLayout(viewportWidth: viewport.size.width, fontSize: fontSize)
            let origin = viewport.frame(in: .global).origin
            let findBarHitRegion = findBarFrame?.offsetBy(dx: -origin.x, dy: -origin.y)
            ZStack(alignment: .topLeading) {
                HTMLWebView(host: host,
                            content: ReaderWebContent(id: id, html: html, lead: lead, embed: embed, baseURL: baseURL,
                                                      fontSize: fontSize, theme: theme),
                            onImageFeedback: onImageFeedback,
                            findSession: findSession, findQuery: findQuery, onFindResult: onFindResult,
                            paneWidth: layout.width, client: connection.client, open: { openURL($0) },
                            onScroll: onScroll, active: active, findBarHitRegion: findBarHitRegion,
                            showsDocumentRetry: showsRetry,
                            headerView: AnyView(header(layout)
                                .frame(width: viewport.size.width, alignment: .topLeading)
                                .environment(\.readerTheme, theme)
                                .environment(\.readerFontSize, fontSize)
                                .environment(\.colorScheme, theme.palette.swiftUIColorScheme)
                                .environment(\.dynamicTypeSize, dynamicTypeSize)
                                .tint(theme.palette.accentColor)
                                .foregroundStyle(theme.palette.primaryTextColor)))
                    .frame(width: viewport.size.width, height: viewport.size.height)
                if showsRetry {
                    ErrorBanner(message: "正文显示失败。", requiresConnection: false, retry: { host.retryDocument(for: id) })
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .zIndex(2)
                }
            }
            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
            .clipped()
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
    }
}

@MainActor
private struct HTMLWebView {
    let host: ReaderWebHost
    let content: ReaderWebContent
    let onImageFeedback: (String) -> Void
    let findSession: UUID?
    let findQuery: String
    let onFindResult: (ReaderFindResult) -> Void
    let paneWidth: Double
    let client: APIClient?
    let open: (URL) -> Void
    let onScroll: (Double, Double?) -> Void
    let active: Bool
    let findBarHitRegion: CGRect?
    let showsDocumentRetry: Bool
    let headerView: AnyView

    func update() {
        guard active else { return }
        host.client = client
        host.open = open
        host.onScroll = onScroll
        host.onImageFeedback = onImageFeedback
        host.apply(content, paneWidth: paneWidth)
        if let findSession {
            host.updateFind(.init(session: findSession, articleID: content.id, query: findQuery), onResult: onFindResult)
        }
    }
}

extension HTMLWebView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ReaderWebViewController {
        ReaderWebViewController(host: host)
    }

    func updateUIViewController(_ controller: ReaderWebViewController, context: Context) {
        let view = controller.containerView
        view.updateContent = active ? { update() } : nil
        view.findBarHitRegion = active ? findBarHitRegion : nil
        view.showsDocumentRetry = showsDocumentRetry
        controller.updateHeader(headerView, active: active)
        if active { view.presentIfActive() } else { view.endPresentation() }
    }

    static func dismantleUIViewController(_ controller: ReaderWebViewController, coordinator: ()) {
        // Keep the old hierarchy untouched. Another container may own the web view already.
        let view = controller.containerView
        view.updateContent = nil
        view.findBarHitRegion = nil
        view.showsDocumentRetry = false
        view.endPresentation()
    }
}

@MainActor
final class ReaderWebViewController: UIViewController {
    let containerView: ReaderWebContainerView
    let headerHost: UIHostingController<AnyView>

    init(host: ReaderWebHost) {
        containerView = ReaderWebContainerView(host: host)
        headerHost = UIHostingController(rootView: AnyView(EmptyView()))
        super.init(nibName: nil, bundle: nil)
        headerHost.view.backgroundColor = .clear
        headerHost.view.isOpaque = false
        headerHost.safeAreaRegions = []
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        view = containerView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(headerHost)
        containerView.installHeaderView(headerHost.view) { [weak self] width in
            guard let self, width > 0 else { return 0 }
            let size = self.headerHost.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            return size.height.isFinite ? max(0, size.height) : 0
        }
        headerHost.didMove(toParent: self)
    }

    func updateHeader(_ rootView: AnyView, active: Bool) {
        headerHost.rootView = AnyView(
            rootView
                .onGeometryChange(for: Double.self) { $0.size.height } action: { [weak containerView] height in
                    containerView?.noteMeasuredHeaderHeight(height)
                }
        )
        containerView.setHeaderActive(active)
    }
}

@MainActor
final class ReaderWebContainerView: UIView, UIGestureRecognizerDelegate {
    private let host: ReaderWebHost
    private var lastViewportSize: CGSize?
    private var hasPresentedInWindow = false
    private weak var headerView: UIView?
    private var measureHeaderHeight: ((CGFloat) -> CGFloat)?
    private var headerActive = false
    private var headerHeight: CGFloat = 0
    private lazy var dismissSelectionTap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleDismissSelectionTap))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        return tap
    }()
    var updateContent: (() -> Void)?
    var findBarHitRegion: CGRect?
    var showsDocumentRetry = false

    init(host: ReaderWebHost) {
        self.host = host
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .clear
        addGestureRecognizer(dismissSelectionTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func installHeaderView(_ view: UIView, measureHeight: @escaping (CGFloat) -> CGFloat) {
        headerView = view
        measureHeaderHeight = measureHeight
        addSubview(view)
        updateHeaderLayout()
    }

    func setHeaderActive(_ active: Bool) {
        headerActive = active
        headerView?.isHidden = !active
        if active {
            updateHeaderLayout()
        }
    }

    func noteMeasuredHeaderHeight(_ height: Double) {
        guard headerActive, height.isFinite, height >= 0 else { return }
        let rounded = CGFloat(height)
        guard abs(rounded - headerHeight) >= 0.5 else { return }
        headerHeight = rounded
        if host.ownsPresentation(in: self) { host.setHeadHeight(Double(rounded)) }
        applyHeaderFrame(y: host.scroll.headerY)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Yield to the floating find bar and error retry banner above the viewport.
        if findBarHitRegion?.contains(point) == true { return false }
        if showsDocumentRetry, !(headerView?.frame.contains(point) ?? false) { return false }
        return super.point(inside: point, with: event)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        hasPresentedInWindow = false
        if window == nil { endPresentation() }
        presentIfActive()
    }

    func endPresentation() {
        if host.ownsPresentation(in: self) {
            host.scroll.onHeaderYChange = nil
            let pan = host.web.scrollView.panGestureRecognizer
            if pan.view === self {
                host.web.scrollView.addGestureRecognizer(pan)
            }
        }
        host.endPresentation(in: self)
    }

    func presentIfActive() {
        guard let updateContent, window != nil else { return }
        if host.web.superview !== self {
            // An outgoing container can still receive updates during a transition.
            guard !hasPresentedInWindow else { return }
            host.beginPresentation(in: self)
            host.web.accessibilityLabel = "文章正文"
            host.web.frame = bounds
            host.web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            insertSubview(host.web, at: 0)
        } else if !host.ownsPresentation(in: self) {
            host.beginPresentation(in: self)
        }
        let pan = host.web.scrollView.panGestureRecognizer
        if pan.view !== self {
            // Attach the web scroll view's pan recognizer to the shared container so vertical
            // drags starting over the selectable native header scroll the document natively.
            addGestureRecognizer(pan)
        }
        host.scroll.onHeaderYChange = { [weak self] y in
            self?.applyHeaderFrame(y: y)
        }
        hasPresentedInWindow = true
        updateHeaderLayout()
        updateContent()
        host.viewportDidResize()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateHeaderLayout()
        guard host.web.superview === self, lastViewportSize != bounds.size else { return }
        lastViewportSize = bounds.size
        host.viewportDidResize()
    }

    private func updateHeaderLayout() {
        guard headerActive, let headerView, bounds.width > 0 else { return }
        if let measureHeaderHeight {
            let measured = measureHeaderHeight(bounds.width)
            if measured > 0, abs(measured - headerHeight) >= 0.5 {
                headerHeight = measured
            }
        }
        if headerHeight > 0, host.ownsPresentation(in: self) {
            host.setHeadHeight(Double(headerHeight))
        }
        if headerView.superview === self {
            bringSubviewToFront(headerView)
        }
        applyHeaderFrame(y: host.scroll.headerY)
    }

    private func applyHeaderFrame(y: Double) {
        guard let headerView, bounds.width > 0 else { return }
        let target = CGRect(x: 0, y: CGFloat(y), width: bounds.width, height: headerHeight)
        if headerView.frame != target {
            headerView.frame = target
        }
        if target.maxY <= 0 {
            resignHeaderSelection(in: headerView)
        }
    }

    private func resignHeaderSelection(in view: UIView) {
        if let textView = activeHeaderTextView(in: view) {
            textView.selectedRange = NSRange(location: 0, length: 0)
            textView.resignFirstResponder()
        }
    }

    private func activeHeaderTextView(in view: UIView) -> SelectableHeaderTextView? {
        if let textView = view as? SelectableHeaderTextView, textView.isFirstResponder {
            return textView
        }
        for child in view.subviews {
            if let found = activeHeaderTextView(in: child) { return found }
        }
        return nil
    }

    @objc private func handleDismissSelectionTap() {
        guard let headerView else { return }
        resignHeaderSelection(in: headerView)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissSelectionTap else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard let headerView, let active = activeHeaderTextView(in: headerView) else { return false }
        let location = gestureRecognizer.location(in: active)
        // Leave generous clearance around the text view so dragging or tapping selection handles is never interrupted.
        return !active.bounds.insetBy(dx: -24, dy: -24).contains(location)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === dismissSelectionTap
    }
}
