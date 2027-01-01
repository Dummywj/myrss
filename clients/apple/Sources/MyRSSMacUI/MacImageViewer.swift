import AppKit
import MyRSSSharedUI
import ImageIO
import MyRSSKit
import UniformTypeIdentifiers

@MainActor final class MacImageViewer: NSObject, NSWindowDelegate {
    static let shared = MacImageViewer()
    fileprivate static let background = NSColor.white
    private static let minimumSize = NSSize(width: 320, height: 200)

    private lazy var scrollView = ImageScrollView(viewer: self)
    private(set) lazy var window: NSWindow = makeWindow()
    private(set) var loadTask: Task<Void, Never>?
    private var originalData: Data?
    private var gallery: ReaderImageGallery?
    private var galleryClient: APIClient?
    private var requestID = UUID()
    private var hasDisplayedImage = false
    private let decodedImages: NSCache<NSString, DecodedImage>

    private final class DecodedImage: NSObject {
        let image: CGImage
        let pixelSize: NSSize
        let data: Data

        init(image: CGImage, pixelSize: NSSize, data: Data) {
            self.image = image
            self.pixelSize = pixelSize
            self.data = data
        }
    }

    override init() {
        decodedImages = NSCache<NSString, DecodedImage>()
        decodedImages.countLimit = 8
        decodedImages.totalCostLimit = 128 * 1024 * 1024
        super.init()
    }

    var magnification: CGFloat { scrollView.magnification }
    var imageFrame: NSRect { scrollView.imageView.frame }

    func step(by offset: Int) {
        guard var gallery, gallery.move(by: offset) else { return }
        open(source: gallery.source, client: galleryClient, gallery: gallery)
    }

    func open(source: String, client: APIClient?, gallery: ReaderImageGallery? = nil) {
        self.gallery = gallery
        galleryClient = client
        loadTask?.cancel()
        requestID = UUID()
        let requestID = requestID
        guard let client, let resolved = ReaderImageActions.resolveSource(source) else { loadTask = nil; return }
        let canonical = resolved.canonicalSource
        let preferred = resolved.fallbackVariantSource ?? canonical
        let initialScreen = NSApp.keyWindow?.screen ?? NSScreen.main
        originalData = nil
        hasDisplayedImage = false
        if let cached = decodedImages.object(forKey: canonical as NSString) {
            display(cached, on: initialScreen)
        } else {
            scrollView.display(nil, pixelSize: .zero)
            window.makeKeyAndOrderFront(nil)
        }
        loadTask = Task { [weak self] in
            defer {
                if !Task.isCancelled, self?.requestID == requestID { self?.loadTask = nil }
            }
            // A low-resolution image already painted in the reader is usually in the
            // connection cache.  Decode and display that first while the original is
            // fetched in the same task, so the window never waits on the network.
            if let cached = await client.cachedImageData(for: preferred),
               let decoded = await Self.decodeOffMain(cached.0), !Task.isCancelled {
                self?.display(decoded, data: cached.0, source: canonical, requestID: requestID,
                              initialScreen: initialScreen)
            }
            guard !Task.isCancelled,
                  let loaded = try? await ReaderImageActions.loadImageData(client: client, source: source),
                  !Task.isCancelled,
                  let decoded = await Self.decodeOffMain(loaded.0),
                  let self, self.requestID == requestID else { return }
            self.display(decoded, data: loaded.0, source: canonical, requestID: requestID,
                         initialScreen: initialScreen)
        }
    }

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        gallery = nil
        galleryClient = nil
        requestID = UUID()
        loadTask?.cancel()
        loadTask = nil
        originalData = nil
        hasDisplayedImage = false
        scrollView.display(nil, pixelSize: .zero)
    }

    private func display(_ cached: DecodedImage, on initialScreen: NSScreen?) {
        let image = NSImage(cgImage: cached.image, size: cached.pixelSize)
        let screen = window.isVisible ? window.screen ?? initialScreen : initialScreen
        if let screen, !window.styleMask.contains(.fullScreen) { resizeWindow(for: cached.pixelSize, on: screen) }
        originalData = cached.data
        scrollView.display(image, pixelSize: cached.pixelSize)
        hasDisplayedImage = true
        window.makeKeyAndOrderFront(nil)
    }

    private func display(_ decoded: DecodedViewerImage, data: Data, source: String,
                         requestID: UUID, initialScreen: NSScreen?) {
        guard self.requestID == requestID else { return }
        let cached = DecodedImage(image: decoded.image, pixelSize: decoded.pixelSize, data: data)
        let cost = data.count + decoded.image.bytesPerRow * decoded.image.height
        decodedImages.setObject(cached, forKey: source as NSString, cost: cost)
        display(cached, on: initialScreen)
    }

    private func makeWindow() -> NSWindow {
        let window = MacImageViewerWindow(contentRect: NSRect(origin: .zero, size: Self.minimumSize),
                                       styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                       backing: .buffered, defer: false)
        window.viewer = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = false
        window.backgroundColor = Self.background
        window.contentMinSize = Self.minimumSize
        window.contentView = scrollView
        return window
    }

    private func resizeWindow(for pixels: NSSize, on screen: NSScreen) {
        let visible = screen.visibleFrame
        let safeFrame = visible.insetBy(dx: 40, dy: 40)
        let titlebar = window.frameRect(forContentRect: .zero).height
        let maxWidth = min(visible.width * 0.82, safeFrame.width)
        let maxHeight = min(visible.height * 0.82, safeFrame.height) - titlebar
        let scale = min(1, maxWidth / pixels.width, maxHeight / pixels.height)
        let contentSize = NSSize(width: max(Self.minimumSize.width, (pixels.width * scale).rounded()),
                                 height: max(Self.minimumSize.height, (pixels.height * scale).rounded()))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        let center = hasDisplayedImage && window.isVisible ? NSPoint(x: window.frame.midX, y: window.frame.midY)
                                                          : NSPoint(x: visible.midX, y: visible.midY)
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        let containment = hasDisplayedImage && window.isVisible ? visible : safeFrame
        frame.origin.x = max(containment.minX, min(frame.minX, containment.maxX - frame.width))
        frame.origin.y = max(containment.minY, min(frame.minY, containment.maxY - frame.height))
        window.setFrame(frame, display: true)
    }

    private struct DecodedViewerImage: Sendable {
        let image: CGImage
        let pixelSize: NSSize
    }

    private nonisolated static func decode(_ data: Data) -> DecodedViewerImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let transformedSize = (5...8).contains(orientation) ? NSSize(width: height, height: width) : NSSize(width: width, height: height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return DecodedViewerImage(image: image, pixelSize: transformedSize)
    }

    private nonisolated static func decodeOffMain(_ data: Data) async -> DecodedViewerImage? {
        await Task.detached(priority: .userInitiated) { decode(data) }.value
    }

    func toggleZoom(at point: NSPoint, animated: Bool = true) {
        scrollView.zoom(to: magnification > 1.01 ? 1 : 2.5, around: point, animated: animated)
    }

    fileprivate func changeZoom(by factor: CGFloat) { scrollView.zoom(to: magnification * factor) }

    func copyImage(to pasteboard: NSPasteboard = .general) {
        guard let image = scrollView.imageView.image else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    fileprivate func contextMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [("拷贝图片", #selector(copyImageFromMenu)), ("存储图片…", #selector(saveImage)),
                                ("实际大小", #selector(actualSize)), ("适应窗口", #selector(fitWindow))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
        }
        return menu
    }

    @objc private func copyImageFromMenu() { copyImage() }
    @objc private func actualSize() { scrollView.zoom(to: scrollView.actualSizeMagnification) }
    @objc fileprivate func fitWindow() { scrollView.zoom(to: 1) }

    @objc private func saveImage() {
        guard let data = originalData else { return }
        do {
            let source = CGImageSourceCreateWithData(data as CFData, nil)
            let identifier = source.flatMap { CGImageSourceGetType($0) as String? }
            let payload: (bytes: Data, type: UTType)
            if let identifier, let type = UTType(identifier), [.png, .jpeg, .gif].contains(type) {
                payload = (data, type)
            } else {
                payload = try ReaderImageActions.reencodedImage(data: data)
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [payload.type]
            panel.nameFieldStringValue = "image.\(payload.type.preferredFilenameExtension ?? "img")"
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                do { try payload.bytes.write(to: url, options: .atomic) }
                catch { self?.presentSaveError(error) }
            }
        } catch { presentSaveError(error) }
    }

    private func presentSaveError(_ error: Error) {
        NSAlert(error: error).beginSheetModal(for: window)
    }
}

@MainActor private final class MacImageViewerWindow: NSWindow {
    weak var viewer: MacImageViewer?

    override func cancelOperation(_ sender: Any?) { close() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) }
        else if event.keyCode == 123 { viewer?.step(by: -1) }
        else if event.keyCode == 124 { viewer?.step(by: 1) }
        else { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard isKeyWindow, modifiers == .command, let viewer else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "w": performClose(nil)
        case "=", "+": viewer.changeZoom(by: 1.25)
        case "-": viewer.changeZoom(by: 1 / 1.25)
        case "0": viewer.fitWindow()
        case "c": viewer.copyImage()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

@MainActor private final class ImageScrollView: NSScrollView {
    let imageView = NSImageView()
    private let canvas = ImageCanvas()
    private var pixelSize = NSSize.zero
    private var horizontalDelta: CGFloat = 0
    private var didPage = false

    override func scrollWheel(with event: NSEvent) {
        guard magnification <= 1.01, event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began {
            horizontalDelta = 0
            didPage = false
        }
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else {
            super.scrollWheel(with: event)
            return
        }
        horizontalDelta += event.scrollingDeltaX
        if !didPage && abs(horizontalDelta) > 55 {
            didPage = true
            canvas.viewer?.step(by: horizontalDelta < 0 ? 1 : -1)
        }
    }

    init(viewer: MacImageViewer) {
        super.init(frame: .zero)
        canvas.viewer = viewer
        canvas.scrollView = self
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = true
        canvas.addSubview(imageView)
        documentView = canvas
        backgroundColor = MacImageViewer.background
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = 8
        hasHorizontalScroller = true
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        fitImage()
    }

    func display(_ image: NSImage?, pixelSize: NSSize) {
        self.pixelSize = pixelSize
        imageView.image = image
        fitImage()
        zoom(to: 1, animated: false)
    }

    private func fitImage() {
        // The clip view may temporarily reserve legacy scrollbar gutters during a resize.
        // The unzoomed image fills the scroll view's full bounds once those bars auto-hide.
        let viewport = bounds.size
        if canvas.frame.size != viewport { canvas.setFrameSize(viewport) }
        guard pixelSize.width > 0, pixelSize.height > 0 else { imageView.frame = .zero; return }
        let scale = min(viewport.width / pixelSize.width, viewport.height / pixelSize.height)
        let size = NSSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        imageView.frame = NSRect(x: (viewport.width - size.width) / 2, y: (viewport.height - size.height) / 2,
                                 width: size.width, height: size.height)
    }

    var actualSizeMagnification: CGFloat {
        guard imageView.frame.width > 0 else { return 1 }
        return pixelSize.width / imageView.frame.width / (window?.backingScaleFactor ?? 1)
    }

    func zoom(to factor: CGFloat, around point: NSPoint? = nil, animated: Bool = true) {
        let factor = min(maxMagnification, max(minMagnification, factor))
        let visible = contentView.bounds
        let center = point ?? NSPoint(x: visible.midX, y: visible.midY)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                animator().setMagnification(factor, centeredAt: center)
            }
        } else {
            setMagnification(factor, centeredAt: center)
        }
    }
}

@MainActor private final class ImageCanvas: NSView {
    weak var viewer: MacImageViewer?
    weak var scrollView: ImageScrollView?
    private var lastDragLocation: NSPoint?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        MacImageViewer.background.setFill()
        dirtyRect.fill()
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { viewer?.contextMenu() }

    override func mouseDown(with event: NSEvent) {
        lastDragLocation = nil
        guard let scrollView else { return }
        if event.clickCount == 2 {
            viewer?.toggleZoom(at: scrollView.contentView.convert(event.locationInWindow, from: nil))
        } else if scrollView.magnification <= 1.01 {
            window?.performDrag(with: event)
        } else {
            lastDragLocation = event.locationInWindow
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scrollView, scrollView.magnification > 1.01, let previous = lastDragLocation else { return }
        let current = event.locationInWindow
        lastDragLocation = current
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.x -= (current.x - previous.x) / scrollView.magnification
        // Window coordinates increase upward and the image canvas is flipped.
        bounds.origin.y += (current.y - previous.y) / scrollView.magnification
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) { lastDragLocation = nil }
}
