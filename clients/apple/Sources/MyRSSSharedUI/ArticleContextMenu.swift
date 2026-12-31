import MyRSSKit
import SwiftUI

package struct ArticleContextMenu: View {
    enum Action: CaseIterable {
        case toggleStar
        case toggleRead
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
            case .toggleStar:
                Button(article.isStarred ? "取消收藏" : "收藏") {
                    Task { await model.setStarred(id: articleID, isStarred: !article.isStarred) }
                }
            case .toggleRead:
                Button(article.isRead ? "标记未读" : "标记已读") {
                    Task { await model.setRead(id: articleID, isRead: !article.isRead) }
                }
            case .copyTitle:
                ArticleTitleMenu.copyButton(for: article)
            }
        }
    }
}
