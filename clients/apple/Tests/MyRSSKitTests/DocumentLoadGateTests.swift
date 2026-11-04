import Testing
@testable import MyRSSKit

@Suite struct DocumentLoadGateTests {
    @Test func chromeToggleDoesNotReload() {
        var gate = DocumentLoadGate()
        var tracker = ReaderChromeTracker()
        let document = "<html>article</html>"
        let first = gate.shouldLoad(document)
        #expect(first)
        let offsets = Array(stride(from: 0.0, through: 2000, by: 20)) + Array(stride(from: 2000.0, through: 0, by: -20))
        var reloads = 0
        for offset in offsets {
            tracker.update(offset: offset, maxOffset: 2000)
            if gate.shouldLoad(document) { reloads += 1 }
        }
        #expect(reloads == 0)
        let other = gate.shouldLoad("<html>other</html>")
        #expect(other)
    }
}
