import MyRSSKit
import MyRSSSharedUI
import SwiftUI

struct ArticleListView: View {
    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    let isCurrentScope: () -> Bool
    let beginSearch: () -> Void
    @Binding var selection: String?
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @State private var coverPrefetchPosition: ArticleCoverPrefetchPosition?
    var showsDetailBesideList = false

    var body: some View {
        let palette = theme.palette
        let filter = model.filter
        let rows = filter.scope == scope ? model.articles : []
        let coverStart = coverPrefetchPosition?.startIndex(for: filter, firstID: rows.first?.id) ?? 0
        let listSelection: Binding<String?>? = nil
        return List(selection: listSelection) {
            MobileArticleSearchRow(begin: beginSearch)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, article in
                row(article)
                    .onAppear {
                        coverPrefetchPosition = ArticleCoverPrefetchPosition(
                            rowIndex: index, filter: filter, firstID: rows.first?.id)
                        Task {
                            guard model.filter == filter else { return }
                            await model.loadMoreIfNeeded(currentID: article.id)
                        }
                    }
                    .contextMenu { stateButtons(article) }
                    .swipeActions(edge: .leading) {
                        Button(article.isRead ? "标记未读" : "标记已读") {
                            Task { await model.setRead(id: article.id, isRead: !article.isRead) }
                        }.tint(.blue)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(article.isStarred ? "取消收藏" : "收藏") {
                            Task { await model.setStarred(id: article.id, isStarred: !article.isStarred) }
                        }.tint(.orange)
                    }
                if let message = model.stateMessages[article.id] {
                    ErrorBanner(message: message, retry: { Task { await model.retryState(id: article.id) } })
                        .listRowBackground(palette.listBackgroundColor)
                }
            }
            if filter.scope != scope || (rows.isEmpty && model.isLoading) {
                ProgressView("正在加载文章…")
                    .foregroundStyle(palette.secondaryTextColor)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            } else if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.retryLoading() } })
                    .listRowBackground(Color.clear)
            } else if model.hasMore {
                Group {
                    if model.isLoading && !rows.isEmpty {
                        HStack { ProgressView(); Text("正在加载旧文章…").foregroundStyle(palette.secondaryTextColor) }
                            .frame(maxWidth: .infinity)
                    } else {
                        Button("加载更多") { Task { await loadMore(for: filter) } }
                            .frame(maxWidth: .infinity)
                    }
                }
                    .listRowBackground(Color.clear)
                    .id("\(model.nextCursor ?? "loading-more")-\(rows.count)")
                    .onAppear { Task { await loadMore(for: filter) } }
            } else if rows.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或同步服务端已有的文章。"))
                    .foregroundStyle(palette.primaryTextColor)
                    .listRowBackground(Color.clear)
            }
        }
        .scrollContentBackground(.hidden)
        .background(palette.sidebarBackgroundColor.ignoresSafeArea())
        .themedToolbarBackground(palette.toolbarBackgroundColor)
        .navigationTitle(title)
        .toolbar {
            ToolbarItem {
                Toggle(isOn: Binding(get: { model.filter.unreadOnly }, set: { unread in
                    Task {
                        guard model.filter.scope == scope else { return }
                        await model.setFilter(ArticleFilter(scope: scope, unreadOnly: unread))
                    }
                })) { Label("仅未读", systemImage: model.filter.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                .toggleStyle(.button)
                .accessibilityLabel("仅显示未读文章")
            }
            ToolbarItem {
                Button { Task { await refreshCurrentScope() } } label: { Label("同步文章", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .refreshable { await refreshCurrentScope() }
        .task(id: PrewarmTrigger(selection: selection, first: rows.first?.id, last: rows.last?.id,
                                 filter: model.filter, revision: model.detailRevision), priority: .utility) {
            await model.prewarmCachedDetails(around: selection)
            guard !Task.isCancelled, selection == nil, model.filter.scope == scope, !rows.isEmpty else { return }
            model.scheduleDetailWarmup()
        }
        .task(id: CoverPrewarmTrigger(first: rows.first?.id, last: rows.last?.id,
                                      count: rows.count, filter: filter, start: coverStart,
                                      clientID: connection.client.map(ObjectIdentifier.init),
                                      isOnline: connection.requests.isOnline), priority: .utility) {
            guard let client = connection.client, connection.requests.isOnline else { return }
            await ArticleCoverCache.shared.prefetch(rows, from: coverStart, using: client)
        }
    }

    private func loadMore(for filter: ArticleFilter) async {
        guard model.filter == filter, filter.scope == scope, model.message == nil else { return }
        await model.loadMore()
    }

    private func refreshCurrentScope() async {
        guard isCurrentScope(), model.filter.scope == scope else { return }
        await model.reload()
    }


    private struct PrewarmTrigger: Equatable {
        let selection: String?
        let first: String?
        let last: String?
        let filter: ArticleFilter
        let revision: UUID
    }

    private struct CoverPrewarmTrigger: Equatable {
        let first: String?
        let last: String?
        let count: Int
        let filter: ArticleFilter
        let start: Int
        let clientID: ObjectIdentifier?
        let isOnline: Bool
    }

    @ViewBuilder private func row(_ article: Article) -> some View {
        let palette = theme.palette
        let sourceTitle = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
        if showsDetailBesideList {
            Button { selection = article.id } label: {
                ArticleRow(article: article, sourceTitle: sourceTitle)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(selection == article.id ? palette.listSelectionColor : palette.listBackgroundColor)
            .listRowSeparatorTint(palette.separatorColor)
        } else {
            NavigationLink(value: MobileRoute.article(article.id)) {
                ArticleRow(article: article, sourceTitle: sourceTitle)
            }
            .listRowBackground(palette.listBackgroundColor)
            .listRowSeparatorTint(palette.separatorColor)
        }
    }

    @ViewBuilder private func stateButtons(_ article: Article) -> some View {
        Button(article.isRead ? "标记未读" : "标记已读") {
            Task { await model.setRead(id: article.id, isRead: !article.isRead) }
        }
        Button(article.isStarred ? "取消收藏" : "收藏") {
            Task { await model.setStarred(id: article.id, isStarred: !article.isStarred) }
        }
    }

    private var title: String {
        switch scope {
        case .all: return "全部订阅"
        case .starred: return "收藏"
        case .group(let id): return library.groups.first { $0.id == id }?.name ?? "分组"
        case .subscription(let id): return library.subscriptions.first { $0.id == id }?.displayTitle ?? "订阅"
        }
    }
}



private struct ArticleRow: View {
    let article: Article
    let sourceTitle: String?
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @State private var coverImage: (url: String, image: CGImage)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if ArticlePresentation.coverURL(for: article) != nil, !dynamicTypeSize.isAccessibilitySize {
                cover
                    .frame(width: ArticlePresentation.isVideo(article) ? 144 : 88,
                           height: ArticlePresentation.isVideo(article) ? 96 : 72)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous))
            }
            rowText
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var rowText: some View {
        let palette = theme.palette
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(article.isRead ? Color.clear : palette.accentColor).frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    .accessibilityLabel(article.isRead ? "已读" : "未读")
                Text(displayTitle.isEmpty ? "无标题" : displayTitle)
                    .font(rowFont.weight(article.isRead ? .regular : .semibold))
                    .foregroundStyle(article.isRead ? palette.secondaryTextColor : palette.primaryTextColor)
                    .lineLimit(2)
            }
            let summary = ArticlePresentation.displaySummary(for: article, showTranslation: true)
            if !ArticlePresentation.isVideo(article), !summary.isEmpty {
                Text(summary).font(.callout).foregroundStyle(palette.secondaryTextColor.opacity(article.isRead ? 0.78 : 1))
                    .lineLimit(2).padding(.leading, 13)
            }
            HStack(spacing: 6) {
                if let byline = ArticlePresentation.listByline(sourceTitle: sourceTitle, author: article.author) {
                    Text(byline).lineLimit(1).truncationMode(.tail)
                }
                if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                if article.isStarred {
                    Image(systemName: "star.fill").foregroundStyle(palette.starredColor).fixedSize().accessibilityLabel("已收藏")
                }
                Spacer(minLength: 8)
                ArticleDate(article: article, style: .compact).foregroundStyle(palette.tertiaryTextColor).lineLimit(1).fixedSize()
            }
            .font(.caption).foregroundStyle(palette.secondaryTextColor).padding(.leading, 13)
        }
    }

    private var displayTitle: String { ArticlePresentation.displayTitle(for: article, showTranslation: true) }

    private struct CoverLoadKey: Equatable {
        let url: String
        let clientID: ObjectIdentifier?
        let isOnline: Bool
    }

    @ViewBuilder private var cover: some View {
        if let thumbnailURL = ArticlePresentation.coverThumbnailURL(for: article) {
            let loadKey = CoverLoadKey(
                url: thumbnailURL,
                clientID: connection.client.map(ObjectIdentifier.init),
                isOnline: connection.requests.isOnline
            )
            Group {
                if let image = ArticleCoverCache.shared.image(for: thumbnailURL)
                    ?? (coverImage?.url == thumbnailURL ? coverImage?.image : nil) {
                    Image(uiImage: UIImage(cgImage: image)).resizable().scaledToFill()
                }
                else { theme.palette.controlBackgroundColor }
            }
            .task(id: loadKey) {
                let cache = ArticleCoverCache.shared
                if let image = cache.image(for: thumbnailURL) {
                    coverImage = (thumbnailURL, image)
                    return
                }
                guard let client = connection.client else { return }
                await cache.loadWithRecovery(
                    thumbnailURL,
                    using: client,
                    isOnline: loadKey.isOnline
                ) { image in
                    coverImage = (thumbnailURL, image)
                }
            }
            .accessibilityHidden(true)
        } else { Color.clear }
    }

    private var rowFont: Font {
        .body
    }
}
