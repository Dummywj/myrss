import MyRSSKit
import SwiftUI

package struct ArticleDate: View {
    package enum Style { case compact, full }
    package static let fullFormat = Date.FormatStyle.dateTime.year().month().day().hour().minute()

    private let article: Article
    private let style: Style

    package init(article: Article, style: Style = .full) {
        self.article = article
        self.style = style
    }

    package var body: some View {
        if let publishedAt = article.publishedAt {
            switch style {
            case .compact: Text(publishedAt, format: .dateTime.year().month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "en_CA")))
            case .full: Text(publishedAt, format: Self.fullFormat)
            }
        }
    }
}
