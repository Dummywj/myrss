import Testing
@testable import MyRSSMacUI

struct PadNavigationTests {
    private let first = LibrarySelection.subscription("first")
    private let second = LibrarySelection.subscription("second")

    @Test func coldLaunchUsesSavedScopeOnlyInLandscape() {
        let portrait = PadNavigationState(lastScope: first)
        #expect(portrait.portraitPath.isEmpty)
        #expect(portrait.lastScope == first)

        let landscape = PadNavigationState(lastScope: first, isLandscape: true)
        #expect(landscape.landscapeScopePath == [first])
        #expect(landscape.articleSelection == nil)
    }

    @Test func preservesScopeAndOpenArticleAcrossRotation() {
        var state = PadNavigationState(lastScope: .all)
        state.updatePortraitPath([.scope(first), .article("X")])
        state.transition(toLandscape: true)
        #expect(state.landscapeScopePath == [first])
        #expect(state.articleSelection == "X")

        state.updateLandscapeScopePath([second])
        #expect(state.articleSelection == nil)
        state.articleSelection = "Y"
        state.transition(toLandscape: false)
        #expect(state.portraitPath == [.scope(second), .article("Y")])
        state.transition(toLandscape: true)
        #expect(state.landscapeScopePath == [second])
        #expect(state.articleSelection == "Y")
    }

    @Test func rotatesFromPortraitRootToSavedScope() {
        var state = PadNavigationState(lastScope: first)
        state.transition(toLandscape: true)
        #expect(state.landscapeScopePath == [first])
        #expect(state.articleSelection == nil)
        state.transition(toLandscape: false)
        #expect(state.portraitPath == [.scope(first)])
    }

    @Test func returningToLibraryInLandscapeKeepsReaderUntilScopeChanges() {
        var state = PadNavigationState(lastScope: first, isLandscape: true)
        state.articleSelection = "X"
        state.updateLandscapeScopePath([])
        #expect(state.articleSelection == "X")
        state.updateLandscapeScopePath([first])
        #expect(state.articleSelection == "X")
        state.updateLandscapeScopePath([])
        state.transition(toLandscape: false)
        #expect(state.portraitPath == [.scope(first), .article("X")])
        state.updatePortraitPath([.scope(first)])
        #expect(state.articleSelection == nil)
        state.transition(toLandscape: true)
        state.updateLandscapeScopePath([])
        state.transition(toLandscape: false)
        #expect(state.portraitPath.isEmpty)
    }

    @Test func deletedSavedScopeFallsBackWithoutPushingFromPortraitRoot() {
        var state = PadNavigationState(lastScope: first)
        state.fallBackToAll()
        #expect(state.lastScope == .all)
        #expect(state.portraitPath.isEmpty)
        state.updatePortraitPath([.scope(second), .article("Y")])
        state.transition(toLandscape: true)
        state.fallBackToAll()
        #expect(state.landscapeScopePath == [.all])
        #expect(state.articleSelection == nil)
    }

    @Test func classifiesViewportsByGeometryAndDevice() {
        // The iPad mini in portrait needs the full viewport height. A 420-point
        // keyboard reducing it to 713 points would otherwise trigger the split.
        #expect(!PadNavigationState.usesLandscapeSplit(isPad: true, width: 744, height: 1133))
        #expect(PadNavigationState.usesLandscapeSplit(isPad: true, width: 744, height: 713))
        #expect(PadNavigationState.usesLandscapeSplit(isPad: true, width: 1133, height: 744))
        #expect(!PadNavigationState.usesLandscapeSplit(isPad: true, width: 375, height: 744))
        #expect(!PadNavigationState.usesLandscapeSplit(isPad: true, width: 679, height: 540))
        #expect(PadNavigationState.usesLandscapeSplit(isPad: true, width: 680, height: 540))
        #expect(!PadNavigationState.usesLandscapeSplit(isPad: false, width: 852, height: 393))
    }
}
