import Observation
import Foundation

/// Bridges pointer events to chrome state, tolerating brief exits across the header edge.
@MainActor @Observable
final class ReaderHeaderHover {
    private(set) var isInside = false
    private var pointerInside = false
    private var exitTask: Task<Void, Never>?

    func update(_ inside: Bool) {
        guard inside != pointerInside else { return }
        pointerInside = inside
        exitTask?.cancel()
        exitTask = nil
        if inside {
            isInside = true
        } else {
            exitTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                self.isInside = false
                self.exitTask = nil
            }
        }
    }

    func reset() {
        exitTask?.cancel()
        exitTask = nil
        pointerInside = false
        isInside = false
    }
}
