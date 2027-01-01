import Testing
@testable import MyRSSSharedUI

struct ArticleContextMenuTests {
    @Test func ordersReadBeforeFavoriteAndCopyTitle() {
        #expect(ArticleContextMenu.Action.allCases == [.toggleRead, .toggleStar, .copyTitle])
    }

    @Test func actionTitlesReflectCurrentState() {
        #expect(ArticleActionTitle.read(isRead: false) == "标记已读")
        #expect(ArticleActionTitle.read(isRead: true) == "标记未读")
        #expect(ArticleActionTitle.star(isStarred: false) == "添加收藏")
        #expect(ArticleActionTitle.star(isStarred: true) == "取消收藏")
    }

    @Test func readerHeaderUsesTheSameFavoriteAction() {
        var header = ReaderHeaderView.Model(title: "", meta: "", isRead: false, isStarred: false, canOpen: true)
        #expect(header.starAction.title == "添加收藏")
        header.isStarred = true
        #expect(header.starAction.title == "取消收藏")
    }
}
