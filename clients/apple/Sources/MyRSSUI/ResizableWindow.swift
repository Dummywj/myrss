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
