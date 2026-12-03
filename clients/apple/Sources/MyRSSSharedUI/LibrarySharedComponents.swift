import MyRSSKit
import SwiftUI

package enum LibraryEditor: Identifiable {
    case newSubscription
    case subscription(Subscription)
    case newGroup(parentId: String? = nil, movingSubscriptionIds: [String] = [])
    case group(FeedGroup)

    package var id: String {
        switch self {
        case .newSubscription: return "new-subscription"
        case .subscription(let item): return "subscription-" + item.id
        case .newGroup(let parent, let ids): return "new-group-" + (ids.first ?? parent ?? "root")
        case .group(let group): return "group-" + group.id
        }
    }
}

package struct LibraryDeletion: Identifiable {
    package init(id: String, name: String, isGroup: Bool) {
        self.id = id
        self.name = name
        self.isGroup = isGroup
    }
    package let id: String
    package let name: String
    package let isGroup: Bool
}

package struct ErrorBanner: View {
    package init(message: String, retry: (() -> Void)?) {
        self.message = message
        self.retry = retry
    }
    @Environment(ConnectionModel.self) private var connection
    package let message: String
    package let retry: (() -> Void)?

    package var body: some View {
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
