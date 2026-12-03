import MyRSSKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ArticleListView: View {
    let model: ArticlesModel
    let library: LibraryModel
    let scope: ArticleScope
    @Binding var selection: String?
    var showsDetailBesideList = false
    #if os(macOS)
    var macNavigationActions: MacNavigationActions?
    #endif

    var body: some View {
        #if os(macOS)
        let rows = model.filter.scope == scope ? model.articles : []
        let listSelection = nativeSelection
        #else
        let rows = model.articles
        let listSelection: Binding<String?>? = nil
        #endif
        return List(selection: listSelection) {
            ForEach(rows) { article in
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
            } else if rows.isEmpty && model.hasLoaded {
                ContentUnavailableView(model.emptyMessage, systemImage: "doc.text",
                    description: Text("可以切换筛选，或同步服务端已有的文章。"))
            }
        }
        #if os(macOS)
        .background(ArticleListMouseDown())
        #endif
        .navigationTitle(title)
        .toolbar {
            #if os(macOS)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
            if let actions = macNavigationActions {
                ToolbarItem {
                    Button(action: actions.back) { Label("后退", systemImage: "chevron.left") }
                        .disabled(!actions.canGoBack)
                        .help("后退 (⌘[)")
                        .accessibilityLabel("后退")
                }
                ToolbarItem {
                    Button(action: actions.forward) { Label("前进", systemImage: "chevron.right") }
                        .disabled(!actions.canGoForward)
                        .help("前进 (⌘])")
                        .accessibilityLabel("前进")
                }
            }
            #endif
            ToolbarItem {
                Toggle(isOn: Binding(get: { model.filter.unreadOnly }, set: { unread in
                    Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: unread)) }
                })) { Label("仅未读", systemImage: model.filter.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                .toggleStyle(.button)
                .accessibilityLabel("仅显示未读文章")
            }
            #if os(iOS)
            ToolbarItem {
                Button { Task { await model.reload() } } label: { Label("同步文章", systemImage: "arrow.triangle.2.circlepath") }
            }
            #endif
        }
        .refreshable { await model.reload() }
        .task(id: scope) {
            guard !Task.isCancelled else { return }
            #if os(iOS)
            if model.filter.scope != scope { selection = nil }
            #endif
            // The model owns this load across view swaps. A new filter or connection
            // lifecycle change can still cancel it through the model.
            let load = Task { await model.setFilter(ArticleFilter(scope: scope, unreadOnly: model.filter.unreadOnly)) }
            await load.value
        }
        .task(id: PrewarmTrigger(selection: selection, first: rows.first?.id, last: rows.last?.id,
                                 filter: model.filter, revision: model.detailRevision), priority: .utility) {
            await model.prewarmCachedDetails(around: selection)
        }
    }

    #if os(macOS)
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
    #endif

    private struct PrewarmTrigger: Equatable {
        let selection: String?
        let first: String?
        let last: String?
        let filter: ArticleFilter
        let revision: UUID
    }

    @ViewBuilder private func row(_ article: Article) -> some View {
        #if os(macOS)
        ArticleRow(article: article, source: source(article))
            .contentShape(Rectangle())
            .tag(article.id)
            .background(ArticleMouseDownTarget { commandClick in
                guard model.filter.scope == scope, model.containsArticleInCurrentList(article.id) else { return }
                selection = commandClick && selection == article.id ? nil : article.id
            })
        #else
        if showsDetailBesideList {
            Button { selection = article.id } label: {
                ArticleRow(article: article, source: source(article))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(selection == article.id ? Color.accentColor.opacity(0.14) : nil)
        } else {
            NavigationLink(value: MobileRoute.article(article.id)) {
                ArticleRow(article: article, source: source(article))
            }
        }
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

#if os(macOS)
/// Native table selection highlights on mouse-down, but SwiftUI defers updating
/// its binding while AppKit tracks the press. Handle plain presses before tracking.
private struct ArticleListMouseDown: NSViewRepresentable {
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) {}

    final class Monitor: NSView {
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.selectArticle(for: event) == true ? nil : event
            }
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
#endif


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
    static let fullFormat = Date.FormatStyle.dateTime.year().month().day().hour().minute()

    let article: Article
    var style: Style = .full
    var body: some View {
        if let publishedAt = article.publishedAt {
            switch style {
            case .compact: Text(publishedAt, format: .dateTime.year().month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "en_CA")))
            case .full: Text(publishedAt, format: Self.fullFormat)
            }
        }
    }
}
