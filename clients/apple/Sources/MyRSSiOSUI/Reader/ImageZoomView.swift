import MyRSSKit
import MyRSSSharedUI
import UIKit
import WebKit

struct ImageZoomSource {
    let image: CGRect
    let clip: CGRect
}

/// A sibling above the source window's root view, underneath UIKit's modal presentations.
@MainActor
final class ImageZoomView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let articleID: String
    var onClose: (() -> Void)?
    var resolveDestination: ((@escaping (ImageZoomSource?) -> Void) -> Void)?

    private var transition = ReaderImageTransitionState()
    private var deadline: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var imageSize: CGSize?
    private var renderedSize: CGSize?
    private var viewportSize: CGSize = .zero

    private let backdrop = UIView()
    private let clip = UIView()
    private let motion = UIView()
    private let scroll = UIScrollView()
    private let canvas = UIView()
    private let preview = UIImageView()
    private let closeButton = UIButton(type: .system)
    private let feedbackLabel = UILabel()
    private let errorLabel = UILabel()
    private let renderer: ZoomImageRenderer
    private lazy var singleTap = UITapGestureRecognizer(target: self, action: #selector(close))
    private lazy var doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
    private lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(dragChanged(_:)))

    init(articleID: String, source: String, variant: String?, client: APIClient?, preview image: UIImage?,
         imageSize: CGSize?, frame: CGRect) {
        self.articleID = articleID
        self.imageSize = imageSize ?? image?.size
        renderer = ZoomImageRenderer(source: source, variant: variant, client: client)
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipsToBounds = true
        accessibilityViewIsModal = true
        backdrop.backgroundColor = .black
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
            guard let self, preview.image == nil else { return }
            errorLabel.isHidden = false
        }
        renderer.onFeedback = { [weak self] in self?.showFeedback($0) }

        closeButton.setImage(UIImage(systemName: "xmark.circle.fill",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 26)), for: .normal)
        closeButton.tintColor = .white
        closeButton.backgroundColor = .black.withAlphaComponent(0.45)
        closeButton.layer.cornerRadius = 22
        closeButton.accessibilityLabel = "关闭"
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        closeButton.alpha = 0
        addSubview(closeButton)

        errorLabel.text = "图片加载失败，请关闭后重试"
        errorLabel.textColor = .white
        errorLabel.textAlignment = .center
        errorLabel.isHidden = true
        addSubview(errorLabel)
        feedbackLabel.font = .preferredFont(forTextStyle: .subheadline)
        feedbackLabel.textColor = .white
        feedbackLabel.textAlignment = .center
        feedbackLabel.backgroundColor = UIColor.black.withAlphaComponent(0.8)
        feedbackLabel.layer.cornerRadius = 16
        feedbackLabel.clipsToBounds = true
        feedbackLabel.isHidden = true
        addSubview(feedbackLabel)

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

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(close))]
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    func present(above root: UIView, in container: UIView, source: ImageZoomSource?, awaitingSnapshot: Bool) {
        container.insertSubview(self, aboveSubview: root)
        becomeFirstResponder()
        layoutIfNeeded()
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
    }

    func useSnapshot(_ image: UIImage?, source: ImageZoomSource) {
        guard transition.phase == .preparing else { return }
        preview.image = image
        open(from: image == nil ? nil : source)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        let safe = safeAreaLayoutGuide.layoutFrame
        closeButton.frame = CGRect(x: safe.maxX - 56, y: safe.minY + 8, width: 44, height: 44)
        feedbackLabel.frame = CGRect(x: safe.midX - 110, y: safe.minY + 16, width: 220, height: 34)
        errorLabel.frame = bounds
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
            self.backdrop.alpha = 1
            self.closeButton.alpha = 1
        } completion: { [weak self] in
            guard let self, transition.finishOpening() else { return }
            finishOpen()
        }
    }

    private func finishOpen() {
        if let renderedSize { revealWebImage(renderedSize) }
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
        renderer.web.alpha = 1
        preview.image = nil
    }

    @objc private func close() {
        guard transition.requestClose() else { return }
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
            self.backdrop.alpha = 0
            self.closeButton.alpha = 0
            self.feedbackLabel.alpha = 0
            self.errorLabel.alpha = 0
        } completion: { [weak self] in self?.cancel() }
    }

    func cancel() {
        guard transition.phase != .closed else { return }
        transition.finish()
        deadline?.cancel()
        feedbackTask?.cancel()
        renderer.stop()
        removeFromSuperview()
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
        if gestureRecognizer === singleTap {
            return transition.phase == .open || transition.phase == .opening
        }
        guard gestureRecognizer === doubleTap || gestureRecognizer === drag else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard transition.phase == .open else { return false }
        if gestureRecognizer === drag {
            let velocity = drag.velocity(in: self)
            return scroll.zoomScale <= 1.01 && !scroll.isZooming && velocity.y > abs(velocity.x)
        }
        return canvas.bounds.contains(gestureRecognizer.location(in: canvas))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // WebKit can observe taps and long presses for its native menu. The
        // overlay's single/double dependency and the scroll view own zooming.
        guard gestureRecognizer === singleTap || gestureRecognizer === doubleTap,
              let otherView = otherGestureRecognizer.view else { return false }
        return otherView.isDescendant(of: renderer.web)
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
        let distance = max(0, progress.y)
        switch pan.state {
        case .began, .changed:
            motion.transform = CGAffineTransform(translationX: progress.x * 0.35, y: distance)
            backdrop.alpha = max(0.3, 1 - distance / 380)
        case .ended where distance > 120 || (distance > 35 && pan.velocity(in: self).y > 900):
            close()
        case .ended, .cancelled, .failed:
            animate {
                self.motion.transform = .identity
                self.backdrop.alpha = 1
            }
        default:
            break
        }
    }

    private func showFeedback(_ message: String) {
        feedbackTask?.cancel()
        feedbackLabel.text = message
        feedbackLabel.isHidden = false
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.feedbackLabel.isHidden = true
        }
    }
}

@MainActor
private final class ZoomImageRenderer: NSObject, WKUIDelegate, WKScriptMessageHandler {
    let web: WKWebView
    var onLoad: ((CGSize) -> Void)?
    var onFailure: (() -> Void)?
    var onFeedback: ((String) -> Void)?
    private let source: String
    private let variant: String?
    private let contextMenu = ReaderImageContextMenu()

    init(source: String, variant: String?, client: APIClient?) {
        self.source = source
        self.variant = variant
        let configuration = WKWebViewConfiguration()
        let handler = ImageSchemeHandler()
        handler.client = client
        configuration.setURLSchemeHandler(handler, forURLScheme: "myrss-image")
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(
            source: ReaderImageInteraction.install + ReaderImageInteraction.useNativeImageMenus + Self.decodeImage,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "zoom")
        web.uiDelegate = self
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.scrollView.pinchGestureRecognizer?.isEnabled = false
        contextMenu.attach(to: web, contentController: configuration.userContentController)
        contextMenu.client = { client }
        contextMenu.sourceOverride = variant ?? source
        contextMenu.feedback = { [weak self] in self?.onFeedback?($0) }
    }

    func load() {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none';img-src myrss-image:;style-src 'unsafe-inline'">
        <style>html,body{margin:0;width:100%;height:100%;overflow:hidden}
        img{display:block;width:100%;height:100%;object-fit:contain;-webkit-user-select:none;user-select:none}</style></head>
        <body id="content"><img src="\(Self.proxy(source))" data-variant="\(variant.map(Self.proxy) ?? "")" alt="完整图片"></body></html>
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
        guard message.frameInfo.isMainFrame else { return }
        if let size = message.body as? [Double], size.count == 2, size[0] > 0, size[1] > 0 {
            onLoad?(CGSize(width: size[0], height: size[1]))
        } else {
            onFailure?()
        }
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void) {
        completionHandler(contextMenu.configuration(source: variant ?? source))
    }

    private static let decodeImage = #"""
    (async () => {
      const image = document.querySelector('#content img');
      const ready = window.webkit.messageHandlers.zoom;
      try {
        try {
          await image.decode();
        } catch (error) {
          if (!image.dataset.variant) throw error;
          image.src = image.dataset.variant;
          await image.decode();
        }
        requestAnimationFrame(() => requestAnimationFrame(() =>
          ready.postMessage([image.naturalWidth, image.naturalHeight])));
      } catch {
        ready.postMessage('failed');
      }
    })();
    """#
}
