import MyRSSKit
import SwiftUI

struct ArticleListView: View {
    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    @Binding var selection: String?

    var body: some View {
        List(selection: $selection) {
            ForEach(model.articles) { article in
                row(article)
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
            } else if model.isLoading {
                ProgressView(model.isRefreshing ? "正在更新文章…" : (model.articles.isEmpty ? "正在加载文章…" : "正在加载更多…"))
            } else if model.hasMore {
                Button("加载更多") { Task { await model.loadMore() } }
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await model.loadMore() } }
            } else if model.articles.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或刷新订阅后重新查询。"))
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem {
                Toggle("仅未读", isOn: Binding(get: { model.filter.unreadOnly }, set: { unread in
                    Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: unread)) }
                }))
                .accessibilityLabel("仅显示未读文章")
            }
            ToolbarItem {
                Button { Task { await model.reload() } } label: { Label("重新查询文章", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .refreshable { await model.reload() }
        .task(id: scope) {
            selection = nil
            await model.setFilter(ArticleFilter(scope: scope, unreadOnly: model.filter.unreadOnly))
        }
        .onDisappear { model.cancelLoading() }
        #if os(iOS)
        .navigationDestination(for: ArticleRoute.self) { route in
            ArticleReaderView(id: route.id, articles: model, library: library)
        }
        #endif
    }

    @ViewBuilder private func row(_ article: Article) -> some View {
        #if os(macOS)
        NavigationLink(value: article.id) { ArticleRow(article: article, source: source(article)) }
        #else
        NavigationLink(value: ArticleRoute(id: article.id)) { ArticleRow(article: article, source: source(article)) }
        #endif
    }

    @ViewBuilder private func stateButtons(_ article: Article) -> some View {
        Button(article.isRead ? "标记未读" : "标记已读") {
            Task { await model.setRead(id: article.id, isRead: !article.isRead) }
        }
        Button(article.isStarred ? "取消收藏" : "收藏") {
            Task { await model.setStarred(id: article.id, isStarred: !article.isStarred) }
        }
    }

    private func source(_ article: Article) -> String {
        library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
            ?? ArticleHTML.browserURL(article.url)?.host ?? "已退订的来源"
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

private struct ArticleRoute: Hashable { let id: String }

private struct ArticleRow: View {
    let article: Article
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: article.isRead ? "checkmark.circle" : "circle.fill")
                    .font(.caption).foregroundStyle(article.isRead ? Color.secondary : .accentColor)
                    .accessibilityLabel(article.isRead ? "已读" : "未读")
                Text(article.title.isEmpty ? "无标题" : article.title)
                    .font(.headline).fontWeight(article.isRead ? .regular : .semibold).lineLimit(3)
                if article.isStarred { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏") }
            }
            Text(author)
                .font(.subheadline).foregroundStyle(.secondary)
            if !article.summary.isEmpty { Text(article.summary).font(.body).foregroundStyle(.secondary).lineLimit(3) }
            ArticleDate(article: article).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private var author: String {
        guard let value = article.author?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return source }
        return value
    }
}

struct ArticleDate: View {
    let article: Article
    var body: some View {
        if let publishedAt = article.publishedAt {
            Text(publishedAt, format: .dateTime.year().month().day().hour().minute())
        }
    }
}
