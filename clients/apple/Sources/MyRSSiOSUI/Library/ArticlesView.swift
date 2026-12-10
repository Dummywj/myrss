import MyRSSKit
import MyRSSSharedUI
import SwiftUI

struct ArticleListView: View {
    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    @Binding var selection: String?
    @Environment(ConnectionModel.self) private var connection
    var showsDetailBesideList = false

    var body: some View {
        let rows = model.articles
        let listSelection: Binding<String?>? = nil
        return List(selection: listSelection) {
            ForEach(rows) { article in
                row(article)
                    .onAppear { Task { await model.loadMoreIfNeeded(currentID: article.id) } }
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
                }
            }
            if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.retryLoading() } })
            } else if model.hasMore {
                Group {
                    if model.isLoading && !rows.isEmpty {
                        HStack { ProgressView(); Text("正在加载旧文章…").foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity)
                    } else {
                        Button("加载更多") { Task { await model.loadMore() } }
                            .frame(maxWidth: .infinity)
                    }
                }
                    .id("\(model.nextCursor ?? "loading-more")-\(rows.count)")
                    .onAppear { Task { await model.loadMore() } }
            } else if rows.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或同步服务端已有的文章。"))
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem {
                Toggle(isOn: Binding(get: { model.filter.unreadOnly }, set: { unread in
                    Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: unread)) }
                })) { Label("仅未读", systemImage: model.filter.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                .toggleStyle(.button)
                .accessibilityLabel("仅显示未读文章")
            }
            ToolbarItem {
                Button { Task { await model.reload() } } label: { Label("同步文章", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .refreshable { await model.reload() }
        .task(id: scope) {
            guard !Task.isCancelled else { return }
            if model.filter.scope != scope { selection = nil }
            // The model owns this load across view swaps. A new filter or connection
            // lifecycle change can still cancel it through the model.
            let load = Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: model.filter.unreadOnly)) }
            await load.value
        }
        .task(id: PrewarmTrigger(selection: selection, first: rows.first?.id, last: rows.last?.id,
                                 filter: model.filter, revision: model.detailRevision), priority: .utility) {
            await model.prewarmCachedDetails(around: selection)
        }
        .task(id: CoverPrewarmTrigger(last: rows.last?.id, filter: model.filter), priority: .background) {
            await prewarmCovers(rows)
        }
    }


    private struct PrewarmTrigger: Equatable {
        let selection: String?
        let first: String?
        let last: String?
        let filter: ArticleFilter
        let revision: UUID
    }

    private struct CoverPrewarmTrigger: Equatable {
        let last: String?
        let filter: ArticleFilter
    }

    private func prewarmCovers(_ articles: [Article]) async {
        guard let client = connection.client else { return }
        let candidates = articles.compactMap { article -> String? in
            guard let url = ArticlePresentation.coverThumbnailURL(for: article), ArticleCoverCache.shared.image(for: url) == nil else { return nil }
            return url
        }
        for url in candidates.prefix(12) {
            guard !Task.isCancelled else { return }
            guard await ListImageLoadLimiter.shared.acquire() else { return }
            _ = await ArticleCoverCache.shared.load(url, using: client)
            await ListImageLoadLimiter.shared.release()
        }
    }

    @ViewBuilder private func row(_ article: Article) -> some View {
        let sourceTitle = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
        if showsDetailBesideList {
            Button { selection = article.id } label: {
                ArticleRow(article: article, sourceTitle: sourceTitle)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(selection == article.id ? Color.accentColor.opacity(0.14) : nil)
        } else {
            NavigationLink(value: MobileRoute.article(article.id)) {
                ArticleRow(article: article, sourceTitle: sourceTitle)
            }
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
    @State private var coverImage: CGImage?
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(article.isRead ? Color.clear : Color.accentColor).frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    .accessibilityLabel(article.isRead ? "已读" : "未读")
                Text(displayTitle.isEmpty ? "无标题" : displayTitle)
                    .font(rowFont.weight(article.isRead ? .regular : .semibold))
                    .foregroundStyle(article.isRead ? .secondary : .primary)
                    .lineLimit(2)
            }
            let summary = ArticlePresentation.displaySummary(for: article, showTranslation: true)
            if !ArticlePresentation.isVideo(article), !summary.isEmpty {
                Text(summary).font(.callout).foregroundStyle(.secondary.opacity(article.isRead ? 0.75 : 1))
                    .lineLimit(2).padding(.leading, 13)
            }
            HStack(spacing: 6) {
                if let byline = ArticlePresentation.listByline(sourceTitle: sourceTitle, author: article.author) {
                    Text(byline).lineLimit(1).truncationMode(.tail)
                }
                if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                if article.isStarred {
                    Image(systemName: "star.fill").foregroundStyle(.orange).fixedSize().accessibilityLabel("已收藏")
                }
                Spacer(minLength: 8)
                ArticleDate(article: article, style: .compact).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary).padding(.leading, 13)
        }
    }

    private var displayTitle: String { ArticlePresentation.displayTitle(for: article, showTranslation: true) }

    @ViewBuilder private var cover: some View {
        if let thumbnailURL = ArticlePresentation.coverThumbnailURL(for: article) {
            Group {
                if let image = coverImage ?? ArticleCoverCache.shared.image(for: thumbnailURL) {
                    Image(uiImage: UIImage(cgImage: image)).resizable().scaledToFill()
                }
                else { Color.secondary.opacity(0.1) }
            }
            .task(id: thumbnailURL) {
                coverImage = ArticleCoverCache.shared.image(for: thumbnailURL)
                guard await ListImageLoadLimiter.shared.acquire() else { return }
                if !Task.isCancelled, let client = connection.client {
                    _ = await ArticleCoverCache.shared.load(thumbnailURL, using: client)
                    coverImage = ArticleCoverCache.shared.image(for: thumbnailURL)
                }
                await ListImageLoadLimiter.shared.release()
            }
            .accessibilityHidden(true)
        } else { Color.clear }
    }

    private var rowFont: Font {
        .body
    }
}
