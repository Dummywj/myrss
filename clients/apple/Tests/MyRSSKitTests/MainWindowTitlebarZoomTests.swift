#if os(macOS)
import AppKit
import Testing
@testable import MyRSSMacUI

@Suite("Main window titlebar zoom")
struct MainWindowTitlebarZoomTests {
    @Test func firstToggleFillsVisibleFrameAndKeepsRestoreFrame() {
        let normal = NSRect(x: 120, y: 160, width: 920, height: 620)
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        var state = MainWindowZoomState()

        let target = state.toggle(currentFrame: normal, visibleFrame: visible, minimumSize: CGSize(width: 500, height: 300),
                                  isFullScreen: false)

        #expect(target == visible)
        #expect(state.isZoomed)
        #expect(state.savedFrame == normal)
    }

    @Test func secondToggleRestoresTheExactFrame() {
        let normal = NSRect(x: 120, y: 160, width: 920, height: 620)
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        var state = MainWindowZoomState()
        _ = state.toggle(currentFrame: normal, visibleFrame: visible, minimumSize: .zero, isFullScreen: false)

        let target = state.toggle(currentFrame: visible, visibleFrame: visible, minimumSize: .zero, isFullScreen: false)

        #expect(target == normal)
        #expect(!state.isZoomed)
        #expect(state.savedFrame == nil)
    }

    @Test func visibleFrameComparisonAllowsTwoPointError() {
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        let almostFull = NSRect(x: 2, y: 23, width: 1436, height: 879)
        #expect(MainWindowZoomState.matches(almostFull, visible))
        #expect(!MainWindowZoomState.matches(NSRect(x: 3, y: 25, width: 1437, height: 875), visible))
    }

    @Test func manualResizeExitsZoomAndNextToggleRecordsLatestFrame() {
        let normal = NSRect(x: 120, y: 160, width: 920, height: 620)
        let changed = NSRect(x: 200, y: 180, width: 1_000, height: 700)
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        var state = MainWindowZoomState()
        _ = state.toggle(currentFrame: normal, visibleFrame: visible, minimumSize: .zero, isFullScreen: false)
        state.noteManualFrameChange(currentFrame: changed, visibleFrame: visible)
        #expect(!state.isZoomed)
        #expect(state.savedFrame == nil)

        let target = state.toggle(currentFrame: changed, visibleFrame: visible, minimumSize: .zero, isFullScreen: false)
        #expect(target == visible)
        #expect(state.savedFrame == changed)
    }

    @Test func restoreFrameIsClampedAfterDisplayChange() {
        let normal = NSRect(x: -1000, y: -900, width: 2_000, height: 1_600)
        let originalVisible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        let newVisible = NSRect(x: 1_440, y: 30, width: 800, height: 600)
        var state = MainWindowZoomState()
        _ = state.toggle(currentFrame: normal, visibleFrame: originalVisible, minimumSize: CGSize(width: 500, height: 300),
                         isFullScreen: false)

        let target = state.toggle(currentFrame: newVisible, visibleFrame: newVisible,
                                  minimumSize: CGSize(width: 500, height: 300), isFullScreen: false)

        #expect(target == NSRect(x: 1_440, y: 30, width: 800, height: 600))
    }

    @Test func fullScreenToggleIsIgnored() {
        let normal = NSRect(x: 120, y: 160, width: 920, height: 620)
        let visible = NSRect(x: 0, y: 25, width: 1440, height: 875)
        var state = MainWindowZoomState()
        let target = state.toggle(currentFrame: normal, visibleFrame: visible, minimumSize: .zero, isFullScreen: true)
        #expect(target == nil)
        #expect(!state.isZoomed)
    }

    @Test func initiallyFullWindowRestoresToCenteredDefaultSize() {
        let visible = NSRect(x: 100, y: 40, width: 1600, height: 900)
        var state = MainWindowZoomState()

        let target = state.toggle(currentFrame: visible, visibleFrame: visible,
                                  minimumSize: CGSize(width: 500, height: 300), isFullScreen: false)

        #expect(target == NSRect(x: 350, y: 130, width: 1_100, height: 720))
        #expect(!state.isZoomed)
    }

    @Test func titlebarPolicyRejectsControlsAndNonDoubleClicks() {
        let valid = MainWindowTitlebarHitPolicy.accepts(leftMouseDown: true, clickCount: 2, buttonNumber: 0,
                                                        inTitlebar: true, hitInteractiveControl: false,
                                                        hitTrafficLight: false, isFullScreen: false)
        #expect(valid)
        #expect(!MainWindowTitlebarHitPolicy.accepts(leftMouseDown: true, clickCount: 2, buttonNumber: 0,
                                                     inTitlebar: true, hitInteractiveControl: true,
                                                     hitTrafficLight: false, isFullScreen: false))
        #expect(!MainWindowTitlebarHitPolicy.accepts(leftMouseDown: true, clickCount: 2, buttonNumber: 0,
                                                     inTitlebar: true, hitInteractiveControl: false,
                                                     hitTrafficLight: true, isFullScreen: false))
        #expect(!MainWindowTitlebarHitPolicy.accepts(leftMouseDown: true, clickCount: 3, buttonNumber: 0,
                                                     inTitlebar: true, hitInteractiveControl: false,
                                                     hitTrafficLight: false, isFullScreen: false))
        #expect(!MainWindowTitlebarHitPolicy.accepts(leftMouseDown: false, clickCount: 2, buttonNumber: 0,
                                                     inTitlebar: true, hitInteractiveControl: false,
                                                     hitTrafficLight: false, isFullScreen: false))
    }
}
#endif
