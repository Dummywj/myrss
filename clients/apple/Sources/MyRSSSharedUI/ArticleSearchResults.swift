import MyRSSKit
import SwiftUI

package struct ArticleSearchResults: View {
    let model: ArticleSearchModel
    let library: LibraryModel
    let selectedID: String?
    let select: (String) -> Void
    let rerun: ((String) -> Void)?

    package init(model: ArticleSearchModel, library: LibraryModel, selectedID: String?,
                 select: @escaping (String) -> Void, rerun: ((String) -> Void)? = nil) {
        self.model = model
        self.library = library
        self.selectedID = selectedID
        self.select = select
        self.rerun = rerun
    }

    package var body: some View {
        VStack(spacing: 0) {
            if model.isOffline {
                Label("离线模式：仅搜索本地已缓存文章", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            if model.trimmedQuery.isEmpty, let rerun {
                history(rerun: rerun)
            } else {
                results
            }
        }
        .onChange(of: model.articles.client.requests.isOnline) { _, _ in model.connectivityChanged() }
    }

    @ViewBuilder private func history(rerun: @escaping (String) -> Void) -> some View {
        if model.recentQueries.isEmpty {
            ContentUnavailableView("搜索文章", systemImage: "magnifyingglass")
                .frame(maxHeight: .infinity)
        } else {
            List {
                Section {
                    ForEach(model.recentQueries, id: \.self) { query in
                        Button { rerun(query) } label: { Label(query, systemImage: "clock") }
                    }
                } header: {
                    HStack {
                        Text("最近搜索")
                        Spacer()
                        Button("清除") { model.clearHistory() }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var results: some View {
        let hits = model.hits
        return List {
            ForEach(hits) { hit in
                let article = hit.article
                let sourceTitle = library.subscriptions.first {
                    $0.id == article.subscriptionId
                }?.displayTitle ?? library.subscriptions.first { $0.feedId == article.feedId }?.displayTitle
                Button { select(hit.id) } label: {
                    SearchResultRow(hit: hit, sourceTitle: sourceTitle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(selectedID == hit.id ? Color.accentColor.opacity(0.13) : nil)
                .accessibilityAddTraits(selectedID == hit.id ? .isSelected : [])
                .contextMenu {
                    Button(article.isRead ? "标记未读" : "标记已读") {
                        Task { await model.articles.setRead(id: hit.id, isRead: !article.isRead) }
                    }
                    Button(article.isStarred ? "取消收藏" : "收藏") {
                        Task { await model.articles.setStarred(id: hit.id, isStarred: !article.isStarred) }
                    }
                }
                .onAppear { model.loadMoreIfNeeded(visibleID: hit.id) }
                if let message = model.articles.stateMessages[hit.id] {
                    ErrorBanner(message: message, retry: { Task { await model.articles.retryState(id: hit.id) } })
                }
            }
            if let message = model.message {
                ErrorBanner(message: message, retry: { model.retry() })
            } else if model.isLoading {
                ProgressView("正在搜索…")
                    .frame(maxWidth: .infinity)
            } else if model.hasMore {
                Button("加载更多") { model.loadMore() }
                    .frame(maxWidth: .infinity)
                    .task(id: hits.last?.id) { model.loadMore() }
            } else if hits.isEmpty {
                ContentUnavailableView("没有匹配的文章", systemImage: "magnifyingglass")
            }
        }
        .listStyle(.plain)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

}

private struct SearchResultRow: View {
    let hit: ArticleSearchHit
    let sourceTitle: String?

    var body: some View {
        let article = hit.article
        let title = ArticlePresentation.displayTitle(for: article, showTranslation: true)
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle()
                .fill(article.isRead ? Color.clear : Color.accentColor)
                .frame(width: 7, height: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                .accessibilityLabel(article.isRead ? "已读" : "未读")
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? "无标题" : title)
                    .font(.body.weight(article.isRead ? .regular : .semibold))
                    .lineLimit(2)
                if !hit.snippet.isEmpty {
                    Text(highlightedSnippet).font(.callout).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let byline = ArticlePresentation.listByline(sourceTitle: sourceTitle, author: article.author) {
                        Text(byline).lineLimit(1)
                    }
                    if article.isStarred {
                        Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏")
                    }
                    Spacer(minLength: 6)
                    ArticleDate(article: article, style: .compact).lineLimit(1).fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var highlightedSnippet: AttributedString {
        var value = AttributedString(hit.snippet)
        value.foregroundColor = .secondary
        for highlight in Set(hit.highlights) where !highlight.isEmpty {
            var start = value.startIndex
            while let range = value[start...].range(of: highlight, options: .caseInsensitive) {
                value[range].inlinePresentationIntent = .stronglyEmphasized
                value[range].foregroundColor = .primary
                value[range].backgroundColor = .accentColor.opacity(0.18)
                start = range.upperBound
            }
        }
        return value
    }
}
