#if canImport(UIKit)
import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UniformTypeIdentifiers

import UIKit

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
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Binding var showSettings: Bool
    @State private var library: LibraryModel
    @State private var jobs: JobsModel
    @State private var articles: ArticlesModel
    @State private var recovery: RecoveryModel
    @State private var preferences: ClientPreferences
    @State private var mobileNavigation: PadNavigationState
    @State private var viewportSize: CGSize = .zero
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
        let initialScope: ArticleScope = UIDevice.current.userInterfaceIdiom == .pad ? preferences.lastScope : .all
        _mobileNavigation = State(initialValue: PadNavigationState(lastScope: Self.librarySelection(for: initialScope)))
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
                            if UIDevice.current.userInterfaceIdiom == .pad { validateSelectionAfterLibraryLoad() }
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
            .onChange(of: mobileNavigation.lastScope) { _, value in
                if UIDevice.current.userInterfaceIdiom == .pad {
                    preferences.lastScope = Self.articleScope(for: value)
                }
            }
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
    }

    @ViewBuilder private var navigation: some View {
        let landscape = PadNavigationState.usesLandscapeSplit(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            width: viewportSize.width, height: viewportSize.height
        )
        Group {
            if mobileNavigation.isLandscape {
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
    }

    private var portraitNavigation: some View {
        NavigationStack(path: Binding(get: { mobileNavigation.portraitPath }, set: { mobileNavigation.updatePortraitPath($0) })) {
            libraryList()
                .toolbar { mainToolbar }
                .navigationDestination(for: MobileRoute.self) { route in
                    switch route {
                    case .scope(let selection): scope(selection, showsDetailBesideList: false)
                    case .article(let id): ArticleReaderView(id: id, articles: articles, library: library)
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
                if let articleSelection = mobileNavigation.articleSelection {
                    ArticleReaderView(id: articleSelection, articles: articles, library: library)
                } else {
                    ContentUnavailableView("选择一篇文章", systemImage: "doc.text", description: Text("从文章列表中选择文章开始阅读。"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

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

    @ViewBuilder private var libraryStatus: some View {
        if library.subscriptions.isEmpty && library.groups.isEmpty && !library.isLoading {
            Text(library.isIncomplete ? "订阅加载失败，请重试。" : "暂无订阅，请添加订阅或导入 OPML。")
                .foregroundStyle(.secondary)
        }
        if library.isLoading { ProgressView("正在加载订阅…") }
    }

    private var groupsHeader: some View {
        let canOrganize = connection.requests.isOnline && !library.isMutating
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
    }

    private func scope(_ selected: LibrarySelection, showsDetailBesideList: Bool) -> some View {
        return ArticleListView(model: articles, library: library, scope: Self.articleScope(for: selected),
                               selection: $mobileNavigation.articleSelection, showsDetailBesideList: showsDetailBesideList)
            .toolbar { mainToolbar }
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


    private func validateSelectionAfterLibraryLoad() {
        guard connection.requests.isOnline, !library.isIncomplete, library.message == nil else { return }
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let current = mobileNavigation.lastScope
        switch current {
        case .all, .starred: return
        case .group(let id):
            if library.groups.contains(where: { $0.id == id }) { return }
        case .subscription(let id):
            if library.subscriptions.contains(where: { $0.id == id }) { return }
        }
        mobileNavigation.fallBackToAll()
        preferences.lastScope = .all
    }

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { showSettings = true } label: { Label("设置", systemImage: "gearshape") }
            Menu {
                Button("同步", systemImage: "arrow.clockwise") { Task { await sync() } }
                Button("任务（\(jobs.activeCount)）", systemImage: "list.bullet.rectangle") { showJobs = true }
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
                            mobileNavigation.showScope(.subscription(id))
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


struct SubscriptionLink: View {
    @Environment(ConnectionModel.self) private var connection
    let subscription: Subscription
    let library: LibraryModel
    let landscape: Bool
    let edit: (LibraryEditor) -> Void
    let remove: () -> Void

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
        let row = LibraryScopeLink(selection: .subscription(subscription.id), landscape: landscape) {
            SubscriptionRow(subscription: subscription)
        }
        row
    }

    private var isBatchMove: Bool { moveIDs.count > 1 }

    private var moveIDs: [String] {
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
        Task { await library.moveSubscription(id: subscription.id, toGroupId: groupId) }
    }

    private func togglePause() {
        Task { await library.updateSubscription(id: subscription.id, title: subscription.displayTitle,
                                                groupId: subscription.groupId, paused: !subscription.paused) }
    }
}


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
#endif
