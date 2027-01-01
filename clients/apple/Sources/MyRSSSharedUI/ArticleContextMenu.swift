import MyRSSKit
import SwiftUI

package enum ArticleActionTitle {
    package static func read(isRead: Bool) -> String {
        isRead ? "标记未读" : "标记已读"
    }

    package static func star(isStarred: Bool) -> String {
        isStarred ? "取消收藏" : "添加收藏"
    }
}

package struct ArticleContextMenu: View {
    enum Action: CaseIterable {
        case toggleRead
        case toggleStar
        case copyTitle
    }

    package let article: Article
    package let articleID: Article.ID
    package let model: ArticlesModel

    package init(article: Article, articleID: Article.ID, model: ArticlesModel) {
        self.article = article
        self.articleID = articleID
        self.model = model
    }

    package var body: some View {
        ForEach(Action.allCases, id: \.self) { action in
            switch action {
            case .toggleRead:
                Button(ArticleActionTitle.read(isRead: article.isRead)) {
                    Task { await model.setRead(id: articleID, isRead: !article.isRead) }
                }
            case .toggleStar:
                Button(ArticleActionTitle.star(isStarred: article.isStarred)) {
                    Task { await model.setStarred(id: articleID, isStarred: !article.isStarred) }
                }
            case .copyTitle:
                ArticleTitleMenu.copyButton(for: article)
            }
        }
    }
}
