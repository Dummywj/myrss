import MyRSSKit
import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    init(id: String, articles: ArticlesModel, library: LibraryModel) {
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
    }

    var body: some View {
        VStack(spacing: 0) {
            if let article = model.article {
                VStack(alignment: .leading, spacing: 8) {
                    Text(article.title.isEmpty ? "无标题" : article.title).font(.title).textSelection(.enabled)
                    if let author = article.author, !author.isEmpty { Text(author).foregroundStyle(.secondary) }
                    Text(library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
                        ?? ArticleHTML.browserURL(article.url)?.host ?? "已退订的来源").foregroundStyle(.secondary)
                    ArticleDate(article: article).font(.caption).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack { actions(article) }
                        VStack(alignment: .leading, spacing: 12) { actions(article) }
                    }
                    .buttonStyle(.borderless)
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.load() } }).padding()
            }
            if let message = model.stateMessage {
                ErrorBanner(message: message, retry: { Task { await model.articles.retryState(id: model.id) } }).padding()
            }
            if let detail = model.detail {
                if let html = detail.contentHtml, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ArticleWebView(html: html)
                } else if let text = detail.contentText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView { Text(text).font(.body).textSelection(.enabled).frame(maxWidth: 740, alignment: .leading).padding() }
                        .frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView("此文章没有正文", systemImage: "doc.text",
                        description: Text("可以通过“打开原文”阅读来源网站。"))
                }
            } else if model.isLoading { ProgressView("正在加载正文…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { Spacer() }
        }
        .navigationTitle("阅读")
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.load() } }
        }
        .onDisappear { model.cancelLoading() }
    }

    @ViewBuilder private func actions(_ article: Article) -> some View {
        Button {
            Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) }
        } label: { Label(article.isRead ? "标记未读" : "标记已读", systemImage: article.isRead ? "envelope" : "envelope.open") }
        Button {
            Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) }
        } label: { Label(article.isStarred ? "取消收藏" : "收藏", systemImage: article.isStarred ? "star.fill" : "star") }
        Button {
            if let url = ArticleHTML.browserURL(article.url) { openURL(url) }
        } label: { Label("打开原文", systemImage: "arrow.up.right.square") }
        .disabled(ArticleHTML.browserURL(article.url) == nil)
    }
}
