import CoreGraphics
import Testing
@testable import MyRSSKit

struct ReaderImageTransitionTests {
    @Test func topInsetMovesDocumentDownAtRest() {
        let rect = ReaderImageTransitionGeometry.webViewRect(
            imageRect: CGRect(x: 16, y: 180, width: 320, height: 160),
            visualPageOrigin: .zero, visualOffset: .zero,
            contentOffset: CGPoint(x: 0, y: -88), scale: 1
        )
        #expect(rect == CGRect(x: 16, y: 268, width: 320, height: 160))
    }

    @Test func visualViewportScrollAndNativeZoomShareOneOrigin() {
        let rect = ReaderImageTransitionGeometry.webViewRect(
            imageRect: CGRect(x: 36, y: 94, width: 240, height: 200),
            visualPageOrigin: CGPoint(x: 24, y: 390), visualOffset: CGPoint(x: 24, y: 70),
            contentOffset: CGPoint(x: 48, y: 750), scale: 2
        )
        #expect(rect == CGRect(x: 24, y: 78, width: 480, height: 400))
    }

    @Test func clipsPartialImagesWithoutChangingTheirGeometry() {
        let viewport = CGRect(x: 320, y: 85, width: 700, height: 680)
        let image = CGRect(x: 350, y: -60, width: 610, height: 400)
        let window = CGRect(x: 0, y: 0, width: 1_024, height: 750)
        #expect(ReaderImageTransitionGeometry.visibleClip(for: image, in: viewport, window: window)
            == CGRect(x: 320, y: 85, width: 700, height: 665))
        #expect(ReaderImageTransitionGeometry.visibleClip(for: image.offsetBy(dx: 0, dy: -500),
                                                         in: viewport, window: window) == nil)
    }

    @Test func rejectsInvalidGeometry() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        #expect(ReaderImageTransitionGeometry.webViewRect(imageRect: rect, visualPageOrigin: .zero,
                                                         visualOffset: .zero, contentOffset: .zero, scale: 0) == nil)
        #expect(ReaderImageTransitionGeometry.webViewRect(imageRect: rect, visualPageOrigin: .zero,
                                                         visualOffset: .zero, contentOffset: CGPoint(x: 0, y: CGFloat.nan),
                                                         scale: 1) == nil)
        #expect(ReaderImageTransitionGeometry.aspectFit(.zero, in: rect) == nil)
    }

    @Test func aspectFitsInPortraitAndLandscapeWindows() {
        let portrait = CGRect(x: 0, y: 0, width: 400, height: 800)
        let landscape = CGRect(x: 0, y: 0, width: 800, height: 400)
        #expect(ReaderImageTransitionGeometry.aspectFit(CGSize(width: 2, height: 1), in: portrait)
            == CGRect(x: 0, y: 300, width: 400, height: 200))
        #expect(ReaderImageTransitionGeometry.aspectFit(CGSize(width: 1, height: 2), in: landscape)
            == CGRect(x: 300, y: 0, width: 200, height: 400))
    }

    @Test func closeDuringOpeningIgnoresStaleAnimationAndDestinationCallbacks() {
        var state = ReaderImageTransitionState()
        let beginOpening1 = state.beginOpening()
        #expect(beginOpening1)
        let requestClose2 = state.requestClose()
        #expect(requestClose2)
        let finishOpening3 = state.finishOpening()
        #expect(!finishOpening3)
        let requestClose4 = state.requestClose()
        #expect(!requestClose4)
        let beginClosing5 = state.beginClosing()
        #expect(beginClosing5)
        let beginClosing6 = state.beginClosing()
        #expect(!beginClosing6)
        state.finish()
        let beginOpening7 = state.beginOpening()
        #expect(!beginOpening7)
        #expect(state.phase == .closed)
    }

    @Test func resizeInvalidatesDestinationWhileViewerRemainsOpen() {
        var state = ReaderImageTransitionState()
        let beginOpening8 = state.beginOpening()
        #expect(beginOpening8)
        let finishOpening9 = state.finishOpening()
        #expect(finishOpening9)
        state.invalidateSource()
        #expect(state.sourceInvalidated)
        #expect(state.phase == .open)
        let requestClose10 = state.requestClose()
        #expect(requestClose10)
        let beginClosing11 = state.beginClosing()
        #expect(beginClosing11)
    }

    @Test func closingBeforeSnapshotArrivesPreventsOpening() {
        var state = ReaderImageTransitionState()
        let requestClose12 = state.requestClose()
        #expect(requestClose12)
        let beginOpening13 = state.beginOpening()
        #expect(!beginOpening13)
        let beginClosing14 = state.beginClosing()
        #expect(beginClosing14)
    }
}
