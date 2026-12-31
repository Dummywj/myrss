import Testing
@testable import MyRSSSharedUI

struct ArticleContextMenuTests {
    @Test func ordersFavoriteBeforeReadAndCopyTitle() {
        #expect(ArticleContextMenu.Action.allCases == [.toggleStar, .toggleRead, .copyTitle])
    }
}
