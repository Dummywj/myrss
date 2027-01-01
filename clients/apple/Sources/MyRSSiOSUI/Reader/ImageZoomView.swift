import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit
import WebKit

struct ImageZoomSource {
    let image: CGRect
    let clip: CGRect
}

/// Keeps the article in place for the shared image transition and gives UIKit
/// a presenting controller for the viewer's menu and system sheets.
@MainActor
final class ImageZoomController: UIViewController {
    let zoomView: ImageZoomView

    init(zoomView: ImageZoomView) {
        self.zoomView = zoomView
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        zoomView.isPresentingAction = { [weak self] in self?.presentedViewController != nil }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() { view = zoomView }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        zoomView.theme.isDark ? .lightContent : .darkContent
    }
    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(close))]
    }

    @objc private func close() { zoomView.close() }
}

@MainActor
final class ImageZoomView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    let articleID: String
    let theme: ReaderTheme
    var onClose: (() -> Void)?
    var resolveDestination: ((@escaping (ImageZoomSource?) -> Void) -> Void)?
    var isPresentingAction: () -> Bool = { false }

    private var transition = ReaderImageTransitionState()
    private var deadline: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var imageSize: CGSize?
    private var renderedSize: CGSize?
    private var viewportSize: CGSize = .zero

    private let backdrop = UIView()
    private let statusBackground = UIView()
    private let clip = UIView()
    private let motion = UIView()
    private let scroll = UIScrollView()
    private let canvas = UIView()
    private let preview = UIImageView()
    private let closeButton = UIButton(type: .system)
    private let feedbackLabel = UILabel()
    private let feedbackBackground = UIView()
    private let errorLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let renderer: ZoomImageRenderer
    private var actionSource: String
    private var gallery: ReaderImageGallery?
    private var paging = false
    private let client: APIClient?
    private lazy var singleTap = UITapGestureRecognizer(target: self, action: #selector(close))
    private lazy var doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
    private lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(dragChanged(_:)))

    init(articleID: String, source: String, variant: String?, client: APIClient?, preview image: UIImage?,
         imageSize: CGSize?, theme: ReaderTheme = .original, gallery: ReaderImageGallery? = nil) {
        self.gallery = gallery
        self.articleID = articleID
        self.theme = theme
        self.imageSize = imageSize ?? image?.size
        let palette = theme.imageViewerPalette
        renderer = ZoomImageRenderer(source: source, variant: variant, client: client,
                                     background: palette.background, isDark: palette.colorScheme == .dark)
        actionSource = variant ?? source
        self.client = client
        super.init(frame: .zero)
        clipsToBounds = true
        accessibilityViewIsModal = true
        let background = UIColor(Color(hex: palette.background))
        let controlBackground = UIColor(Color(hex: palette.controlBackground))
        let controlForeground = UIColor(Color(hex: palette.controlForeground))
        backdrop.backgroundColor = background
        backdrop.alpha = 0
        addSubview(backdrop)
        addSubview(clip)
        clip.clipsToBounds = true
        clip.addSubview(motion)
        motion.addSubview(scroll)
        scroll.addSubview(canvas)
        scroll.delegate = self
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.delaysContentTouches = false
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 8
        scroll.bouncesZoom = true
        scroll.clipsToBounds = false
        canvas.backgroundColor = background
        canvas.accessibilityLabel = "完整图片"
        updatePageValue()
        canvas.accessibilityTraits = .image
        canvas.addInteraction(UIContextMenuInteraction(delegate: self))

        preview.image = image
        preview.contentMode = .scaleAspectFit
        preview.frame = canvas.bounds
        preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.addSubview(preview)
        let web = renderer.web
        web.frame = canvas.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.alpha = 0
        canvas.addSubview(web)
        renderer.onLoad = { [weak self] size in self?.imageDidLoad(size) }
        renderer.onFailure = { [weak self] in
            guard let self else { return }
            spinner.stopAnimating()
            errorLabel.isHidden = preview.image != nil
        }

        // Pinch and pan can move image pixels behind the status bar.
        statusBackground.backgroundColor = background
        statusBackground.alpha = 0
        statusBackground.isUserInteractionEnabled = false
        addSubview(statusBackground)

        closeButton.setImage(UIImage(systemName: "xmark",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        closeButton.tintColor = controlForeground
        closeButton.backgroundColor = controlBackground
        closeButton.layer.borderColor = UIColor(Color(hex: palette.controlBorder)).cgColor
        closeButton.layer.borderWidth = 1
        closeButton.layer.cornerRadius = 22
        closeButton.accessibilityLabel = "关闭"
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        closeButton.alpha = 0
        addSubview(closeButton)

        errorLabel.text = "图片加载失败，请关闭后重试"
        errorLabel.textColor = controlForeground
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        addSubview(errorLabel)
        spinner.color = controlForeground
        addSubview(spinner)
        feedbackBackground.backgroundColor = controlBackground
        feedbackBackground.layer.cornerRadius = 16
        feedbackBackground.isUserInteractionEnabled = false
        feedbackBackground.isHidden = true
        addSubview(feedbackBackground)
        feedbackLabel.font = .preferredFont(forTextStyle: .subheadline)
        feedbackLabel.adjustsFontForContentSizeCategory = true
        feedbackLabel.textColor = UIColor(Color(hex: palette.feedbackForeground))
        feedbackLabel.numberOfLines = 0
        feedbackLabel.textAlignment = .center
        feedbackBackground.addSubview(feedbackLabel)

        doubleTap.numberOfTapsRequired = 2
        singleTap.require(toFail: doubleTap)
        drag.maximumNumberOfTouches = 1
        scroll.panGestureRecognizer.require(toFail: drag)
        for recognizer in [singleTap, doubleTap, drag] {
            recognizer.delegate = self
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    @discardableResult
    func start(from source: ImageZoomSource?, awaitingSnapshot: Bool) -> Bool {
        guard transition.phase == .preparing else { return false }
        layoutIfNeeded()
        if preview.image == nil { spinner.startAnimating() }
        renderer.load()
        if awaitingSnapshot {
            deadline = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.open(from: nil)
            }
        } else {
            open(from: source)
        }
        return true
    }

    func useSnapshot(_ image: UIImage?, source: ImageZoomSource) {
        guard transition.phase == .preparing else { return }
        preview.image = image
        if image != nil {
            spinner.stopAnimating()
            errorLabel.isHidden = true
        }
        open(from: image == nil ? nil : source)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        let safe = safeAreaLayoutGuide.layoutFrame
        statusBackground.frame = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: safe.minY)
        closeButton.frame = CGRect(x: safe.maxX - 56, y: safe.minY + 8, width: 44, height: 44)
        let maxTextWidth = max(0, min(320, safe.width - 48))
        let size = feedbackLabel.sizeThatFits(CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude))
        let width = min(maxTextWidth, ceil(size.width))
        let height = ceil(size.height)
        feedbackBackground.frame = CGRect(x: safe.midX - width / 2 - 12, y: closeButton.frame.maxY + 8,
                                          width: width + 24, height: height + 16)
        feedbackLabel.frame = feedbackBackground.bounds.insetBy(dx: 12, dy: 8)
        errorLabel.frame = safe.insetBy(dx: 16, dy: 0)
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard bounds.size != viewportSize else { return }
        if viewportSize != .zero { transition.invalidateSource() }
        viewportSize = bounds.size
        if transition.phase == .closing { return }

        // Layout resets any zoom and makes the old source geometry stale after a resize.
        motion.layer.removeAllAnimations()
        clip.layer.removeAllAnimations()
        motion.bounds = bounds
        motion.transform = .identity
        motion.center = CGPoint(x: bounds.midX, y: bounds.midY)
        setClip(bounds)
        scroll.frame = bounds
        fitCanvas()
        if transition.finishOpening() { finishOpen() }
        if transition.phase == .resolvingDestination { dismiss(to: nil) }
    }

    private func fitCanvas() {
        scroll.setZoomScale(1, animated: false)
        let fit = imageSize.flatMap { ReaderImageTransitionGeometry.aspectFit($0, in: bounds) } ?? bounds
        canvas.frame = fit
        scroll.contentSize = fit.size
        scroll.contentOffset = .zero
    }

    private func open(from source: ImageZoomSource?) {
        guard transition.beginOpening() else { return }
        deadline?.cancel()
        let target = !transition.sourceInvalidated && !UIAccessibility.isReduceMotionEnabled ? source : nil
        if let target, preview.image != nil, let window {
            alignImage(with: convert(target.image, from: window))
            setClip(convert(target.clip, from: window))
        } else {
            motion.transform = CGAffineTransform(scaleX: 0.86, y: 0.86)
            motion.alpha = 0
        }
        animate {
            self.alignImage(with: nil)
            self.setClip(self.bounds)
            self.motion.alpha = 1
            self.setBackdropAlpha(1)
            self.closeButton.alpha = 1
        } completion: { [weak self] in
            guard let self, transition.finishOpening() else { return }
            finishOpen()
        }
    }

    private func finishOpen() {
        if let renderedSize { revealWebImage(renderedSize) }
        canvas.isAccessibilityElement = preview.image != nil || renderedSize != nil
        UIAccessibility.post(notification: .screenChanged, argument: closeButton)
    }

    private func imageDidLoad(_ size: CGSize) {
        renderedSize = size
        if transition.phase == .open { revealWebImage(size) }
    }

    private func revealWebImage(_ size: CGSize) {
        // Inline variants normally have the same aspect as the original. Keep the
        // user's zoom position when the original replaces an equivalent preview.
        if let imageSize, abs(imageSize.width / imageSize.height - size.width / size.height) < 0.005 {
            self.imageSize = size
        } else {
            imageSize = size
            fitCanvas()
        }
        errorLabel.isHidden = true
        spinner.stopAnimating()
        canvas.isAccessibilityElement = true
        renderer.web.alpha = 1
        preview.image = nil
    }

    @objc fileprivate func close() {
        guard !isPresentingAction(), transition.requestClose() else { return }
        deadline?.cancel()
        scroll.isUserInteractionEnabled = false
        guard !transition.sourceInvalidated, !UIAccessibility.isReduceMotionEnabled, let resolveDestination else {
            dismiss(to: nil)
            return
        }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.dismiss(to: nil)
        }
        resolveDestination { [weak self] destination in self?.dismiss(to: destination) }
    }

    private func dismiss(to source: ImageZoomSource?) {
        guard transition.beginClosing() else { return }
        deadline?.cancel()
        let destination = transition.sourceInvalidated ? nil : source
        animate {
            if let destination, let window = self.window {
                self.alignImage(with: self.convert(destination.image, from: window))
                self.setClip(self.convert(destination.clip, from: window))
            } else {
                self.alignImage(with: nil)
                self.motion.transform = CGAffineTransform(scaleX: 0.86, y: 0.86)
                self.motion.alpha = 0
            }
            self.setBackdropAlpha(0)
            self.closeButton.alpha = 0
            self.feedbackBackground.alpha = 0
            self.errorLabel.alpha = 0
            self.spinner.alpha = 0
        } completion: { [weak self] in self?.cancel() }
    }

    func cancel() {
        guard transition.phase != .closed else { return }
        transition.finish()
        deadline?.cancel()
        feedbackTask?.cancel()
        renderer.stop()
        onClose?()
        onClose = nil
    }

    private func alignImage(with target: CGRect?) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let image = canvas.convert(canvas.bounds, to: motion)
        guard let target, !image.isEmpty else {
            motion.transform = .identity
            motion.center = center
            return
        }
        let sx = target.width / image.width
        let sy = target.height / image.height
        motion.transform = CGAffineTransform(scaleX: sx, y: sy)
        motion.center = CGPoint(x: target.midX - (image.midX - motion.bounds.midX) * sx,
                                y: target.midY - (image.midY - motion.bounds.midY) * sy)
    }

    private func setClip(_ rect: CGRect) {
        // Move the clipping edges without moving the coordinate system of the image.
        clip.bounds = rect
        clip.center = CGPoint(x: rect.midX, y: rect.midY)
    }

    private func setBackdropAlpha(_ alpha: CGFloat) {
        backdrop.alpha = alpha
        statusBackground.alpha = alpha
    }

    private func animate(_ changes: @escaping () -> Void, completion: @escaping () -> Void = {}) {
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: reduceMotion ? 0.18 : 0.36, delay: 0,
                       usingSpringWithDamping: reduceMotion ? 1 : 0.86, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: changes) { _ in
            completion()
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        canvas.center = CGPoint(x: max(scroll.bounds.width, canvas.frame.width) / 2,
                                y: max(scroll.bounds.height, canvas.frame.height) / 2)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = touch.view else { return false }
        return view !== closeButton && !view.isDescendant(of: closeButton)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard !isPresentingAction() else { return false }
        if gestureRecognizer === singleTap {
            return transition.phase == .open || transition.phase == .opening
        }
        guard gestureRecognizer === doubleTap || gestureRecognizer === drag else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard transition.phase == .open else { return false }
        if gestureRecognizer === drag {
            let velocity = drag.velocity(in: self)
            paging = abs(velocity.x) > abs(velocity.y) && (gallery?.sources.count ?? 0) > 1
            return scroll.zoomScale <= 1.01 && !scroll.isZooming && (paging || velocity.y > abs(velocity.x))
        }
        return canvas.bounds.contains(gestureRecognizer.location(in: canvas))
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard transition.phase == .open, !isPresentingAction(), preview.image != nil || renderedSize != nil,
              !scroll.isZooming, !scroll.isDragging else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return ReaderImageActions.menu(source: actionSource, client: client, anchor: canvas) { [weak self] in
                self?.showFeedback($0)
            }
        }
    }

    @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
        if scroll.zoomScale > 1.01 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = tap.location(in: canvas)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }

    @objc private func dragChanged(_ pan: UIPanGestureRecognizer) {
        guard transition.phase == .open else { return }
        let progress = pan.translation(in: self)
        if paging {
            switch pan.state {
            case .began, .changed:
                motion.transform = CGAffineTransform(translationX: progress.x * 0.55, y: 0)
            case .ended, .cancelled, .failed:
                if pan.state == .ended && (abs(progress.x) > 65 || abs(pan.velocity(in: self).x) > 650) {
                    page(by: progress.x < 0 ? 1 : -1)
                }
                animate { self.motion.transform = .identity }
            default: break
            }
            return
        }
        let distance = max(0, progress.y)
        switch pan.state {
        case .began, .changed:
            motion.transform = CGAffineTransform(translationX: progress.x * 0.35, y: distance)
            setBackdropAlpha(max(0.3, 1 - distance / 380))
        case .ended where distance > 120 || (distance > 35 && pan.velocity(in: self).y > 900):
            close()
        case .ended, .cancelled, .failed:
            animate {
                self.motion.transform = .identity
                self.setBackdropAlpha(1)
            }
        default:
            break
        }
    }

    private func updatePageValue() {
        if let gallery, gallery.sources.count > 1 {
            canvas.accessibilityValue = "\(gallery.index + 1) / \(gallery.sources.count)"
        }
    }

    private func page(by offset: Int) {
        guard var gallery, gallery.move(by: offset),
              let next = ReaderImageActions.resolveSource(gallery.source) else { return }
        self.gallery = gallery
        transition.invalidateSource()
        actionSource = gallery.source
        preview.image = nil
        imageSize = nil
        renderedSize = nil
        canvas.isAccessibilityElement = false
        updatePageValue()
        renderer.web.alpha = 0
        errorLabel.isHidden = true
        spinner.startAnimating()
        motion.transform = CGAffineTransform(translationX: CGFloat(offset) * bounds.width * 0.35, y: 0)
        renderer.load(next)
    }

    private func showFeedback(_ message: String) {
        feedbackTask?.cancel()
        feedbackLabel.text = message
        feedbackBackground.isHidden = false
        setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: message)
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.feedbackBackground.isHidden = true
        }
    }
}

@MainActor
private final class ZoomImageRenderer: NSObject, WKScriptMessageHandler {
    let web: WKWebView
    var onLoad: ((CGSize) -> Void)?
    var onFailure: (() -> Void)?
    private var source: String
    private var variant: String?
    private var generation = 0

    private let background: String
    private let isDark: Bool

    init(source: String, variant: String?, client: APIClient?, background: String, isDark: Bool) {
        self.source = source
        self.variant = variant
        self.background = background
        self.isDark = isDark
        let configuration = WKWebViewConfiguration()
        let handler = ImageSchemeHandler()
        handler.client = client
        configuration.setURLSchemeHandler(handler, forURLScheme: "myrss-image")
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.decodeImage,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "zoom")
        // The canvas owns hit testing. WebKit only decodes and paints the image.
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.scrollView.pinchGestureRecognizer?.isEnabled = false
    }

    func load(_ next: ReaderImageSource? = nil) {
        if let next {
            source = next.canonicalSource
            variant = next.fallbackVariantSource
        }
        generation += 1
        let colorScheme = isDark ? "dark" : "light"
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none';img-src myrss-image:;style-src 'unsafe-inline'">
        <style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:\(background);color-scheme:\(colorScheme)}
        img{display:block;width:100%;height:100%;object-fit:contain;-webkit-user-select:none;user-select:none}</style></head>
        <body id="content" data-generation="\(generation)"><img src="\(Self.proxy(source))" data-variant="\(variant.map(Self.proxy) ?? "")" alt="完整图片"></body></html>
        """
        web.loadHTMLString(html, baseURL: nil)
    }

    func stop() {
        web.stopLoading()
        web.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    private static func proxy(_ source: String) -> String {
        var url = URLComponents()
        url.scheme = "myrss-image"
        url.host = "proxy"
        url.queryItems = [.init(name: "url", value: source)]
        return ArticleHTML.escape(url.string ?? "")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              body["generation"] as? Int == generation else { return }
        if let size = body["size"] as? [Double], size.count == 2, size[0] > 0, size[1] > 0 {
            onLoad?(CGSize(width: size[0], height: size[1]))
        } else {
            onFailure?()
        }
    }

    private static let decodeImage = #"""
    (async () => {
      const image = document.querySelector('#content img');
      const ready = window.webkit.messageHandlers.zoom;
      const generation = Number(document.body.dataset.generation);
      try {
        try {
          await image.decode();
        } catch (error) {
          if (!image.dataset.variant) throw error;
          image.src = image.dataset.variant;
          await image.decode();
        }
        requestAnimationFrame(() => requestAnimationFrame(() =>
          ready.postMessage({generation, size: [image.naturalWidth, image.naturalHeight]})));
      } catch {
        ready.postMessage({generation});
      }
    })();
    """#
}
