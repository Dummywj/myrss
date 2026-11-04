#if os(macOS)
import AppKit
import SwiftUI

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
#endif

#if os(macOS)
/// Persist the sidebar and article-list widths explicitly. SwiftUI's own split autosave
/// does not record user drags reliably, so restore once and then save on every resize.
struct SplitViewPersistence: NSViewRepresentable {
    static let key = "MyRSS.MainColumnWidths.v1"

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.schedule() }

    final class Probe: NSView {
        private weak var observed: NSSplitView?

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedule() }
        func schedule() {
            DispatchQueue.main.async { [weak self] in
                guard let self, observed == nil, let root = window?.contentView else { return }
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
            if let saved = UserDefaults.standard.array(forKey: SplitViewPersistence.key) as? [Double], saved.count == 2 {
                split.setPosition(CGFloat(saved[0]), ofDividerAt: 0)
                split.setPosition(CGFloat(saved[0] + saved[1]), ofDividerAt: 1)
            }
            // Observe only after the restore so the initial layout is not written back.
            DispatchQueue.main.async { [weak split] in
                guard let split else { return }
                _ = NotificationCenter.default.addObserver(
                    forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main) { note in
                    guard let split = note.object as? NSSplitView, split.arrangedSubviews.count == 3 else { return }
                    let widths = split.arrangedSubviews.prefix(2).map { Double($0.frame.width) }
                    guard widths.allSatisfy({ $0 > 0 }) else { return }
                    UserDefaults.standard.set(widths, forKey: SplitViewPersistence.key)
                }
            }
        }
    }
}
#endif
