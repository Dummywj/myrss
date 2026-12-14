import Observation

/// Allows one automatic rebuild for the current document and presentation.
@MainActor
@Observable
package final class ReaderDocumentRecovery {
    package private(set) var needsReload = false
    private var usedAutomaticRetry = false

    package init() {}

    package var showsRetry: Bool { needsReload && usedAutomaticRetry }

    package func invalidate() {
        needsReload = true
    }

    package func takeAutomaticRetry(isVisible: Bool, isActive: Bool) -> Bool {
        guard needsReload, !usedAutomaticRetry, isVisible, isActive else { return false }
        needsReload = false
        usedAutomaticRetry = true
        return true
    }

    package func reset() {
        needsReload = false
        usedAutomaticRetry = false
    }
}
