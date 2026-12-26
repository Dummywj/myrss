import MyRSSKit
import SwiftUI

package struct ArticleSearchResults: View {
    @Environment(\.readerTheme) private var theme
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
        let palette = theme.palette
        VStack(spacing: 0) {
            if model.isOffline {
                Label("离线模式：仅搜索本地已缓存文章", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryTextColor)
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
        .background(palette.listBackgroundColor)
        .onChange(of: model.articles.client.requests.isOnline) { _, _ in model.connectivityChanged() }
    }

    @ViewBuilder private func history(rerun: @escaping (String) -> Void) -> some View {
        let palette = theme.palette
        if model.recentQueries.isEmpty {
            ContentUnavailableView("搜索文章", systemImage: "magnifyingglass")
                .foregroundStyle(palette.primaryTextColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.listBackgroundColor)
        } else {
            List {
                Section {
                    ForEach(model.recentQueries, id: \.self) { query in
                        Button { rerun(query) } label: {
                            Label(query, systemImage: "clock")
                                .foregroundStyle(palette.primaryTextColor)
                        }
                        .listRowBackground(palette.listBackgroundColor)
                        .themedListRowSeparator(palette.separatorColor)
                    }
                } header: {
                    HStack {
                        Text("最近搜索").foregroundStyle(palette.secondaryTextColor)
                        Spacer()
                        Button("清除") { model.clearHistory() }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(palette.listBackgroundColor)
        }
    }

    private var results: some View {
        let hits = model.hits
        let palette = theme.palette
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
                .listRowBackground(searchRowBackground(selected: selectedID == hit.id, palette: palette))
                .themedListRowSeparator(palette.separatorColor)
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
                        .listRowBackground(palette.listBackgroundColor)
                }
            }
            if let message = model.message {
                ErrorBanner(message: message, retry: { model.retry() })
                    .listRowBackground(palette.listBackgroundColor)
            } else if model.isLoading {
                ProgressView("正在搜索…")
                    .foregroundStyle(palette.secondaryTextColor)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(palette.listBackgroundColor)
            } else if model.hasMore {
                Button("加载更多") { model.loadMore() }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(palette.listBackgroundColor)
                    .task(id: hits.last?.id) { model.loadMore() }
            } else if hits.isEmpty {
                ContentUnavailableView("没有匹配的文章", systemImage: "magnifyingglass")
                    .foregroundStyle(palette.primaryTextColor)
                    .listRowBackground(palette.listBackgroundColor)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(palette.listBackgroundColor)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    @ViewBuilder private func searchRowBackground(selected: Bool, palette: AppThemePalette) -> some View {
        #if os(macOS)
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? palette.listSelectionColor : .clear)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
        #else
        selected ? palette.listSelectionColor : palette.listBackgroundColor
        #endif
    }
}

private struct SearchResultRow: View {
    @Environment(\.readerTheme) private var theme
    let hit: ArticleSearchHit
    let sourceTitle: String?

    var body: some View {
        let article = hit.article
        let palette = theme.palette
        let title = ArticlePresentation.displayTitle(for: article, showTranslation: true)
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle()
                .fill(article.isRead ? Color.clear : palette.accentColor)
                .frame(width: 7, height: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                .accessibilityLabel(article.isRead ? "已读" : "未读")
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? "无标题" : title)
                    .font(.body.weight(article.isRead ? .regular : .semibold))
                    .foregroundStyle(article.isRead ? palette.secondaryTextColor : palette.primaryTextColor)
                    .lineLimit(2)
                if !hit.snippet.isEmpty {
                    Text(highlightedSnippet(palette: palette)).font(.callout).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let byline = ArticlePresentation.listByline(sourceTitle: sourceTitle, author: article.author) {
                        Text(byline).lineLimit(1)
                    }
                    if article.isStarred {
                        Image(systemName: "star.fill").foregroundStyle(palette.starredColor).accessibilityLabel("已收藏")
                    }
                    Spacer(minLength: 6)
                    ArticleDate(article: article, style: .compact)
                        .foregroundStyle(palette.tertiaryTextColor)
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(palette.secondaryTextColor)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func highlightedSnippet(palette: AppThemePalette) -> AttributedString {
        var value = AttributedString(hit.snippet)
        value.foregroundColor = palette.secondaryTextColor
        for highlight in Set(hit.highlights) where !highlight.isEmpty {
            var start = value.startIndex
            while let range = value[start...].range(of: highlight, options: .caseInsensitive) {
                value[range].inlinePresentationIntent = .stronglyEmphasized
                value[range].foregroundColor = palette.primaryTextColor
                value[range].backgroundColor = palette.searchHighlightColor
                start = range.upperBound
            }
        }
        return value
    }
}
