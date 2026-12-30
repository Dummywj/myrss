import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import AppKit

struct ArticleListView: View {
    private static let titleLeadingInset: CGFloat = 14

    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    @Binding var selection: String?
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @State private var coverPrefetch = CoverPrefetch()
    @State private var titleItemWidth: CGFloat = 120
    var showsDetailBesideList = false
    var macNavigationActions: MacNavigationActions?
    var searchExpanded: Binding<Bool>?

    var body: some View {
        let palette = theme.palette
        let filter = model.filter
        let rows = filter.scope == scope ? model.articles : []
        let client = connection.client
        let coverTrigger = CoverPrewarmTrigger(first: rows.first?.id, last: rows.last?.id,
                                               count: rows.count, filter: filter,
                                               clientID: client.map(ObjectIdentifier.init),
                                               isOnline: connection.requests.isOnline)
        let listSelection = nativeSelection
        let selectedArticleID = listSelection.wrappedValue
        return List(selection: listSelection) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, article in
                row(article, isSelected: selectedArticleID == article.id)
                    .onAppear {
                        coverPrefetch.update(coverTrigger, rows: rows, rowIndex: index, client: client)
                        Task { await model.loadMoreIfNeeded(currentID: article.id) }
                    }
                    .contextMenu {
                        stateButtons(article)
                        ArticleTitleMenu.copyButton(for: article)
                    }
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
            if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.retryLoading() } })
                    .listRowBackground(palette.listBackgroundColor)
            } else if model.hasMore {
                Group {
                    if model.isLoading && !rows.isEmpty {
                        HStack { ProgressView(); Text("正在加载旧文章…").foregroundStyle(palette.secondaryTextColor) }
                            .frame(maxWidth: .infinity)
                    } else {
                        Button("加载更多") { Task { await model.loadMore() } }
                            .frame(maxWidth: .infinity)
                    }
                }
                    .listRowBackground(palette.listBackgroundColor)
                    .id("\(model.nextCursor ?? "loading-more")-\(rows.count)")
                    .onAppear { Task { await model.loadMore() } }
            } else if rows.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或同步服务端已有的文章。"))
                    .foregroundStyle(palette.primaryTextColor)
                    .listRowBackground(palette.listBackgroundColor)
            }
        }
        .scrollContentBackground(.hidden)
        .background(palette.listBackgroundColor.ignoresSafeArea())
        .background(ArticleListMouseDown())
        .onGeometryChange(for: CGFloat.self, of: { geometry in
            // Budget the whole title item, including its padding, after reserving space for the controls.
            min(220, max(120, geometry.size.width - 200))
        }) { width in
            titleItemWidth = width
        }
        .navigationTitle(title)
        .themedToolbarBackground(palette.toolbarBackgroundColor)
        .toolbar(removing: windowToolbarTitle)
        .toolbar {
            if #available(macOS 26.0, *) {
                ToolbarItem(id: "article-list-title") {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(palette.primaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: titleItemWidth - Self.titleLeadingInset, alignment: .leading)
                        .help(title)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, Self.titleLeadingInset)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
            }
            if let actions = macNavigationActions {
                ToolbarItem {
                    Button(action: actions.back) { MainToolbarLabel("后退", systemImage: "chevron.left") }
                        .disabled(!actions.canGoBack)
                        .help("后退 (⌘[)")
                        .accessibilityLabel("后退")
                }
                ToolbarItem {
                    Button(action: actions.forward) { MainToolbarLabel("前进", systemImage: "chevron.right") }
                        .disabled(!actions.canGoForward)
                        .help("前进 (⌘])")
                        .accessibilityLabel("前进")
                }
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { model.filter.unreadOnly }, set: { unread in
                    Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: unread)) }
                })) { MainToolbarLabel("仅未读", systemImage: model.filter.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                .toggleStyle(.button)
                .accessibilityLabel("仅显示未读文章")
            }
            if let searchExpanded {
                ToolbarItem {
                    Toggle(isOn: searchExpanded) {
                        MainToolbarLabel("搜索文章", systemImage: "magnifyingglass")
                    }
                    .toggleStyle(.button)
                    .help("搜索文章 (⌘K)")
                    .accessibilityLabel("搜索文章")
                }
            }
        }
        .refreshable { await model.reload() }
        .task(id: scope) {
            guard !Task.isCancelled else { return }
            // The model owns this load across view swaps. A new filter or connection
            // lifecycle change can still cancel it through the model.
            let load = Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: model.filter.unreadOnly)) }
            await load.value
        }
        .task(id: PrewarmTrigger(selection: selection, first: rows.first?.id, last: rows.last?.id,
                                 filter: model.filter, revision: model.detailRevision), priority: .utility) {
            await model.prewarmCachedDetails(around: selection)
            guard !Task.isCancelled, selection == nil, model.filter.scope == scope, !rows.isEmpty else { return }
            model.scheduleDetailWarmup()
        }
        .onChange(of: coverTrigger) { _, trigger in
            coverPrefetch.update(trigger, rows: rows, client: client)
        }
        .onAppear { coverPrefetch.update(coverTrigger, rows: rows, client: client) }
        .onDisappear { coverPrefetch.cancel() }
    }

    var nativeSelection: Binding<String?> {
        Binding(get: {
            guard model.filter.scope == scope, let selection,
                  model.containsArticleInCurrentList(selection) else { return nil }
            return selection
        }, set: { id in
            // AppKit can clear its selection when rows disappear. Only an
            // actual row choice should change the reader through this binding.
            guard model.filter.scope == scope, let id,
                  model.containsArticleInCurrentList(id) else { return }
            selection = id
        })
    }

    private struct PrewarmTrigger: Equatable {
        let selection: String?
        let first: String?
        let last: String?
        let filter: ArticleFilter
        let revision: UUID
    }

    struct CoverPrewarmTrigger: Equatable {
        let first: String?
        let last: String?
        let count: Int
        let filter: ArticleFilter
        let clientID: ObjectIdentifier?
        var isOnline: Bool = true
    }

    /// Prefetch has no visual state. Row appearances can move its window without rebuilding the List.
    @MainActor
    final class CoverPrefetch {
        private var trigger: CoverPrewarmTrigger?
        private var position: ArticleCoverPrefetchPosition?
        private var task: Task<Void, Never>?
        private let cache: ArticleCoverCache

        init(cache: ArticleCoverCache = .shared) { self.cache = cache }

        func update(_ trigger: CoverPrewarmTrigger, rows: [Article], rowIndex: Int? = nil, client: APIClient?) {
            let next = rowIndex.map {
                ArticleCoverPrefetchPosition(rowIndex: $0, filter: trigger.filter, firstID: trigger.first)
            } ?? position
            let start = next?.startIndex(for: trigger.filter, firstID: trigger.first) ?? 0
            guard trigger != self.trigger || start != position?.startIndex(for: trigger.filter, firstID: trigger.first)
                || task?.isCancelled != false else { return }
            self.trigger = trigger
            position = ArticleCoverPrefetchPosition(rowIndex: start, filter: trigger.filter, firstID: trigger.first)
            let previous = task
            previous?.cancel()
            guard let client, !rows.isEmpty, trigger.isOnline else { return }
            task = Task(priority: .utility) { [cache] in
                // Let the cancelled prefetch detach its cache waiters before choosing candidates.
                await previous?.value
                guard !Task.isCancelled else { return }
                await cache.prefetch(rows, from: start, using: client)
            }
        }

        func cancel() {
            task?.cancel()
        }
    }

    @ViewBuilder private func row(_ article: Article, isSelected: Bool) -> some View {
        let sourceTitle = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
        ArticleRow(article: article, sourceTitle: sourceTitle)
            .contentShape(Rectangle())
            .modifier(ThemedArticleRowModifier(isSelected: isSelected))
            .tag(article.id)
            .background(ArticleMouseDownTarget { commandClick in
                guard model.filter.scope == scope, model.containsArticleInCurrentList(article.id) else { return }
                selection = commandClick && selection == article.id ? nil : article.id
            })
    }

    @ViewBuilder private func stateButtons(_ article: Article) -> some View {
        Button(article.isRead ? "标记未读" : "标记已读") {
            Task { await model.setRead(id: article.id, isRead: !article.isRead) }
        }
        Button(article.isStarred ? "取消收藏" : "收藏") {
            Task { await model.setStarred(id: article.id, isStarred: !article.isStarred) }
        }
    }

    private var windowToolbarTitle: ToolbarDefaultItemKind? {
        if #available(macOS 26.0, *) { .title } else { nil }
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

/// Native table selection highlights on mouse-down, but SwiftUI defers updating
/// its binding while AppKit tracks the press. Handle plain presses before tracking,
/// and suppress AppKit's cold gray/blue selection highlight so themed row backgrounds own selection.
private struct ArticleListMouseDown: NSViewRepresentable {
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) {
        view.styleEnclosingTable()
    }

    final class Monitor: NSView {
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            styleEnclosingTable()
            DispatchQueue.main.async { [weak self] in self?.styleEnclosingTable() }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.selectArticle(for: event) == true ? nil : event
            }
        }

        override func layout() {
            super.layout()
            styleEnclosingTable()
        }

        func styleEnclosingTable() {
            guard let root = window?.contentView else { return }
            MacWindowThemeBridge.styleTables(in: root)
        }

        private func selectArticle(for event: NSEvent) -> Bool {
            let point = event.locationInWindow
            let modifiers = event.modifierFlags.intersection([.control, .shift, .command, .option])
            guard let window, event.window === window, event.clickCount == 1,
                  modifiers.isEmpty || modifiers == .command,
                  bounds.contains(convert(point, from: nil)), let root = window.contentView,
                  let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point),
                  let row = ancestor(of: hit, type: NSTableRowView.self),
                  let table = ancestor(of: row, type: NSTableView.self) else { return false }
            var ancestor: NSView? = hit
            while let view = ancestor, view !== row {
                if let target = articleTarget(in: view, at: point) {
                    if !window.isKeyWindow { window.makeKey() }
                    window.makeFirstResponder(table)
                    target.select(modifiers == .command)
                    return true
                }
                ancestor = view.superview
            }
            return false
        }

        private func articleTarget(in view: NSView, at point: NSPoint) -> ArticleMouseDownTarget.Target? {
            if let target = view as? ArticleMouseDownTarget.Target,
               target.bounds.intersection(target.visibleRect).contains(target.convert(point, from: nil)) { return target }
            return view.subviews.lazy.compactMap { self.articleTarget(in: $0, at: point) }.first
        }

        private func ancestor<T: NSView>(of view: NSView, type: T.Type) -> T? {
            var ancestor: NSView? = view
            while let view = ancestor {
                if let match = view as? T { return match }
                ancestor = view.superview
            }
            return nil
        }
    }
}

private struct ArticleMouseDownTarget: NSViewRepresentable {
    let select: (Bool) -> Void

    func makeNSView(context: Context) -> Target { Target() }
    func updateNSView(_ view: Target, context: Context) { view.select = select }

    final class Target: NSView {
        var select: (Bool) -> Void = { _ in }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}


private struct ThemedArticleRowModifier: ViewModifier {
    @Environment(\.readerTheme) private var theme
    let isSelected: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let palette = theme.palette
        let fill: Color = if isSelected {
            palette.listSelectionColor
        } else if isHovered {
            palette.rowHoverColor
        } else {
            .clear
        }
        content
            .onHover { isHovered = $0 }
            .listRowSeparator(.hidden)
            .listRowBackground(
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(fill)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                    if !isSelected {
                        palette.separatorColor.opacity(0.65)
                            .frame(height: 1)
                            .padding(.horizontal, 12)
                    }
                }
            )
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
        let palette = theme.palette
        Group {
            if ArticlePresentation.isVideo(article), ArticlePresentation.coverURL(for: article) != nil {
                GeometryReader { viewport in
                    HStack(spacing: 12) {
                        cover.frame(width: max(80, (viewport.size.width - 12) / 2), height: 104)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.coverRadius, style: .continuous)
                                .strokeBorder(palette.separatorColor.opacity(0.8)))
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
                                .strokeBorder(palette.separatorColor.opacity(0.8)))
                    }
                    rowText
                }
            }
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
                Text(ArticleTitleMenu.displayedTitle(for: article))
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
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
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
        .system(size: 14)
    }
}
