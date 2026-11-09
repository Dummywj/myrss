import MyRSSKit
import SwiftUI

struct LibraryEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ConnectionModel.self) private var connection
    let request: LibraryEditor
    let library: LibraryModel
    let jobs: JobsModel
    @State private var name = ""
    @State private var feedURL = ""
    @State private var groupId: String?
    @State private var paused = false

    var body: some View {
        NavigationStack {
            Form {
                if isSubscription {
                    if case .newSubscription = request {
                        TextField("订阅源地址（https://…）", text: $feedURL)
                            .autocorrectionDisabled()
                    }
                    TextField("显示名称", text: $name)
                    Picker("所属分组", selection: $groupId) { groupOptions }
                    if case .subscription = request { Toggle("暂停自动刷新", isOn: $paused) }
                } else {
                    TextField("分组名称", text: $name)
                    Picker("父分组", selection: $groupId) { groupOptions }
                }
                if let message = library.message { ErrorBanner(message: message, retry: { Task { await save() } }) }
                if library.isMutating { ProgressView("正在保存…") }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Button("保存") { Task { await save() } }
                            .disabled(!canSave || library.isMutating || !connection.requests.canRequest)
                    }
                }
            }
            .onAppear(perform: prepare)
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, maxWidth: .infinity,
               minHeight: 320, idealHeight: 400, maxHeight: .infinity)
        .background(ResizableWindow(minimum: CGSize(width: 420, height: 320)))
        #endif
    }

    @ViewBuilder private var groupOptions: some View {
        Text(isSubscription ? "不分组" : "顶层分组").tag(String?.none)
        ForEach(availableGroups) { group in Text(group.name).tag(Optional(group.id)) }
    }

    private var availableGroups: [FeedGroup] {
        let excluded: Set<String>
        if case .group(let group) = request { excluded = library.descendants(of: group.id) }
        else { excluded = [] }
        return library.groups.filter { !excluded.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var isSubscription: Bool {
        switch request { case .newSubscription, .subscription: return true; default: return false }
    }

    private var title: String {
        switch request {
        case .newSubscription: return "新增订阅"
        case .subscription: return "编辑订阅"
        case .newGroup: return "新增分组"
        case .group: return "编辑分组"
        }
    }

    private var canSave: Bool {
        if case .newSubscription = request { return !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func prepare() {
        library.clearMessage()
        switch request {
        case .newSubscription: break
        case .subscription(let subscription):
            name = subscription.displayTitle; groupId = subscription.groupId; paused = subscription.paused
        case .newGroup(let parent): groupId = parent
        case .group(let group): name = group.name; groupId = group.parentId
        }
    }

    private func save() async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let success: Bool
        switch request {
        case .newSubscription:
            if let created = await library.addSubscription(feedURL: feedURL, title: name, groupId: groupId) {
                jobs.trackInitialRefresh(id: created.initialRefreshJobId)
                success = true
            } else { success = false }
        case .subscription(let subscription):
            success = await library.updateSubscription(id: subscription.id, title: name, groupId: groupId, paused: paused)
        case .newGroup:
            success = await library.addGroup(name: name, parentId: groupId)
        case .group(let group):
            success = await library.updateGroup(id: group.id, name: name, parentId: groupId)
        }
        if success { dismiss() }
    }
}
