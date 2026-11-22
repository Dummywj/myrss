import MyRSSKit
import SwiftUI

struct ArticleListView: View {
    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    @Binding var selection: String?

    private var listSelection: Binding<String?>? {
        #if os(macOS)
        $selection
        #else
        nil
        #endif
    }

    var body: some View {
        List(selection: listSelection) {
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
            } else if model.hasMore {
                Button("加载更多") { Task { await model.loadMore() } }
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await model.loadMore() } }
            } else if model.articles.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或同步服务端已有的文章。"))
            }
        }
        .navigationTitle(title)
        .toolbar {
            #if os(macOS)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
            #endif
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
    @Environment(ConnectionModel.self) private var connection
    @State private var coverData: Data?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        #if os(macOS)
        Group {
            if ArticlePresentation.isVideo(article), ArticlePresentation.coverURL(for: article) != nil {
                GeometryReader { viewport in
                    HStack(spacing: 12) {
                        cover.frame(width: max(80, (viewport.size.width - 12) / 2), height: 104)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous)
                                .strokeBorder(.primary.opacity(0.08)))
                        rowText.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(height: 104)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    if ArticlePresentation.coverURL(for: article) != nil {
                        cover.frame(width: 96, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous)
                                .strokeBorder(.primary.opacity(0.08)))
                    }
                    rowText
                }
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        #else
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
        #endif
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
                Text(author).lineLimit(1)
                if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                if article.isStarred { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("已收藏") }
                Spacer(minLength: 8)
                ArticleDate(article: article, style: .compact).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary).padding(.leading, 13)
        }
    }

    private var displayTitle: String { ArticlePresentation.displayTitle(for: article, showTranslation: true) }

    @ViewBuilder private var cover: some View {
        if let raw = ArticlePresentation.coverURL(for: article) {
            Group {
                #if os(macOS)
                if let coverData, let image = NSImage(data: coverData) { Image(nsImage: image).resizable().scaledToFill() }
                else { Color.secondary.opacity(0.1) }
                #else
                if let coverData, let image = UIImage(data: coverData) { Image(uiImage: image).resizable().scaledToFill() }
                else { Color.secondary.opacity(0.1) }
                #endif
            }
            .task(id: raw) { coverData = try? await connection.client?.imageData(for: raw).0 }
            .accessibilityHidden(true)
        } else { Color.clear }
    }

    private var rowFont: Font {
        #if os(iOS)
        .body
        #else
        .system(size: 14)
        #endif
    }

    private var author: String {
        guard let value = article.author?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return source }
        return value
    }
}

struct ArticleDate: View {
    enum Style { case compact, full }
    let article: Article
    var style: Style = .full
    var body: some View {
        if let publishedAt = article.publishedAt {
            switch style {
            case .compact: Text(publishedAt, format: .dateTime.year().month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "en_CA")))
            case .full: Text(publishedAt, format: .dateTime.year().month().day().hour().minute())
            }
        }
    }
}
