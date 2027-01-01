import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UniformTypeIdentifiers

import AppKit

enum SidebarMetrics {
    static let rowIndent: CGFloat = 16
    static let chevronWidth: CGFloat = 18
    static let chevronSpacing: CGFloat = 4
    static let chevronColumnWidth: CGFloat = 22
    static let iconBoxWidth: CGFloat = 18
    static let iconTitleSpacing: CGFloat = 8

    static func groupLeadingInset(depth: Int) -> CGFloat {
        CGFloat(max(depth, 0)) * rowIndent
    }

    static func groupIconLeading(depth: Int) -> CGFloat {
        groupLeadingInset(depth: depth) + chevronColumnWidth
    }

    static func subscriptionLeadingInset(depth: Int) -> CGFloat {
        guard depth >= 1 else { return 0 }
        return CGFloat(depth - 1) * rowIndent + chevronColumnWidth
    }

    static func subscriptionIconLeading(depth: Int) -> CGFloat {
        subscriptionLeadingInset(depth: depth)
    }
}

struct MainView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Binding var showSettings: Bool
    @State private var library: LibraryModel
    @State private var jobs: JobsModel
    @State private var articles: ArticlesModel
    @State private var search: ArticleSearchModel
    @State private var isSearchExpanded = false
    @State private var searchFocus = 0
    @State private var recovery: RecoveryModel
    @State private var preferences: ClientPreferences
    @State private var macNavigation: MacNavigationState
    @State private var sidebarSelection = SidebarMultiSelection()
    @State private var onlineLibraryLoadStarted = false
    @State private var editor: LibraryEditor?
    @State private var deletion: LibraryDeletion?
    @State private var showImport = false
    @State private var showJobs = false
    @State private var fileMessage: String?

    init(client: APIClient, connection: ConnectionModel, showSettings: Binding<Bool>,
         preferences: ClientPreferences, macNavigation: MacNavigationState) {
        self.init(client: client, connection: connection, showSettings: showSettings, preferences: preferences)
        _macNavigation = State(initialValue: macNavigation)
    }

    init(client: APIClient, connection: ConnectionModel, showSettings: Binding<Bool>,
         preferences: ClientPreferences = ClientPreferences()) {
        _showSettings = showSettings
        _preferences = State(initialValue: preferences)
        let initialSelection = LibrarySelection(scope: preferences.lastScope)
        let initialScope = preferences.lastScope
        let message: (Error) -> String = { [weak connection] error in
            guard connection?.client === client else { return error.localizedDescription }
            return connection?.message(for: error) ?? error.localizedDescription
        }
        let offlineStore = client.offlineStore
        let positions = ReaderWebHost.shared.positions
        let library = LibraryModel(client: client, offlineStore: offlineStore, message: message)
        _library = State(initialValue: library)
        let articles = ArticlesModel(client: client, library: library, connection: connection,
                                      offlineStore: offlineStore, preferences: preferences,
                                      initialScope: initialScope, positions: positions, message: message)
        let offlineCache = offlineStore.map { OfflineCacheManager(client: client, offlineStore: $0, articles: articles, library: library) }
        if let offlineCache { connection.registerOfflineCache(offlineCache) }
        let jobs = JobsModel(client: client, library: library, message: message)
        _articles = State(initialValue: articles)
        _search = State(initialValue: ArticleSearchModel(articles: articles))
        _jobs = State(initialValue: jobs)
        _macNavigation = State(initialValue: MacNavigationState(selection: initialSelection))
        _recovery = State(initialValue: RecoveryModel(connection: connection, library: library, articles: articles, jobs: jobs, offlineCache: offlineCache))
    }

    private var theme: ReaderTheme { preferences.effectiveTheme(systemDark: colorScheme == .dark) }

    private func startServices() {
        recovery.start()
        recovery.setActive(scenePhase == .active)
        ReaderWebHost.shared.onPositionSaved = { [weak articles] id, position in
            articles?.recordReadingPosition(position, for: id)
        }
        ReaderWebHost.shared.onPositionFlush = { [weak articles] id, position in
            await articles?.recordReadingPositionImmediately(position, for: id)
        }
        // Start the web content process and load the reader stylesheet before the first article opens.
        ReaderWebHost.shared.warmUp(dark: theme.isDark)
    }

    var body: some View {
        let activeTheme = theme
        let palette = activeTheme.palette
        navigation
            .safeAreaInset(edge: .bottom, spacing: 0) { messages }
            .sheet(item: $editor) { request in
                LibraryEditorView(request: request, library: library, jobs: jobs, onMove: {
                    sidebarSelection.clear()
                })
                .resizableForm(minimum: CGSize(width: 420, height: 320), ideal: CGSize(width: 480, height: 400))
                .appTheme(activeTheme, preferredColorScheme: preferences.preferredColorScheme)
                .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme))
            }
            .sheet(isPresented: $showJobs) {
                JobsView(jobs: jobs, library: library)
                    .resizableForm(minimum: CGSize(width: 520, height: 420), ideal: CGSize(width: 640, height: 520))
                    .appTheme(activeTheme, preferredColorScheme: preferences.preferredColorScheme)
                    .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme))
            }
            .fileImporter(isPresented: $showImport, allowedContentTypes: importTypes) { result in
                switch result {
                case .success(let url):
                    fileMessage = nil
                    Task {
                        do {
                            let data = try await Task.detached { try OPMLMultipart.readFile(at: url) }.value
                            if await jobs.importOPML(data: data, filename: url.lastPathComponent) != nil { showJobs = true }
                        } catch { fileMessage = error.localizedDescription }
                    }
                case .failure(let error): fileMessage = error.localizedDescription
                }
            }
            .confirmationDialog(deletion?.isGroup == true ? "删除分组？" : "退订此源？",
                                isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                                presenting: deletion) { item in
                Button(item.isGroup ? "删除分组" : "退订", role: .destructive) {
                    Task {
                        let success = item.isGroup ? await library.deleteGroup(id: item.id)
                            : await library.deleteSubscription(id: item.id)
                        if success {
                            sidebarSelection.clear()
                            macNavigation.selectScope(.all)
                        }
                    }
                }
                .disabled(item.isGroup && (!connection.requests.isOnline || library.isMutating))
            } message: { item in
                Text(item.isGroup ? "仅可删除空分组“\(item.name)”。" : "将退订“\(item.name)”，之后可重新添加。")
            }
            .task {
                await library.hydrateFromOfflineStore()
                await articles.hydrateFromOfflineStore()
                await connection.offlineCache?.refreshStats()
                startServices()
            }
            .onChange(of: scenePhase) { _, phase in recovery.setActive(phase == .active) }
            .onChange(of: selection) { _, value in
                preferences.lastScope = value.articleScope
                closeSearch()
            }
            .onChange(of: library.isLoading) { wasLoading, isLoading in
                if isLoading && connection.requests.isOnline { onlineLibraryLoadStarted = true }
                if wasLoading && !isLoading && onlineLibraryLoadStarted {
                    onlineLibraryLoadStarted = false
                    validateSelectionAfterLibraryLoad()
                }
            }
            .onChange(of: connection.state) { _, state in
                if state == .unauthorized || state == .unconfigured { closeSearch() }
                if state == .unauthorized {
                    ReaderWebHost.shared.onPositionSaved = nil
                    ReaderWebHost.shared.onPositionFlush = nil
                    recovery.suspend()
                    editor = nil
                    showJobs = false
                    showImport = false
                }
            }
            .onDisappear {
                closeSearch()
                recovery.stop()
                ReaderWebHost.shared.onPositionSaved = nil
                ReaderWebHost.shared.onPositionFlush = nil
            }
            .focusedSceneValue(\.macNavigationActions, macNavigationActions)
            .focusedSceneValue(\.macArticleSearch, MacArticleSearchAction(perform: focusSearch))
            .background(MacArticleSearchShortcuts(focus: focusSearch))
            .background(palette.windowBackgroundColor.ignoresSafeArea())
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            .appTheme(activeTheme, preferredColorScheme: preferences.preferredColorScheme)
            .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme, stylesTables: true))
    }

    @ViewBuilder private var navigation: some View {
        let palette = theme.palette
        NavigationSplitView {
            libraryList()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
                .themedToolbarBackground(palette.toolbarBackgroundColor)
        } content: {
            let hasQuery = !search.trimmedQuery.isEmpty
            ZStack {
                scope(selection, showsDetailBesideList: true)
                    .opacity(hasQuery ? 0 : 1)
                    .allowsHitTesting(!hasQuery)
                    .accessibilityHidden(hasQuery)
                if hasQuery {
                    ArticleSearchResults(model: search, library: library,
                                         selectedID: macNavigation.current.articleId,
                                         select: { id in macNavigation.selectArticle(id, in: selection) })
                }
            }
            .background(palette.listBackgroundColor.ignoresSafeArea())
            .safeAreaInset(edge: .top, spacing: 0) {
                if isSearchExpanded {
                    VStack(spacing: 0) {
                        MacArticleSearchField(model: search, focusRequest: searchFocus, close: closeSearch)
                            .frame(height: 24)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        ThemeDivider()
                    }
                    .background(palette.listBackgroundColor)
                }
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 640)
            .themedToolbarBackground(palette.toolbarBackgroundColor)
        } detail: {
            // The native split controller otherwise measures the loaded reader's
            // ideal size as a column minimum, expanding every column vertically.
            GeometryReader { viewport in
                SwiftUI.Group {
                    if let articleSelection = macNavigation.current.articleId {
                        ArticleReaderView(id: articleSelection, articles: articles, library: library, preferences: preferences)
                    } else {
                        ContentUnavailableView("选择一篇文章", systemImage: "doc.text", description: Text("从文章列表中选择文章开始阅读。"))
                            .foregroundStyle(palette.primaryTextColor)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(palette.readerBackgroundColor.ignoresSafeArea())
                    }
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
                .clipped()
            }
            .frame(minWidth: 360)
            .background(palette.readerBackgroundColor.ignoresSafeArea())
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            // Keep the detail toolbar attached when the reader is replaced by its placeholder.
            .toolbar { mainToolbar }
        }
        .background(palette.windowBackgroundColor.ignoresSafeArea())
        .background(SplitViewPersistence())
    }


    private func libraryList() -> some View {
        let palette = theme.palette
        let rows = SidebarRowBuilder.rows(groups: library.groups, subscriptions: library.subscriptions,
                                          expandedGroupIDs: Set(library.groups.map(\.id)).subtracting(preferences.collapsedGroupIDs))
        let ordinaryIDs = SidebarRow.ordinarySubscriptionIDs(in: rows)
        let selected = sidebarSelection.selectedSubscriptionIDs
        let selectedIDs = selected.isEmpty ? [] : ordinaryIDs.filter(selected.contains)

        return List {
            macScopeRow(.all) {
                HStack(spacing: SidebarMetrics.iconTitleSpacing) {
                    Image(systemName: "tray.full")
                        .foregroundStyle(palette.accentColor)
                        .frame(width: SidebarMetrics.iconBoxWidth, alignment: .center)
                        .accessibilityHidden(true)
                    HStack {
                        Text("全部订阅").foregroundStyle(palette.primaryTextColor)
                        Spacer()
                        UnreadCount(count: library.unreadCount)
                    }
                }
            }
            .modifier(ThemedSidebarRowModifier(isActive: selection == .all && sidebarSelection.selectedSubscriptionIDs.isEmpty, isBatch: false))
            macScopeRow(.starred) {
                HStack(spacing: SidebarMetrics.iconTitleSpacing) {
                    Image(systemName: "star")
                        .foregroundStyle(palette.accentColor)
                        .frame(width: SidebarMetrics.iconBoxWidth, alignment: .center)
                        .accessibilityHidden(true)
                    Text("收藏").foregroundStyle(palette.primaryTextColor)
                }
            }
            .modifier(ThemedSidebarRowModifier(isActive: selection == .starred && sidebarSelection.selectedSubscriptionIDs.isEmpty, isBatch: false))
            Section {
                // Every visible row is a sibling. A moved subscription gets a
                // new identity from its destination instead of changing outline levels.
                ForEach(rows) { row in
                    switch row.kind {
                    case .group(let group):
                        macGroupRow(group, depth: row.depth)
                    case .subscription(let subscription):
                        let isBatchSelected = !subscription.managed && selected.contains(subscription.id)
                        let active = selection == .subscription(subscription.id)
                        SubscriptionLink(subscription: subscription, library: library, landscape: false,
                                         edit: { editor = $0 },
                                         remove: { deletion = LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false) },
                                         depth: row.depth, isSelected: isBatchSelected || (selectedIDs.isEmpty && active),
                                         batchIDs: isBatchSelected ? selectedIDs : [],
                                         activate: { selectSubscription(subscription, visibleOrdinaryIDs: ordinaryIDs) },
                                         clearBatch: { sidebarSelection.clear() })
                            .modifier(ThemedSidebarRowModifier(isActive: active && sidebarSelection.selectedSubscriptionIDs.isEmpty, isBatch: isBatchSelected))
                    }
                }
            } header: {
                groupsHeader
            }
            libraryStatus
        }
        .scrollContentBackground(.hidden)
        .background(palette.sidebarBackgroundColor.ignoresSafeArea())
        .background(MacTableThemeBridge())
        .navigationTitle("myrss")
        .refreshable { await sync() }
        .onChange(of: ordinaryIDs) { _, ids in sidebarSelection.retainVisibleSubscriptions(ids) }
        .background {
            if !sidebarSelection.selectedSubscriptionIDs.isEmpty {
                SidebarEscapeHandler { sidebarSelection.clear() }
            }
        }
    }

    private func macScopeRow<Content: View>(_ scope: LibrarySelection, @ViewBuilder label: () -> Content) -> some View {
        Button {
            sidebarSelection.clear()
            macNavigation.selectScope(scope)
        } label: {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits((selection == scope && sidebarSelection.selectedSubscriptionIDs.isEmpty) ? .isSelected : [])
    }

    private func macGroupRow(_ group: FeedGroup, depth: Int) -> some View {
        let palette = theme.palette
        let isExpanded = preferences.isGroupExpanded(group.id)
        let canOrganize = connection.requests.isOnline && !library.isMutating && !group.managed
        return HStack(spacing: SidebarMetrics.chevronSpacing) {
            Button {
                withAnimation { preferences.setGroupExpanded(group.id, !isExpanded) }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryTextColor)
                    .frame(width: SidebarMetrics.chevronWidth, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(group.name)
            .accessibilityValue(isExpanded ? Text("展开") : Text("折叠"))
            macScopeRow(.group(group.id)) {
                HStack(spacing: SidebarMetrics.iconTitleSpacing) {
                    Image(systemName: "folder")
                        .foregroundStyle(palette.accentColor)
                        .frame(width: SidebarMetrics.iconBoxWidth, alignment: .center)
                        .accessibilityHidden(true)
                    Text(group.name)
                        .foregroundStyle(palette.primaryTextColor)
                        .lineLimit(1)
                }
            }
        }
        .padding(.leading, SidebarMetrics.groupLeadingInset(depth: depth))
        .modifier(SubscriptionDropTarget(library: library, groupId: group.id, isEnabled: canOrganize,
                                         acceptsSubscriptions: !group.managed,
                                         onDrop: {
            sidebarSelection.clear()
            if !isExpanded { preferences.setGroupExpanded(group.id, true) }
        }))
        .contextMenu {
            if !group.managed {
                Button("新建子分组") { editor = .newGroup(parentId: group.id) }
                    .disabled(!canOrganize)
                Button("编辑") { editor = .group(group) }
                    .disabled(!canOrganize)
                Button("删除", role: .destructive) {
                    deletion = LibraryDeletion(id: group.id, name: group.name, isGroup: true)
                }
                .disabled(!canOrganize)
            }
        }
        .modifier(ThemedSidebarRowModifier(isActive: selection == .group(group.id) && sidebarSelection.selectedSubscriptionIDs.isEmpty, isBatch: false))
    }

    private func selectSubscription(_ subscription: Subscription, visibleOrdinaryIDs: [String]) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let currentID: String?
        if case .subscription(let id) = selection { currentID = id } else { currentID = nil }
        if !subscription.managed && modifiers.contains(.shift) {
            sidebarSelection.shiftClick(subscriptionID: subscription.id, visibleOrdinaryIDs: visibleOrdinaryIDs,
                                        currentSubscriptionID: currentID)
        } else if !subscription.managed && modifiers.contains(.command) {
            sidebarSelection.commandClick(subscriptionID: subscription.id, visibleOrdinaryIDs: visibleOrdinaryIDs,
                                          currentSubscriptionID: currentID)
        } else {
            sidebarSelection.normalClick(subscriptionID: subscription.managed ? nil : subscription.id)
            macNavigation.selectScope(.subscription(subscription.id))
        }
    }

    @ViewBuilder private var libraryStatus: some View {
        let palette = theme.palette
        if library.subscriptions.isEmpty && library.groups.isEmpty && !library.isLoading && !connection.requests.prefersCachedContent {
            Text(library.isIncomplete ? "订阅加载失败，请重试。" : "暂无订阅，请添加订阅或导入 OPML。")
                .foregroundStyle(palette.secondaryTextColor)
                .listRowBackground(Color.clear)
        }
        if library.isLoading {
            ProgressView("正在加载订阅…")
                .foregroundStyle(palette.secondaryTextColor)
                .listRowBackground(Color.clear)
        }
    }

    private var groupsHeader: some View {
        let canOrganize = connection.requests.isOnline && !library.isMutating
        return Text("分组与订阅")
            .foregroundStyle(theme.palette.secondaryTextColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                Button("新建分组", systemImage: "folder.badge.plus") { editor = .newGroup() }
                    .disabled(!canOrganize)
            }
            .modifier(SubscriptionDropTarget(library: library, groupId: nil, isEnabled: canOrganize,
                                             onDrop: { sidebarSelection.clear() }))
    }

    private func scope(_ selected: LibrarySelection, showsDetailBesideList: Bool) -> some View {
        let articleSelection = Binding(
            get: { selection == selected ? macNavigation.current.articleId : nil },
            set: { macNavigation.selectArticle($0, in: selected) }
        )
        return ArticleListView(model: articles, library: library, scope: selected.articleScope,
                               selection: articleSelection, showsDetailBesideList: showsDetailBesideList,
                               macNavigationActions: macNavigationActions,
                               searchExpanded: Binding(get: { isSearchExpanded }, set: { expanded in
                                   if expanded { focusSearch() } else { closeSearch() }
                               }))
    }

    private func sync() async {
        async let subscriptions: Void = library.load()
        async let content: Void = articles.reload()
        _ = await (subscriptions, content)
        validateSelectionAfterLibraryLoad()
    }

    private var selection: LibrarySelection { macNavigation.current.selection }

    private var macNavigationActions: MacNavigationActions {
        MacNavigationActions(
            canGoBack: macNavigation.history.canGoBack,
            canGoForward: macNavigation.history.canGoForward,
            back: {
                guard macNavigation.history.canGoBack else { return }
                macNavigation.goBack()
                finishHistoryNavigation()
            },
            forward: {
                guard macNavigation.history.canGoForward else { return }
                macNavigation.goForward()
                finishHistoryNavigation()
            }
        )
    }

    private func finishHistoryNavigation() {
        sidebarSelection.clear()
        if !validSelection(selection) { macNavigation.replaceCurrentWithAll() }
    }

    private func validSelection(_ selection: LibrarySelection) -> Bool {
        switch selection {
        case .all, .starred: return true
        case .group(let id): return library.groups.contains { $0.id == id }
        case .subscription(let id): return library.subscriptions.contains { $0.id == id }
        }
    }

    private func validateSelectionAfterLibraryLoad() {
        guard connection.requests.isOnline, !library.isIncomplete, library.message == nil else { return }
        let current = selection
        switch current {
        case .all, .starred: return
        case .group(let id):
            if library.groups.contains(where: { $0.id == id }) { return }
        case .subscription(let id):
            if library.subscriptions.contains(where: { $0.id == id }) { return }
        }
        sidebarSelection.clear()
        macNavigation.selectScope(.all)
        preferences.lastScope = .all
    }

    private func focusSearch() {
        guard connection.state != .unauthorized else { return }
        isSearchExpanded = true
        searchFocus += 1
    }

    private func closeSearch() {
        isSearchExpanded = false
        search.end()
    }

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { openWindow(id: "myrss-settings") } label: { MainToolbarLabel("设置", systemImage: "gearshape") }
            Button { Task { await sync() } } label: { MainToolbarLabel("同步", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
            Button { showJobs = true } label: { MainToolbarLabel("任务（\(jobs.activeCount)）", systemImage: "list.bullet.rectangle") }
            Menu {
                Button("新增订阅", systemImage: "plus") { editor = .newSubscription }
                Button("新建分组", systemImage: "folder.badge.plus") { editor = .newGroup() }
                    .disabled(!connection.requests.isOnline)
                Button("导入 OPML", systemImage: "square.and.arrow.down") { fileMessage = nil; showImport = true }
            } label: { MainToolbarLabel("添加与导入", systemImage: "plus") }
            .disabled(library.isMutating || jobs.isSubmitting)
        }
    }

    private var isSyncingPendingChanges: Bool {
        articles.isSyncingPendingMutations && articles.pendingMutationCount > 0
    }

    private var hasMessages: Bool {
        if case .failed = connection.state { return true }
        return connection.requests.prefersCachedContent || isSyncingPendingChanges
            || library.message != nil || jobs.message != nil || fileMessage != nil
    }

    @ViewBuilder private var messages: some View {
        let palette = theme.palette
        if hasMessages {
            VStack(alignment: .leading, spacing: 8) {
                if connection.requests.prefersCachedContent {
                    Text((connection.offlineCache?.pendingMutationCount ?? articles.pendingMutationCount) > 0
                         ? "当前离线，已保存的内容可继续阅读。\((connection.offlineCache?.pendingMutationCount ?? articles.pendingMutationCount)) 条已读或收藏将在联网后同步。"
                         : "当前离线，正在显示已保存的内容。")
                        .font(.footnote).foregroundStyle(palette.secondaryTextColor)
                } else if isSyncingPendingChanges {
                    Text("已恢复联网，正在同步 \(articles.pendingMutationCount) 条变更…")
                        .font(.footnote).foregroundStyle(palette.secondaryTextColor)
                }
                if let message = library.message {
                    ErrorBanner(message: message, retry: { Task { await library.load() } })
                    if let id = library.duplicateSubscriptionId {
                        Button("查看已有订阅") {
                            sidebarSelection.clear()
                            macNavigation.selectScope(.subscription(id))
                            library.clearMessage()
                        }
                    }
                }
                if let message = jobs.message {
                    ErrorBanner(message: message, retry: jobs.hasPendingSubmission ? {
                        Task { if await jobs.retrySubmission() != nil { showJobs = true } }
                    } : { showImport = true })
                }
                if let fileMessage { ErrorBanner(message: fileMessage, retry: { showImport = true }) }
                if case .failed(let message) = connection.state { ErrorBanner(message: message, retry: { recovery.recover() }) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.cardBackgroundColor)
            .overlay(alignment: .top) { ThemeDivider() }
        }
    }

    private var importTypes: [UTType] {
        [.xml, UTType(filenameExtension: "opml") ?? .xml]
    }
}


struct SubscriptionLink: View {
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    let subscription: Subscription
    let library: LibraryModel
    let landscape: Bool
    let edit: (LibraryEditor) -> Void
    let remove: () -> Void
    let depth: Int
    let isSelected: Bool
    let batchIDs: [String]
    let activate: () -> Void
    let clearBatch: () -> Void

    var body: some View {
        link
            .contextMenu {
                Button("改名") { edit(.subscription(subscription)) }
                if !subscription.managed { moveMenu }
                Button(subscription.paused ? "恢复订阅" : "暂停订阅", action: togglePause)
                Button("退订", role: .destructive, action: remove)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("退订", role: .destructive, action: remove)
                Button("编辑") { edit(.subscription(subscription)) }.tint(.blue)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button(subscription.paused ? "恢复" : "暂停", action: togglePause).tint(.orange)
            }
    }

    @ViewBuilder private var link: some View {
        let row = Button(action: activate) {
            SubscriptionRow(subscription: subscription)
                .padding(.leading, SidebarMetrics.subscriptionLeadingInset(depth: depth))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        if !subscription.managed && connection.requests.isOnline {
            if isBatchMove {
                row.draggable(SubscriptionDragPayload.encode(ids: batchIDs)) {
                    let palette = theme.palette
                    Label("移动 \(batchIDs.count) 个订阅", systemImage: "folder")
                        .foregroundStyle(palette.primaryTextColor)
                        .padding(8)
                        .background(palette.cardBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.separatorColor))
                }
            } else {
                row.draggable(SubscriptionDragPayload.encode(id: subscription.id))
            }
        } else {
            row
        }
    }

    private var isBatchMove: Bool { moveIDs.count > 1 }

    private var moveIDs: [String] {
        if batchIDs.count > 1 { return batchIDs }
        return [subscription.id]
    }

    private var moveMenu: some View {
        Menu {
            ForEach(moveDestinations, id: \.group.id) { destination in
                Button { move(to: destination.group.id) } label: {
                    if !isBatchMove && destination.group.id == subscription.groupId {
                        Label(destination.path, systemImage: "checkmark")
                    } else {
                        Text(destination.path)
                    }
                }
            }
            if isBatchMove || subscription.groupId != nil {
                Divider()
                Button("移出分组（未分组）", systemImage: "tray") { move(to: nil) }
            }
            Divider()
            Button("新建分组…", systemImage: "folder.badge.plus") {
                edit(.newGroup(movingSubscriptionIds: moveIDs))
            }
        } label: {
            if isBatchMove {
                Label("移动已选 \(moveIDs.count) 个订阅到分组", systemImage: "folder")
            } else {
                Label("移动到分组", systemImage: "folder")
            }
        }
        .disabled(!connection.requests.isOnline || library.isMutating)
    }

    private var moveDestinations: [(group: FeedGroup, path: String)] {
        let groupsById = Dictionary(library.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return library.groups.filter { !$0.managed }.map { group in
            var names = [group.name]
            var visited = Set([group.id])
            var parentId = group.parentId
            while let id = parentId, let parent = groupsById[id], visited.insert(id).inserted {
                names.append(parent.name)
                parentId = parent.parentId
            }
            return (group: group, path: names.reversed().joined(separator: " / "))
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func move(to groupId: String?) {
        if isBatchMove {
            let ids = moveIDs
            clearBatch()
            Task { await library.moveSubscriptions(ids: ids, toGroupId: groupId) }
            return
        }
        Task { await library.moveSubscription(id: subscription.id, toGroupId: groupId) }
    }

    private func togglePause() {
        Task { await library.updateSubscription(id: subscription.id, title: subscription.displayTitle,
                                                groupId: subscription.groupId, paused: !subscription.paused) }
    }
}

enum SubscriptionDragPayload {
    private static let prefix = "myrss-subscription:"
    private static let batchPrefix = "myrss-subscriptions:"

    static func encode(id: String) -> String { prefix + id }

    static func encode(ids: [String]) -> String {
        if ids.count == 1, let id = ids.first { return encode(id: id) }
        let data = (try? JSONEncoder().encode(ids)) ?? Data()
        return batchPrefix + String(decoding: data, as: UTF8.self)
    }

    static func subscriptionId(from payload: String) -> String? {
        guard payload.hasPrefix(prefix) else { return nil }
        let id = payload.dropFirst(prefix.count)
        return id.isEmpty ? nil : String(id)
    }

    static func subscriptionIDs(from payload: String) -> [String]? {
        if let id = subscriptionId(from: payload) { return [id] }
        guard payload.hasPrefix(batchPrefix),
              let ids = try? JSONDecoder().decode([String].self, from: Data(payload.dropFirst(batchPrefix.count).utf8)),
              !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty }) else { return nil }
        return ids
    }
}

private struct SidebarEscapeHandler: NSViewRepresentable {
    let clear: () -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.clear = clear }

    final class Monitor: NSView {
        var clear: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard newWindow != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if let self, let window = self.window, event.window === window,
                   event.keyCode == 53, event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty {
                    self.clear?()
                }
                return event
            }
        }
    }
}

private struct ThemedSidebarRowModifier: ViewModifier {
    @Environment(\.readerTheme) private var theme
    let isActive: Bool
    let isBatch: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let palette = theme.palette
        let fill: Color = if isBatch {
            palette.sidebarBatchSelectionColor
        } else if isActive {
            palette.sidebarSelectionColor
        } else if isHovered {
            palette.rowHoverColor
        } else {
            .clear
        }
        content
            .onHover { isHovered = $0 }
            .listRowBackground(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(fill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
            )
    }
}

private struct SubscriptionDropTarget: ViewModifier {
    @Environment(\.readerTheme) private var theme
    let library: LibraryModel
    let groupId: String?
    let isEnabled: Bool
    var acceptsSubscriptions = true
    let onDrop: () -> Void
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        if acceptsSubscriptions {
            content
                .contentShape(Rectangle())
                .background(isEnabled && isTargeted ? theme.palette.sidebarSelectionColor : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .dropDestination(for: String.self) { items, _ in
                    isTargeted = false
                    guard isEnabled, !library.isMutating, items.count == 1, let item = items.first,
                          let ids = SubscriptionDragPayload.subscriptionIDs(from: item) else { return false }
                    let dragged = Set(ids)
                    guard library.subscriptions.contains(where: {
                        dragged.contains($0.id) && !$0.managed && $0.groupId != groupId
                    }) else { return false }
                    onDrop()
                    Task { await library.moveSubscriptions(ids: ids, toGroupId: groupId) }
                    return true
                } isTargeted: { isTargeted = $0 }
        } else {
            content
        }
    }
}
