import MyRSSKit
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum LibraryEditor: Identifiable {
    case newSubscription
    case subscription(Subscription)
    case newGroup(parentId: String? = nil, movingSubscriptionIds: [String] = [])
    case group(FeedGroup)

    var id: String {
        switch self {
        case .newSubscription: return "new-subscription"
        case .subscription(let item): return "subscription-" + item.id
        case .newGroup(let parent, let ids):
            return "new-group-" + (ids.first ?? parent ?? "root")
        case .group(let group): return "group-" + group.id
        }
    }
}

struct LibraryDeletion: Identifiable {
    let id: String
    let name: String
    let isGroup: Bool
}

struct MainView: View {
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Binding var showSettings: Bool
    @State private var library: LibraryModel
    @State private var jobs: JobsModel
    @State private var articles: ArticlesModel
    @State private var recovery: RecoveryModel
    @State private var preferences: ClientPreferences
    #if os(macOS)
    @State private var articleSelection: String?
    @State private var selection: LibrarySelection?
    @State private var sidebarSelection = SidebarMultiSelection()
    @State private var navigationHistory = NavigationHistory<MacNavigationEntry>()
    @State private var isReplayingHistory = false
    #else
    @State private var mobileNavigation: PadNavigationState
    @State private var viewportSize: CGSize = .zero
    #endif
    @State private var onlineLibraryLoadStarted = false
    @State private var editor: LibraryEditor?
    @State private var deletion: LibraryDeletion?
    @State private var showImport = false
    @State private var showJobs = false
    @State private var fileMessage: String?

    init(client: APIClient, connection: ConnectionModel, showSettings: Binding<Bool>,
         preferences: ClientPreferences = ClientPreferences()) {
        _showSettings = showSettings
        _preferences = State(initialValue: preferences)
        #if os(macOS)
        let initialSelection = Self.librarySelection(for: preferences.lastScope)
        let initialScope = preferences.lastScope
        #else
        let initialScope: ArticleScope = UIDevice.current.userInterfaceIdiom == .pad ? preferences.lastScope : .all
        _mobileNavigation = State(initialValue: PadNavigationState(lastScope: Self.librarySelection(for: initialScope)))
        #endif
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
        _jobs = State(initialValue: jobs)
        #if os(macOS)
        _selection = State(initialValue: initialSelection)
        #endif
        _recovery = State(initialValue: RecoveryModel(connection: connection, library: library, articles: articles, jobs: jobs, offlineCache: offlineCache))
    }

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
        ReaderWebHost.shared.warmUp(dark: colorScheme == .dark)
    }

    var body: some View {
        navigation
            .safeAreaInset(edge: .bottom, spacing: 0) { messages }
            .sheet(item: $editor) { request in
                LibraryEditorView(request: request, library: library, jobs: jobs, onMove: {
                    #if os(macOS)
                    sidebarSelection.clear()
                    #endif
                })
            }
            .sheet(isPresented: $showJobs) { JobsView(jobs: jobs, library: library) }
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
                            #if os(macOS)
                            sidebarSelection.clear()
                            selection = .all
                            #else
                            if UIDevice.current.userInterfaceIdiom == .pad { validateSelectionAfterLibraryLoad() }
                            #endif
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
            #if os(macOS)
            .onChange(of: selection) { _, value in
                preferences.lastScope = Self.articleScope(for: value ?? .all)
                scheduleNavigationHistoryRecord()
            }
            .onChange(of: articleSelection) { _, _ in
                scheduleNavigationHistoryRecord()
            }
            #else
            .onChange(of: mobileNavigation.lastScope) { _, value in
                if UIDevice.current.userInterfaceIdiom == .pad {
                    preferences.lastScope = Self.articleScope(for: value)
                }
            }
            #endif
            .onChange(of: library.isLoading) { wasLoading, isLoading in
                if isLoading && connection.requests.isOnline { onlineLibraryLoadStarted = true }
                if wasLoading && !isLoading && onlineLibraryLoadStarted {
                    onlineLibraryLoadStarted = false
                    validateSelectionAfterLibraryLoad()
                }
            }
            .onChange(of: connection.state) { _, state in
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
                recovery.stop()
                ReaderWebHost.shared.onPositionSaved = nil
                ReaderWebHost.shared.onPositionFlush = nil
            }
            #if os(macOS)
            .onAppear { seedNavigationHistory() }
            .focusedSceneValue(\.macNavigationActions, MacNavigationActions(
                canGoBack: navigationHistory.canGoBack,
                canGoForward: navigationHistory.canGoForward,
                back: navigateBack,
                forward: navigateForward
            ))
            #endif
    }

    @ViewBuilder private var navigation: some View {
        #if os(macOS)
        NavigationSplitView {
            libraryList()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } content: {
            scope(selection ?? .all, showsDetailBesideList: true)
                .navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 640)
        } detail: {
            // The native split controller otherwise measures the loaded reader's
            // ideal size as a column minimum, expanding every column vertically.
            GeometryReader { viewport in
                SwiftUI.Group {
                    if let articleSelection {
                        ArticleReaderView(id: articleSelection, articles: articles, library: library, preferences: preferences)
                    } else {
                        ContentUnavailableView("选择一篇文章", systemImage: "doc.text", description: Text("从文章列表中选择文章开始阅读。"))
                    }
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
                .clipped()
            }
            .frame(minWidth: 360)
            // Keep the detail toolbar attached when the reader is replaced by its placeholder.
            .toolbar { mainToolbar }
        }
        .background(SplitViewPersistence())
        #else
        let landscape = PadNavigationState.usesLandscapeSplit(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            width: viewportSize.width, height: viewportSize.height
        )
        let immersive = ReaderPagination.isImmersive(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            width: viewportSize.width, height: viewportSize.height, hasArticle: mobileNavigation.articleSelection != nil
        )
        Group {
            if immersive, let articleID = mobileNavigation.articleSelection {
                NavigationStack {
                    ArticleReaderView(id: articleID, articles: articles, library: library, preferences: preferences,
                                      closeImmersive: closeImmersiveReader)
                }
            } else if mobileNavigation.isLandscape {
                landscapeNavigation(viewportWidth: viewportSize.width)
            } else {
                portraitNavigation
            }
        }
        .background {
            // The keyboard can make a portrait viewport wider than it is tall.
            // Ignore it only when measuring, so navigation still avoids the keyboard.
            GeometryReader { viewport in
                Color.clear.onChange(of: viewport.size, initial: true) { _, size in
                    viewportSize = size
                }
            }
            .ignoresSafeArea(.keyboard)
            .allowsHitTesting(false)
        }
        .onChange(of: landscape, initial: true) { _, landscape in
            mobileNavigation.transition(toLandscape: landscape)
        }
        #endif
    }

    #if os(iOS)
    private func closeImmersiveReader() {
        ReaderWebHost.shared.flushPosition()
        if mobileNavigation.isLandscape {
            mobileNavigation.articleSelection = nil
        } else {
            mobileNavigation.updatePortraitPath(Array(mobileNavigation.portraitPath.dropLast()))
        }
    }

    private var portraitNavigation: some View {
        NavigationStack(path: Binding(get: { mobileNavigation.portraitPath }, set: { mobileNavigation.updatePortraitPath($0) })) {
            libraryList()
                .toolbar { mainToolbar }
                .navigationDestination(for: MobileRoute.self) { route in
                    switch route {
                    case .scope(let selection): scope(selection, showsDetailBesideList: false)
                    case .article(let id):
                        ArticleReaderView(id: id, articles: articles, library: library, preferences: preferences)
                    }
                }
        }
    }

    private func landscapeNavigation(viewportWidth: Double) -> some View {
        HStack(spacing: 0) {
            NavigationStack(path: Binding(get: { mobileNavigation.landscapeScopePath },
                                          set: { mobileNavigation.updateLandscapeScopePath($0) })) {
                libraryList(landscape: true)
                    .toolbar { mainToolbar }
                    .navigationDestination(for: LibrarySelection.self) { selection in
                        scope(selection, showsDetailBesideList: true)
                    }
            }
            .frame(width: min(360, max(310, (viewportWidth * 0.32).rounded())))
            Divider()
            NavigationStack {
                ContentUnavailableView("选择一篇文章", systemImage: "doc.text", description: Text("从文章列表中选择文章开始阅读。"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    #endif

    #if os(macOS)
    private func libraryList() -> some View {
        let rows = SidebarRowBuilder.rows(groups: library.groups, subscriptions: library.subscriptions,
                                          expandedGroupIDs: Set(library.groups.map(\.id)).subtracting(preferences.collapsedGroupIDs))
        let ordinaryIDs = SidebarRow.ordinarySubscriptionIDs(in: rows)
        let selectedIDs = ordinaryIDs.filter(sidebarSelection.selectedSubscriptionIDs.contains)

        return List {
            macScopeRow(.all) {
                Label { HStack { Text("全部订阅"); Spacer(); UnreadCount(count: library.unreadCount) } }
                    icon: { Image(systemName: "tray.full") }
            }
            .listRowBackground(sidebarBackground(active: (selection ?? .all) == .all))
            macScopeRow(.starred) { Label("收藏", systemImage: "star") }
                .listRowBackground(sidebarBackground(active: selection == .starred))
            Section {
                // Every visible row is a sibling. A moved subscription gets a
                // new identity from its destination instead of changing outline levels.
                ForEach(rows) { row in
                    switch row.kind {
                    case .group(let group):
                        macGroupRow(group, depth: row.depth)
                    case .subscription(let subscription):
                        let isBatchSelected = selectedIDs.contains(subscription.id)
                        let active = selection == .subscription(subscription.id)
                        SubscriptionLink(subscription: subscription, library: library, landscape: false,
                                         edit: { editor = $0 },
                                         remove: { deletion = LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false) },
                                         depth: row.depth, isSelected: isBatchSelected || (selectedIDs.isEmpty && active),
                                         batchIDs: isBatchSelected ? selectedIDs : [],
                                         activate: { selectSubscription(subscription, visibleOrdinaryIDs: ordinaryIDs) },
                                         clearBatch: { sidebarSelection.clear() })
                            .listRowBackground(sidebarBackground(active: active, batch: isBatchSelected))
                    }
                }
            } header: {
                groupsHeader
            }
            libraryStatus
        }
        .navigationTitle("myrss")
        .refreshable { await sync() }
        .onChange(of: ordinaryIDs) { _, ids in sidebarSelection.retainVisibleSubscriptions(ids) }
        .background {
            if !sidebarSelection.selectedSubscriptionIDs.isEmpty {
                SidebarEscapeHandler { sidebarSelection.clear() }
            }
        }
    }

    private func sidebarBackground(active: Bool, batch: Bool = false) -> Color {
        if batch { return .accentColor.opacity(0.24) }
        if active && sidebarSelection.selectedSubscriptionIDs.isEmpty { return .accentColor.opacity(0.14) }
        return .clear
    }

    private func macScopeRow<Content: View>(_ scope: LibrarySelection, @ViewBuilder label: () -> Content) -> some View {
        Button {
            sidebarSelection.clear()
            selection = scope
        } label: {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(((selection ?? .all) == scope && sidebarSelection.selectedSubscriptionIDs.isEmpty) ? .isSelected : [])
    }

    private func macGroupRow(_ group: FeedGroup, depth: Int) -> some View {
        let isExpanded = preferences.isGroupExpanded(group.id)
        let canOrganize = connection.requests.isOnline && !library.isMutating && !group.managed
        return HStack(spacing: 4) {
            Button {
                withAnimation { preferences.setGroupExpanded(group.id, !isExpanded) }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(group.name)
            .accessibilityValue(isExpanded ? Text("展开") : Text("折叠"))
            macScopeRow(.group(group.id)) {
                Label(group.name, systemImage: "folder").lineLimit(1)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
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
        .listRowBackground(sidebarBackground(active: selection == .group(group.id)))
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
            selection = .subscription(subscription.id)
        }
    }
    #else
    private func libraryList(landscape: Bool = false) -> some View {
        List {
            LibraryScopeLink(selection: .all, landscape: landscape) {
                Label { HStack { Text("全部订阅"); Spacer(); UnreadCount(count: library.unreadCount) } }
                    icon: { Image(systemName: "tray.full") }
            }
            LibraryScopeLink(selection: .starred, landscape: landscape) { Label("收藏", systemImage: "star") }
            Section {
                ForEach(library.groupTree) { node in
                    LibraryGroupBranch(node: node, library: library, preferences: preferences, landscape: landscape,
                                       edit: { editor = $0 }, remove: { deletion = $0 })
                }
                ForEach(library.subscriptions(in: nil)) { subscription in
                    SubscriptionLink(subscription: subscription, library: library, landscape: landscape,
                                     edit: { editor = $0 },
                                     remove: { deletion = LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false) })
                }
            } header: {
                groupsHeader
            }
            libraryStatus
        }
        .navigationTitle("myrss")
        .refreshable { await sync() }
    }
    #endif

    @ViewBuilder private var libraryStatus: some View {
        if library.subscriptions.isEmpty && library.groups.isEmpty && !library.isLoading {
            Text(library.isIncomplete ? "订阅加载失败，请重试。" : "暂无订阅，请添加订阅或导入 OPML。")
                .foregroundStyle(.secondary)
        }
        if library.isLoading { ProgressView("正在加载订阅…") }
    }

    private var groupsHeader: some View {
        let canOrganize = connection.requests.isOnline && !library.isMutating
        #if os(macOS)
        return Text("分组与订阅")
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                Button("新建分组", systemImage: "folder.badge.plus") { editor = .newGroup() }
                    .disabled(!canOrganize)
            }
            .modifier(SubscriptionDropTarget(library: library, groupId: nil, isEnabled: canOrganize,
                                             onDrop: { sidebarSelection.clear() }))
        #else
        return HStack {
            Text("分组与订阅")
            Spacer()
            Button { editor = .newGroup() } label: {
                Label("新建分组", systemImage: "folder.badge.plus")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("新建分组")
            .help("新建分组")
            .disabled(!canOrganize)
        }
        #endif
    }

    private func scope(_ selected: LibrarySelection, showsDetailBesideList: Bool) -> some View {
        #if os(macOS)
        let selection = $articleSelection
        #else
        let selection = $mobileNavigation.articleSelection
        #endif
        return ArticleListView(model: articles, library: library, scope: Self.articleScope(for: selected),
                               selection: selection, showsDetailBesideList: showsDetailBesideList)
            #if os(iOS)
            .toolbar { mainToolbar }
            #endif
    }

    private func sync() async {
        async let subscriptions: Void = library.load()
        async let content: Void = articles.reload()
        _ = await (subscriptions, content)
        validateSelectionAfterLibraryLoad()
    }

    private static func librarySelection(for scope: ArticleScope) -> LibrarySelection {
        switch scope {
        case .all: return .all
        case .starred: return .starred
        case .group(let id): return .group(id)
        case .subscription(let id): return .subscription(id)
        }
    }

    private static func articleScope(for selection: LibrarySelection) -> ArticleScope {
        switch selection {
        case .all: return .all
        case .starred: return .starred
        case .group(let id): return .group(id)
        case .subscription(let id): return .subscription(id)
        }
    }

    #if os(macOS)
    private var currentNavigationEntry: MacNavigationEntry {
        MacNavigationEntry(selection: selection ?? .all, articleId: articleSelection)
    }

    private func seedNavigationHistory() {
        guard navigationHistory.entries.isEmpty else { return }
        navigationHistory.visit(currentNavigationEntry)
    }

    private func scheduleNavigationHistoryRecord() {
        guard !isReplayingHistory else { return }
        DispatchQueue.main.async {
            guard !self.isReplayingHistory else { return }
            guard self.navigationHistory.current != self.currentNavigationEntry else { return }
            self.navigationHistory.visit(self.currentNavigationEntry)
        }
    }

    private func navigateBack() {
        guard let entry = navigationHistory.goBack() else { return }
        applyNavigationHistoryEntry(entry)
    }

    private func navigateForward() {
        guard let entry = navigationHistory.goForward() else { return }
        applyNavigationHistoryEntry(entry)
    }

    private func applyNavigationHistoryEntry(_ entry: MacNavigationEntry) {
        let resolvedSelection = validSelection(entry.selection) ? entry.selection : .all
        let resolvedEntry = MacNavigationEntry(selection: resolvedSelection,
                                               articleId: resolvedSelection == entry.selection ? entry.articleId : nil)
        isReplayingHistory = true
        sidebarSelection.clear()
        selection = resolvedEntry.selection
        articleSelection = resolvedEntry.articleId
        if resolvedEntry != entry { navigationHistory.replaceCurrent(with: resolvedEntry) }
        DispatchQueue.main.async { self.isReplayingHistory = false }
    }

    private func validSelection(_ selection: LibrarySelection) -> Bool {
        switch selection {
        case .all, .starred: return true
        case .group(let id): return library.groups.contains { $0.id == id }
        case .subscription(let id): return library.subscriptions.contains { $0.id == id }
        }
    }
    #endif

    private func validateSelectionAfterLibraryLoad() {
        guard connection.requests.isOnline, !library.isIncomplete, library.message == nil else { return }
        #if os(macOS)
        let current = selection ?? .all
        #else
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let current = mobileNavigation.lastScope
        #endif
        switch current {
        case .all, .starred: return
        case .group(let id):
            if library.groups.contains(where: { $0.id == id }) { return }
        case .subscription(let id):
            if library.subscriptions.contains(where: { $0.id == id }) { return }
        }
        #if os(macOS)
        sidebarSelection.clear()
        selection = .all
        #else
        mobileNavigation.fallBackToAll()
        #endif
        preferences.lastScope = .all
    }

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
        #if os(macOS)
        ToolbarItemGroup(placement: .navigation) {
            Button(action: navigateBack) {
                Label("后退", systemImage: "chevron.left")
            }
            .disabled(!navigationHistory.canGoBack)
            .help("后退 (⌘[)")
            .accessibilityLabel("后退")
            Button(action: navigateForward) {
                Label("前进", systemImage: "chevron.right")
            }
            .disabled(!navigationHistory.canGoForward)
            .help("前进 (⌘])")
            .accessibilityLabel("前进")
        }
        #endif
        ToolbarItemGroup {
            #if os(macOS)
            Button { openWindow(id: "myrss-settings") } label: { Label("设置", systemImage: "gearshape") }
            #else
            Button { showSettings = true } label: { Label("设置", systemImage: "gearshape") }
            #endif
            #if os(macOS)
            Button { Task { await sync() } } label: { Label("同步", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
            Button { showJobs = true } label: { Label("任务（\(jobs.activeCount)）", systemImage: "list.bullet.rectangle") }
            #endif
            Menu {
                #if os(iOS)
                Button("同步", systemImage: "arrow.clockwise") { Task { await sync() } }
                Button("任务（\(jobs.activeCount)）", systemImage: "list.bullet.rectangle") { showJobs = true }
                #endif
                Button("新增订阅", systemImage: "plus") { editor = .newSubscription }
                Button("新建分组", systemImage: "folder.badge.plus") { editor = .newGroup() }
                    .disabled(!connection.requests.isOnline)
                Button("导入 OPML", systemImage: "square.and.arrow.down") { fileMessage = nil; showImport = true }
            } label: { Label("添加与导入", systemImage: "plus") }
            .disabled(library.isMutating || jobs.isSubmitting)
        }
    }

    private var isSyncingPendingChanges: Bool {
        articles.isSyncingPendingMutations && articles.pendingMutationCount > 0
    }

    private var hasMessages: Bool {
        if case .failed = connection.state { return true }
        return !connection.requests.isOnline || isSyncingPendingChanges
            || library.message != nil || jobs.message != nil || fileMessage != nil
    }

    @ViewBuilder private var messages: some View {
        if hasMessages {
            VStack(alignment: .leading, spacing: 8) {
                if !connection.requests.isOnline {
                    Text((connection.offlineCache?.pendingMutationCount ?? articles.pendingMutationCount) > 0
                         ? "当前离线，已保存的内容可继续阅读。\((connection.offlineCache?.pendingMutationCount ?? articles.pendingMutationCount)) 条已读或收藏将在联网后同步。"
                         : "当前离线，正在显示已保存的内容。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if isSyncingPendingChanges {
                    Text("已恢复联网，正在同步 \(articles.pendingMutationCount) 条变更…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let message = library.message {
                    ErrorBanner(message: message, retry: { Task { await library.load() } })
                    if let id = library.duplicateSubscriptionId {
                        Button("查看已有订阅") {
                            #if os(macOS)
                            sidebarSelection.clear()
                            selection = .subscription(id)
                            #else
                            mobileNavigation.showScope(.subscription(id))
                            #endif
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
            .background(.regularMaterial)
        }
    }

    private var importTypes: [UTType] {
        [.xml, UTType(filenameExtension: "opml") ?? .xml]
    }
}

#if os(iOS)
private struct LibraryScopeLink<Label: View>: View {
    let selection: LibrarySelection
    let landscape: Bool
    @ViewBuilder let label: () -> Label

    var body: some View {
        if landscape {
            NavigationLink(value: selection, label: label)
        } else {
            NavigationLink(value: MobileRoute.scope(selection), label: label)
        }
    }
}

private struct LibraryGroupBranch: View {
    @Environment(ConnectionModel.self) private var connection
    let node: GroupNode
    let library: LibraryModel
    let preferences: ClientPreferences
    let landscape: Bool
    let edit: (LibraryEditor) -> Void
    let remove: (LibraryDeletion) -> Void

    private var canOrganize: Bool { connection.requests.isOnline && !library.isMutating }

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: {
            preferences.isGroupExpanded(node.id)
        }, set: { expanded in
            preferences.setGroupExpanded(node.id, expanded)
        })) {
            ForEach(node.children) { child in
                LibraryGroupBranch(node: child, library: library, preferences: preferences, landscape: landscape,
                                   edit: edit, remove: remove)
            }
            ForEach(library.subscriptions(in: node.id)) { subscription in
                SubscriptionLink(subscription: subscription, library: library, landscape: landscape,
                                 edit: edit,
                                 remove: { remove(LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false)) })
            }
        } label: {
            LibraryScopeLink(selection: .group(node.id), landscape: landscape) {
                Label(node.group.name, systemImage: "folder")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
                .contextMenu {
                    if !node.group.managed {
                        Button("新建子分组") { edit(.newGroup(parentId: node.id)) }
                            .disabled(!canOrganize)
                        Button("编辑") { edit(.group(node.group)) }
                            .disabled(!canOrganize)
                        Button("删除", role: .destructive, action: deleteGroup)
                            .disabled(!canOrganize)
                    }
                }
                .swipeActions {
                    if !node.group.managed {
                        Button("删除", role: .destructive, action: deleteGroup)
                            .disabled(!canOrganize)
                        Button("编辑") { edit(.group(node.group)) }.tint(.blue)
                            .disabled(!canOrganize)
                    }
                }
        }
    }

    private func deleteGroup() {
        remove(LibraryDeletion(id: node.id, name: node.group.name, isGroup: true))
    }
}

#endif

struct SubscriptionLink: View {
    @Environment(ConnectionModel.self) private var connection
    let subscription: Subscription
    let library: LibraryModel
    let landscape: Bool
    let edit: (LibraryEditor) -> Void
    let remove: () -> Void
    #if os(macOS)
    let depth: Int
    let isSelected: Bool
    let batchIDs: [String]
    let activate: () -> Void
    let clearBatch: () -> Void
    #endif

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
        #if os(macOS)
        let row = Button(action: activate) {
            SubscriptionRow(subscription: subscription)
                .padding(.leading, CGFloat(depth) * 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        if !subscription.managed && connection.requests.isOnline {
            if isBatchMove {
                row.draggable(SubscriptionDragPayload.encode(ids: batchIDs)) {
                    Label("移动 \(batchIDs.count) 个订阅", systemImage: "folder")
                        .padding(8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                }
            } else {
                row.draggable(SubscriptionDragPayload.encode(id: subscription.id))
            }
        } else {
            row
        }
        #else
        let row = LibraryScopeLink(selection: .subscription(subscription.id), landscape: landscape) {
            SubscriptionRow(subscription: subscription)
        }
        row
        #endif
    }

    private var isBatchMove: Bool { moveIDs.count > 1 }

    private var moveIDs: [String] {
        #if os(macOS)
        if batchIDs.count > 1 { return batchIDs }
        #endif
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
        #if os(macOS)
        if isBatchMove {
            let ids = moveIDs
            clearBatch()
            Task { await library.moveSubscriptions(ids: ids, toGroupId: groupId) }
            return
        }
        #endif
        Task { await library.moveSubscription(id: subscription.id, toGroupId: groupId) }
    }

    private func togglePause() {
        Task { await library.updateSubscription(id: subscription.id, title: subscription.displayTitle,
                                                groupId: subscription.groupId, paused: !subscription.paused) }
    }
}

#if os(macOS)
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

private struct SubscriptionDropTarget: ViewModifier {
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
                .background(isEnabled && isTargeted ? Color.accentColor.opacity(0.14) : .clear,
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
#endif

struct SubscriptionRow: View {
    let subscription: Subscription

    var body: some View {
        HStack {
            Image(systemName: subscription.paused ? "pause.circle" : "dot.radiowaves.left.and.right")
                .foregroundStyle(.secondary).frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(subscription.displayTitle).lineLimit(1)
                if subscription.paused { Text("已暂停").font(.caption2).foregroundStyle(.tertiary) }
            }
            Spacer(minLength: 4)
            UnreadCount(count: subscription.unreadCount)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Trailing unread count; hidden when zero to keep the sidebar quiet.
struct UnreadCount: View {
    let count: Int
    var body: some View {
        if count > 0 {
            Text(count, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel("\(count) 篇未读")
        }
    }
}

struct ErrorBanner: View {
    @Environment(ConnectionModel.self) private var connection
    let message: String
    let retry: (() -> Void)?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HStack(alignment: .top) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                Spacer()
                if let retry {
                    Button(connection.requests.remainingSeconds > 0 ? "重试（\(connection.requests.remainingSeconds) 秒）" : "重试", action: retry)
                        .disabled(!connection.requests.canRequest)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }
}
