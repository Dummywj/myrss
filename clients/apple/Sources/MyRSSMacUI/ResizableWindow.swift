import AppKit
import MyRSSKit
import MyRSSSharedUI
import SwiftUI

#if os(macOS)
/// The state kept while the main window is expanded to its screen's visible frame.
///
/// This is deliberately separate from `NSWindow` so the frame transitions can be
/// exercised without creating a window or relying on AppKit's standard zoom
/// implementation. A window that starts out filling the screen has no saved frame,
/// so the first restore uses the same normal size as the main scene's default size.
struct MainWindowZoomState {
    static let edgeTolerance: CGFloat = 2
    static let defaultFrameSize = CGSize(width: 1_100, height: 720)

    private(set) var savedFrame: NSRect?
    private(set) var isZoomed = false

    mutating func toggle(currentFrame: NSRect, visibleFrame: NSRect, minimumSize: CGSize,
                         isFullScreen: Bool) -> NSRect? {
        guard !isFullScreen, visibleFrame.width > 0, visibleFrame.height > 0 else { return nil }

        if isZoomed || Self.matches(currentFrame, visibleFrame) {
            let target = Self.clampedRestoreFrame(savedFrame, visibleFrame: visibleFrame, minimumSize: minimumSize)
            savedFrame = nil
            isZoomed = false
            return target
        }

        savedFrame = currentFrame
        isZoomed = true
        return visibleFrame
    }

    /// A drag or live resize after the animated transition means the old restore
    /// frame no longer describes what the user considers their normal window.
    mutating func noteManualFrameChange(currentFrame: NSRect, visibleFrame: NSRect) {
        guard isZoomed, !Self.matches(currentFrame, visibleFrame) else { return }
        savedFrame = nil
        isZoomed = false
    }

    static func matches(_ lhs: NSRect, _ rhs: NSRect, tolerance: CGFloat = edgeTolerance) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance &&
        abs(lhs.minY - rhs.minY) <= tolerance &&
        abs(lhs.maxX - rhs.maxX) <= tolerance &&
        abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    static func clampedRestoreFrame(_ frame: NSRect?, visibleFrame: NSRect, minimumSize: CGSize) -> NSRect {
        let minimumWidth = min(max(minimumSize.width, 0), visibleFrame.width)
        let minimumHeight = min(max(minimumSize.height, 0), visibleFrame.height)
        let width: CGFloat
        let height: CGFloat
        let origin: NSPoint
        if let frame {
            width = min(max(frame.width, minimumWidth), visibleFrame.width)
            height = min(max(frame.height, minimumHeight), visibleFrame.height)
            origin = frame.origin
        } else {
            width = min(max(defaultFrameSize.width, minimumWidth), visibleFrame.width)
            height = min(max(defaultFrameSize.height, minimumHeight), visibleFrame.height)
            origin = NSPoint(x: visibleFrame.midX - width / 2, y: visibleFrame.midY - height / 2)
        }
        let x = min(max(origin.x, visibleFrame.minX), visibleFrame.maxX - width)
        let y = min(max(origin.y, visibleFrame.minY), visibleFrame.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

/// Keeps event-shape checks independent of private AppKit view class names.
struct MainWindowTitlebarHitPolicy {
    static func accepts(leftMouseDown: Bool, clickCount: Int, buttonNumber: Int,
                        inTitlebar: Bool, hitInteractiveControl: Bool,
                        hitTrafficLight: Bool, isFullScreen: Bool) -> Bool {
        leftMouseDown && clickCount == 2 && buttonNumber == 0 && inTitlebar &&
            !hitInteractiveControl && !hitTrafficLight && !isFullScreen
    }
}

/// Installs the titlebar monitor on the main `WindowGroup` window. The native
/// standard zoom is not used because SwiftUI's split-view toolbar can consume the
/// titlebar double click before `performZoom` sees it.
struct MainWindowTitlebarZoom: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.attachIfNeeded() }

    @MainActor
    final class Probe: NSView {
        private weak var observedWindow: NSWindow?
        private var eventMonitor: Any?
        private var notificationTokens: [NSObjectProtocol] = []
        private var state = MainWindowZoomState()
        private var transitionID = 0
        private var transitionActive = false
        private var lastVisibleFrame: NSRect?
        private var trackingTitlebarDrag = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            attachIfNeeded()
        }

        isolated deinit { detach() }

        func attachIfNeeded() {
            guard let window else { return }
            if observedWindow === window { return }
            detach()
            observedWindow = window
            lastVisibleFrame = visibleFrame(for: window)

            let center = NotificationCenter.default
            notificationTokens = [
                center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) {
                    [weak self] _ in Task { @MainActor in self?.windowFrameChanged() }
                },
                center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) {
                    [weak self] _ in Task { @MainActor in self?.windowFrameChanged() }
                },
            ]
            let mouseMask = NSEvent.EventTypeMask.leftMouseDown.union(.leftMouseDragged).union(.leftMouseUp)
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] event in
                guard let self, let window = self.observedWindow, event.window === window else { return event }
                if event.type == .leftMouseDragged {
                    if self.trackingTitlebarDrag, let visible = self.visibleFrame(for: window) {
                        self.state.noteManualFrameChange(currentFrame: window.frame, visibleFrame: visible)
                    }
                    return event
                }
                if event.type == .leftMouseUp {
                    self.trackingTitlebarDrag = false
                    return event
                }
                let inTitlebar = self.isInTitlebar(event.locationInWindow, window: window)
                let hitControl = self.hitInteractiveControl(at: event.locationInWindow, in: window)
                let hitTrafficLight = self.hitTrafficLight(at: event.locationInWindow, in: window)
                if event.clickCount == 1 {
                    self.trackingTitlebarDrag = inTitlebar && !hitControl && !hitTrafficLight
                }
                let accepts = MainWindowTitlebarHitPolicy.accepts(
                    leftMouseDown: event.type == .leftMouseDown,
                    clickCount: event.clickCount,
                    buttonNumber: event.buttonNumber,
                    inTitlebar: inTitlebar,
                    hitInteractiveControl: hitControl,
                    hitTrafficLight: hitTrafficLight,
                    isFullScreen: window.styleMask.contains(.fullScreen)
                )
                guard accepts else { return event }
                self.trackingTitlebarDrag = false
                self.toggle(window)
                // Do not let the second mouse-down reach a titlebar button or begin
                // a competing native zoom. The first click remains untouched, so a
                // single click followed by a drag keeps standard window movement.
                return nil
            }
        }

        private func detach() {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            let center = NotificationCenter.default
            notificationTokens.forEach(center.removeObserver)
            notificationTokens.removeAll()
            observedWindow = nil
            state = MainWindowZoomState()
            transitionID += 1
            transitionActive = false
            lastVisibleFrame = nil
            trackingTitlebarDrag = false
        }

        private func visibleFrame(for window: NSWindow) -> NSRect? {
            (window.screen ?? NSScreen.main)?.visibleFrame
        }

        private func toggle(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen), let visible = visibleFrame(for: window) else { return }
            guard let target = state.toggle(currentFrame: window.frame, visibleFrame: visible,
                                            minimumSize: window.minSize, isFullScreen: false) else { return }
            transitionActive = true
            transitionID += 1
            let id = transitionID
            window.setFrame(target, display: true, animate: true)
            // AppKit does not expose the duration used by setFrame(_:animate:),
            // but this covers its standard titlebar animation and leaves enough
            // time for the final didMove notification to settle.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                guard let self, self.transitionID == id else { return }
                self.transitionActive = false
            }
        }

        private func windowFrameChanged() {
            guard !transitionActive, let window = observedWindow, let visible = visibleFrame(for: window) else { return }
            if let lastVisibleFrame, !MainWindowZoomState.matches(lastVisibleFrame, visible) {
                // A display arrangement or resolution change can make a formerly
                // expanded frame look smaller without any user drag. Keep the
                // saved normal frame so restore can clamp it to this screen.
                self.lastVisibleFrame = visible
                return
            }
            lastVisibleFrame = visible
            state.noteManualFrameChange(currentFrame: window.frame, visibleFrame: visible)
        }

        private func hitTrafficLight(at point: NSPoint, in window: NSWindow) -> Bool {
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window.standardWindowButton(kind) else { continue }
                let frame = button.convert(button.bounds, to: nil)
                if frame.contains(point) { return true }
            }
            return false
        }

        private func hitInteractiveControl(at point: NSPoint, in window: NSWindow) -> Bool {
            guard let content = window.contentView else { return false }
            let localPoint = content.convert(point, from: nil)
            guard let hit = content.hitTest(localPoint) else { return false }
            var current: NSView? = hit
            while let view = current {
                if view is NSControl || view is NSText || view is NSScrollView { return true }
                let name = String(describing: type(of: view)).lowercased()
                if name.contains("button") || name.contains("textfield") || name.contains("searchfield") ||
                    name.contains("segmented") || name.contains("menubutton") || name.contains("toolbaritem") {
                    return true
                }
                current = view.superview
            }
            return false
        }

        private func isInTitlebar(_ point: NSPoint, window: NSWindow) -> Bool {
            let frameBounds = NSRect(origin: .zero, size: window.frame.size)
            guard frameBounds.contains(point) else { return false }
            // contentLayoutRect is in the window's base coordinate system. Its top
            // edge is below the native titlebar and toolbar area, including any
            // titlebar accessories installed by SwiftUI.
            let titlebarTop = window.contentLayoutRect.maxY
            return point.y >= titlebarTop - MainWindowZoomState.edgeTolerance
        }
    }
}
#endif

/// Tabbed Settings and sheets can keep a nonresizable NSWindow even when their
/// SwiftUI content has flexible frames. Apply the same minimum to the native window.
struct ResizableWindow: NSViewRepresentable {
    let minimum: CGSize

    func makeNSView(context: Context) -> WindowProbe { WindowProbe(minimum: minimum) }
    func updateNSView(_ view: WindowProbe, context: Context) { view.minimum = minimum; view.configure() }

    final class WindowProbe: NSView {
        var minimum: CGSize
        init(minimum: CGSize) { self.minimum = minimum; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Run after SwiftUI's scene/sheet installs its window configuration.
            DispatchQueue.main.async { [weak self] in self?.configure() }
        }

        func configure() {
            guard let window else { return }
            window.styleMask.insert(.resizable)
            window.contentMinSize = minimum
            window.contentMaxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }
}

/// Sidebar and article-list widths for the main window: what to apply and how to keep them in bounds.
struct ColumnWidths: Equatable {
    static let key = "MyRSS.MainColumnWidths.v2"
    static let windowAutosaveName = "MyRSS.MainWindow"
    static let minimums: (sidebar: Double, list: Double, reader: Double) = (200, 320, 360)
    static let defaults: (sidebar: Double, list: Double) = (220, 360)

    var sidebar: Double
    var list: Double

    /// Saved widths (or first-launch defaults) clamped to the column minimums and to what the window can hold,
    /// leaving the reader at least its minimum.
    static func resolve(saved: [Double]?, total: Double) -> ColumnWidths {
        var sidebar = defaults.sidebar, list = defaults.list
        if let saved, saved.count == 2, saved.allSatisfy({ $0.isFinite && $0 > 0 }) { sidebar = saved[0]; list = saved[1] }
        sidebar = max(minimums.sidebar, sidebar)
        list = max(minimums.list, list)
        let room = total - minimums.reader
        if sidebar + list > room {
            list = max(minimums.list, room - sidebar)
            if sidebar + list > room { sidebar = max(minimums.sidebar, room - list) }
        }
        return ColumnWidths(sidebar: sidebar.rounded(), list: list.rounded())
    }

    func matches(_ other: ColumnWidths, tolerance: Double = 1.5) -> Bool {
        abs(sidebar - other.sidebar) <= tolerance && abs(list - other.list) <= tolerance
    }
}

/// Persist the sidebar and article-list widths and the window frame explicitly. SwiftUI's own split autosave
/// does not record user drags reliably and lays the columns out again after the first pass, so the saved widths
/// are re-applied until the split view agrees, and nothing is recorded while that is in progress.
struct SplitViewPersistence: NSViewRepresentable {
    var defaults = UserDefaults.standard

    func makeNSView(context: Context) -> Probe { let probe = Probe(); probe.defaults = defaults; return probe }
    func updateNSView(_ view: Probe, context: Context) { view.schedule() }

    @MainActor
    final class Probe: NSView {
        private weak var observed: NSSplitView?
        private var target: ColumnWidths?
        private var restoring = false
        private var attempts = 0
        private var attachmentScheduled = false
        private let saveDebounce = ReaderPositionDebounce(delay: .milliseconds(180))
        private var savedWidths: ColumnWidths?
        var defaults = UserDefaults.standard

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedule() }

        func schedule() {
            guard observed == nil, !attachmentScheduled else { return }
            attachmentScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                attachmentScheduled = false
                guard observed == nil, let root = window?.contentView else { return }
                if let split = findSplit(root) { attach(split) }
            }
        }

        private func findSplit(_ view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 3 { return split }
            for child in view.subviews { if let found = findSplit(child) { return found } }
            return nil
        }

        private func attach(_ split: NSSplitView) {
            observed = split
            restoreWindowFrame()
            restoring = true
            attempts = 0
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(didResize), name: NSSplitView.didResizeSubviewsNotification, object: split)
            center.addObserver(self, selector: #selector(flushWidths), name: NSWindow.didEndLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(flushWidths), name: NSWindow.willCloseNotification, object: window)
            applyTarget()
        }

        private func restoreWindowFrame() {
            guard let window, window.frameAutosaveName != ColumnWidths.windowAutosaveName else { return }
            window.setFrameUsingName(ColumnWidths.windowAutosaveName)
            window.setFrameAutosaveName(ColumnWidths.windowAutosaveName)
        }

        private func current() -> ColumnWidths? {
            guard let split = observed, split.arrangedSubviews.count == 3 else { return nil }
            // Measured by divider position: SwiftUI lays the list out beginning under the sidebar, so the list
            // subview's own width is not the list column's width. v1 stored that width, hence the new key.
            let frames = split.arrangedSubviews.map(\.frame)
            let sidebar = Double(frames[0].width)
            return ColumnWidths(sidebar: sidebar, list: Double(frames[2].minX - split.dividerThickness) - sidebar)
        }

        /// Move the dividers to the target; SwiftUI may lay out again afterwards, which `settle()` detects and retries.
        private func applyTarget() {
            guard let split = observed, split.arrangedSubviews.count == 3 else { return }
            let total = Double(split.bounds.width)
            let wanted = ColumnWidths.resolve(saved: defaults.array(forKey: ColumnWidths.key) as? [Double], total: total)
            target = wanted
            split.setPosition(CGFloat(wanted.sidebar), ofDividerAt: 0)
            split.setPosition(CGFloat(wanted.sidebar + wanted.list), ofDividerAt: 1)
            attempts += 1
            // Bounded: if the layout is still settling, check again shortly, then give the columns back to the user.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.settle() }
        }

        private func settle() {
            guard restoring else { return }
            if let now = current(), let target, now.matches(target) { finishRestore(); return }
            if attempts >= 12 { finishRestore(); return }
            applyTarget()
        }

        private func finishRestore() {
            restoring = false
            target = nil
            savedWidths = current()
        }

        @objc private func didResize() {
            guard !restoring, window?.inLiveResize == false else { return }
            saveDebounce.schedule { [weak self] in self?.flushWidths() }
        }

        @objc private func flushWidths() {
            saveDebounce.cancel()
            guard !restoring, let widths = current(), widths.sidebar > 0, widths.list > 0,
                  savedWidths?.matches(widths, tolerance: 0.5) != true else { return }
            savedWidths = widths
            defaults.set([widths.sidebar, widths.list], forKey: ColumnWidths.key)
        }
    }
}


// Keep the form's scroll area flexible when presented in a window or sheet.
private struct ResizableForm: ViewModifier {
    let minimum: CGSize
    let ideal: CGSize

    func body(content: Content) -> some View {
        content
            .frame(minWidth: minimum.width, idealWidth: ideal.width, maxWidth: .infinity,
                   minHeight: minimum.height, idealHeight: ideal.height, maxHeight: .infinity)
            .background(ResizableWindow(minimum: minimum))
    }
}

extension View {
    func resizableForm(minimum: CGSize, ideal: CGSize) -> some View {
        modifier(ResizableForm(minimum: minimum, ideal: ideal))
    }
}

public struct MacAppSettingsView: View {
    @Environment(\.readerTheme) private var theme

    public init() {}

    public var body: some View {
        let palette = theme.palette
        AppSettingsView(timezoneSheetModifier: ResizableForm(
            minimum: CGSize(width: 360, height: 300), ideal: CGSize(width: 480, height: 460)
        ))
        .resizableForm(minimum: CGSize(width: 480, height: 320), ideal: CGSize(width: 560, height: 560))
        .background(palette.windowBackgroundColor.ignoresSafeArea())
        .themedToolbarBackground(palette.toolbarBackgroundColor)
    }
}
