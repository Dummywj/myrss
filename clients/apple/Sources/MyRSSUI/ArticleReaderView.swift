import MyRSSKit
import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    init(id: String, articles: ArticlesModel, library: LibraryModel) {
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
    }

    var body: some View {
        VStack(spacing: 0) {
            if let introduction = ArticleContent.introduction(for: model.article?.url),
               model.article.map(ArticlePresentation.isVideo) == true,
               model.detail.flatMap({ ArticlePresentation.readerHTML(detail: $0) }) == nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        headerContent
                        if model.message != nil || model.stateMessage != nil { errors }
                        Divider()
                        Text(introduction.title).font(.headline)
                        if let detail = model.detail {
                            let text = ArticleContent.introductionText(detail)
                            if !text.isEmpty {
                                Text(text).font(.body).lineSpacing(6).textSelection(.enabled)
                            }
                        } else if model.isLoading {
                            ProgressView("正在加载简介…")
                        }
                    }
                    .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            } else if let detail = model.detail, let html = ArticlePresentation.readerHTML(detail: detail),
               !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // WebKit owns the HTML scroll area, preserving feed links, lists, tables and images.
                header
                if model.message != nil || model.stateMessage != nil {
                    errors
                        .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                        .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                // A representable's ideal/native size must never become the
                // viewport's minimum. Allocate the remaining height explicitly.
                GeometryReader { viewport in
                    ArticleWebView(html: html, baseURL: ArticleHTML.browserURL(model.article?.url))
                        .frame(width: viewport.size.width, height: viewport.size.height)
                        .clipped()
                }
                .frame(minHeight: 0)
                if summaryOnly(detail) { summaryNotice }
                else if detail.article.contentExtent == nil || detail.article.contentExtent == "unknown" {
                    Text("来源未声明正文完整度").font(.caption).foregroundStyle(.tertiary).padding(8)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        headerContent
                        if model.message != nil || model.stateMessage != nil { errors }
                        if let detail = model.detail {
                            if let text = detail.contentText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(text).font(.body).lineSpacing(6).textSelection(.enabled)
                            } else {
                                if !detail.article.summary.isEmpty {
                                    Text(detail.article.summary).font(.body).lineSpacing(6).textSelection(.enabled)
                                }
                                ContentUnavailableView("此文章没有正文", systemImage: "doc.text",
                                    description: Text("可以通过“打开原文”阅读来源网站。"))
                            }
                            if summaryOnly(detail) { summaryNoticeContent }
                        } else if model.isLoading {
                            ProgressView("正在加载正文…").frame(maxWidth: .infinity)
                        }
                    }
                    .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.article?.publishedAt != nil {
                publicationDate
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 8)
                    .background(Theme.readerBackground(colorScheme))
                    .overlay(alignment: .top) { Divider().opacity(0.5) }
            }
        }
        .background(Theme.readerBackground(colorScheme))
        .navigationTitle("阅读")
        .task { await model.load() }
        .onDisappear { model.cancelLoading() }
    }

    private var header: some View {
        headerContent
            .frame(maxWidth: Theme.readerWidth, alignment: .leading)
            .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var headerContent: some View {
        if let article = model.article {
            VStack(alignment: .leading, spacing: 12) {
                Text(article.title.isEmpty ? "无标题" : article.title)
                    .font(.system(size: 26, weight: .bold)).lineSpacing(4).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(metaLine(article)).lineLimit(2)
                    if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { actions(article) }
                    VStack(alignment: .leading, spacing: 12) { actions(article) }
                }
                .buttonStyle(.borderless).controlSize(.small)
            }
        }
    }

    private func metaLine(_ article: Article) -> String {
        let source = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
            ?? ArticleHTML.browserURL(article.url)?.host ?? ""
        let author = article.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return [author, source].filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: " · ")
    }

    @ViewBuilder private var publicationDate: some View {
        if let article = model.article, article.publishedAt != nil {
            ArticleDate(article: article)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var errors: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.load() } })
            }
            if let message = model.stateMessage {
                ErrorBanner(message: message, retry: { Task { await model.articles.retryState(id: model.id) } })
            }
        }
    }

    private func summaryOnly(_ detail: ArticleDetail) -> Bool {
        if detail.article.contentExtent == "full" { return false }
        if detail.article.contentExtent == "summary" { return true }
        return ArticleContent.isSummaryOnly(contentHtml: detail.contentHtml, contentText: detail.contentText,
                                     summary: detail.article.summary)
    }

    private var summaryNotice: some View {
        summaryNoticeContent
            .frame(maxWidth: Theme.readerWidth, alignment: .leading)
            .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
            .background(.quaternary.opacity(0.5))
    }

    private var summaryNoticeContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("此订阅源只提供摘要", systemImage: "doc.text")
                .font(.callout).foregroundStyle(.secondary)
            if let article = model.article {
                Button {
                    if let url = ArticleHTML.browserURL(article.url) { openURL(url) }
                } label: { Label("打开原文", systemImage: "arrow.up.right.square") }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(ArticleHTML.browserURL(article.url) == nil)
            }
        }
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
