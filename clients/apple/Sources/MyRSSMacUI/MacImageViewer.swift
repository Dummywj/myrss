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

    var magnification: CGFloat { scrollView.magnification }
    var imageFrame: NSRect { scrollView.imageView.frame }

    func open(source: String, client: APIClient?) {
        loadTask?.cancel()
        guard let client else { loadTask = nil; return }
        let initialScreen = NSApp.keyWindow?.screen ?? NSScreen.main
        loadTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.loadTask = nil } }
            guard let (data, _) = try? await ReaderImageActions.loadImageData(client: client, source: source),
                  !Task.isCancelled, let self, let image = NSImage(data: data), image.isValid else { return }
            let pixelSize = Self.pixelSize(of: data) ?? image.size
            guard pixelSize.width > 0, pixelSize.height > 0 else { return }
            let screen = window.isVisible ? window.screen ?? initialScreen : initialScreen
            if let screen { resizeWindow(for: pixelSize, on: screen) }
            originalData = data
            scrollView.display(image, pixelSize: pixelSize)
            window.makeKeyAndOrderFront(nil)
        }
    }

    func close() { window.close() }

    func windowWillClose(_ notification: Notification) {
        loadTask?.cancel()
        loadTask = nil
        originalData = nil
        scrollView.display(nil, pixelSize: .zero)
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
        let center = window.isVisible ? NSPoint(x: window.frame.midX, y: window.frame.midY)
                                      : NSPoint(x: visible.midX, y: visible.midY)
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        let containment = window.isVisible ? visible : safeFrame
        frame.origin.x = max(containment.minX, min(frame.minX, containment.maxX - frame.width))
        frame.origin.y = max(containment.minY, min(frame.minY, containment.maxY - frame.height))
        window.setFrame(frame, display: true)
    }

    private static func pixelSize(of data: Data) -> NSSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? NSSize(width: height, height: width) : NSSize(width: width, height: height)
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
