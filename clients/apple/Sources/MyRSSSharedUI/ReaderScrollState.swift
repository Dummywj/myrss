import MyRSSKit
import SwiftUI

/// Keep the native header aligned with the article while any of the header is onscreen.
@MainActor @Observable
package final class ReaderScrollState {
    @ObservationIgnored package var offset = 0.0 { didSet { updateHeaderY() } }
    @ObservationIgnored package var reserve = 0.0 { didSet { updateHeaderY() } }
    @ObservationIgnored package var headerHeight = 0.0 { didSet { updateHeaderY() } }
    @ObservationIgnored package var onHeaderYChange: ((Double) -> Void)?
    package private(set) var headerY = 0.0

    package init() {}

    private func updateHeaderY() {
        let y = reserve - offset
        let placement = headerHeight > 0 ? max(y, -headerHeight.rounded(.up) - 1) : y
        if placement != headerY {
            headerY = placement
            onHeaderYChange?(placement)
        }
    }
}

@MainActor @Observable
package final class ReaderChromeState {
    private struct Presentation: Equatable {
        var isVisible = true
        var showsTitle = false
    }

    @ObservationIgnored private var tracker = ReaderChromeTracker()
    private var presentation = Presentation()
    package var isVisible: Bool { presentation.isVisible }
    package var showsTitle: Bool { presentation.showsTitle }

    package init() {}

    package func update(offset: Double, maxOffset: Double?, headerHeight: Double, animated: Bool) {
        tracker.update(offset: offset, maxOffset: maxOffset, headerHeight: headerHeight)
        let next = Presentation(isVisible: tracker.isVisible, showsTitle: tracker.showsTitle)
        guard next != presentation else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { presentation = next }
        } else {
            presentation = next
        }
    }

    package func reset() {
        tracker.reset()
        if presentation != Presentation() { presentation = Presentation() }
    }
}

/// Keep one sleeping task per scroll burst. Each sample only moves its deadline.
@MainActor
package final class ReaderPositionDebounce {
    private let delay: Duration
    private var deadline = ContinuousClock.now
    private var task: Task<Void, Never>?

    package init(delay: Duration = .milliseconds(700)) { self.delay = delay }

    package func schedule(_ save: @escaping @MainActor () -> Void) {
        deadline = .now + delay
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled, let deadline = self?.deadline {
                if ContinuousClock.now >= deadline {
                    self?.task = nil
                    save()
                    return
                }
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
        }
    }

    package func cancel() {
        task?.cancel()
        task = nil
    }
}
