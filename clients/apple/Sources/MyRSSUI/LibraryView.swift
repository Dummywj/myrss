import MyRSSKit
import SwiftUI
import UniformTypeIdentifiers

enum LibrarySelection: Hashable {
    case all
    case starred
    case group(String)
    case subscription(String)
}
enum LibraryEditor: Identifiable {
    case newSubscription
    case subscription(Subscription)
    case newGroup(String?)
    case group(FeedGroup)

    var id: String {
        switch self {
        case .newSubscription: return "new-subscription"
        case .subscription(let item): return "subscription-" + item.id
        case .newGroup(let parent): return "new-group-" + (parent ?? "root")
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
    @State private var articleSelection: String?
    @State private var selection: LibrarySelection?
    #if os(macOS)
    @State private var onlineLibraryLoadStarted = false
    #endif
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
        let initialSelection: LibrarySelection? = .all
        let initialScope: ArticleScope? = .all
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
        _selection = State(initialValue: initialSelection)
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
                LibraryEditorView(request: request, library: library, jobs: jobs)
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
                        if success { selection = .all }
                    }
                }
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
            }
            .onChange(of: library.isLoading) { wasLoading, isLoading in
                if isLoading && connection.requests.isOnline { onlineLibraryLoadStarted = true }
                if wasLoading && !isLoading && onlineLibraryLoadStarted {
                    onlineLibraryLoadStarted = false
                    validateSelectionAfterLibraryLoad()
                }
            }
            #endif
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
        #if os(macOS)
        NavigationSplitView {
            libraryList
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } content: {
            scope(selection ?? .all)
                .navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 640)
        } detail: {
            // The native split controller otherwise measures the loaded reader's
            // ideal size as a column minimum, expanding every column vertically.
            GeometryReader { viewport in
                SwiftUI.Group {
                    if let articleSelection {
                        ArticleReaderView(id: articleSelection, articles: articles, library: library)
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
        NavigationStack {
            libraryList
                .toolbar { mainToolbar }
                .navigationDestination(for: LibrarySelection.self) { scope($0) }
        }
        #endif
    }

    private var listSelection: Binding<LibrarySelection?>? {
        #if os(macOS)
        $selection
        #else
        nil
        #endif
    }

    private var libraryList: some View {
        List(selection: listSelection) {
            NavigationLink(value: LibrarySelection.all) {
                Label { HStack { Text("全部订阅"); Spacer(); UnreadCount(count: library.unreadCount) } }
                    icon: { Image(systemName: "tray.full") }
            }
            NavigationLink(value: LibrarySelection.starred) { Label("收藏", systemImage: "star") }
            Section("分组与订阅") {
                ForEach(library.groupTree) { node in
                    LibraryGroupBranch(node: node, library: library, preferences: preferences,
                                       edit: { editor = $0 }, remove: { deletion = $0 })
                }
                ForEach(library.subscriptions(in: nil)) { subscription in subscriptionLink(subscription) }
            }
            if library.subscriptions.isEmpty && library.groups.isEmpty && !library.isLoading {
                Text(library.isIncomplete ? "订阅加载失败，请重试。" : "暂无订阅，请添加订阅或导入 OPML。")
                    .foregroundStyle(.secondary)
            }
            if library.isLoading { ProgressView("正在加载订阅…") }
        }
        .navigationTitle("myrss")
        .refreshable { await sync() }
    }

    private func scope(_ selected: LibrarySelection) -> some View {
        let scope: ArticleScope
        switch selected {
        case .all: scope = .all
        case .starred: scope = .starred
        case .group(let id): scope = .group(id)
        case .subscription(let id): scope = .subscription(id)
        }
        return ArticleListView(model: articles, library: library, scope: scope, selection: $articleSelection)
            #if os(iOS)
            .toolbar { mainToolbar }
            #endif
    }

    private func subscriptionLink(_ subscription: Subscription) -> some View {
        SubscriptionLink(subscription: subscription, library: library,
                         edit: { editor = .subscription(subscription) },
                         remove: { deletion = LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false) })
    }

    private func sync() async {
        async let subscriptions: Void = library.load()
        async let content: Void = articles.reload()
        _ = await (subscriptions, content)
        #if os(macOS)
        validateSelectionAfterLibraryLoad()
        #endif
    }

    #if os(macOS)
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
        switch selection ?? .all {
        case .all, .starred: return
        case .group(let id):
            guard library.groups.contains(where: { $0.id == id }) else {
                selection = .all
                preferences.lastScope = .all
                return
            }
        case .subscription(let id):
            guard library.subscriptions.contains(where: { $0.id == id }) else {
                selection = .all
                preferences.lastScope = .all
                return
            }
        }
    }
    #endif

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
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
                Button("新增分组", systemImage: "folder.badge.plus") { editor = .newGroup(nil) }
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
                        Button("查看已有订阅") { selection = .subscription(id); library.clearMessage() }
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

private struct LibraryGroupBranch: View {
    let node: GroupNode
    let library: LibraryModel
    let preferences: ClientPreferences
    let edit: (LibraryEditor) -> Void
    let remove: (LibraryDeletion) -> Void

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: {
            preferences.isGroupExpanded(node.id)
        }, set: { expanded in
            preferences.setGroupExpanded(node.id, expanded)
        })) {
            ForEach(node.children) { child in
                LibraryGroupBranch(node: child, library: library, preferences: preferences,
                                   edit: edit, remove: remove)
            }
            ForEach(library.subscriptions(in: node.id)) { subscription in
                SubscriptionLink(subscription: subscription, library: library,
                                 edit: { edit(.subscription(subscription)) },
                                 remove: { remove(LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false)) })
            }
        } label: {
            NavigationLink(value: LibrarySelection.group(node.id)) { Label(node.group.name, systemImage: "folder") }
                .contextMenu {
                    Button("新增子分组") { edit(.newGroup(node.id)) }
                    Button("改名") { edit(.group(node.group)) }
                    Button("移动分组") { edit(.group(node.group)) }
                    Button("删除分组", role: .destructive) { remove(LibraryDeletion(id: node.id, name: node.group.name, isGroup: true)) }
                }
                .swipeActions {
                    Button("删除", role: .destructive) { remove(LibraryDeletion(id: node.id, name: node.group.name, isGroup: true)) }
                    Button("编辑") { edit(.group(node.group)) }.tint(.blue)
                }
        }
    }
}

struct SubscriptionLink: View {
    let subscription: Subscription
    let library: LibraryModel
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        NavigationLink(value: LibrarySelection.subscription(subscription.id)) { SubscriptionRow(subscription: subscription) }
            .contextMenu {
                Button("改名", action: edit)
                Button("移动到分组", action: edit)
                Button(subscription.paused ? "恢复订阅" : "暂停订阅", action: togglePause)
                Button("退订", role: .destructive, action: remove)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("退订", role: .destructive, action: remove)
                Button("编辑", action: edit).tint(.blue)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button(subscription.paused ? "恢复" : "暂停", action: togglePause).tint(.orange)
            }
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
