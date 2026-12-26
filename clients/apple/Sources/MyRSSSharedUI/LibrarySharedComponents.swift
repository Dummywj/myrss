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
    package init(message: String, requiresConnection: Bool = true, retry: (() -> Void)?) {
        self.message = message
        self.requiresConnection = requiresConnection
        self.retry = retry
    }
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    package let message: String
    private let requiresConnection: Bool
    package let retry: (() -> Void)?

    package var body: some View {
        let palette = theme.palette
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HStack(alignment: .top) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(palette.secondaryTextColor)
                Spacer()
                if let retry {
                    Button(requiresConnection && connection.requests.remainingSeconds > 0
                           ? "重试（\(connection.requests.remainingSeconds) 秒）" : "重试", action: retry)
                        .disabled(requiresConnection && !connection.requests.canRequest)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(palette.cardBackgroundColor, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.separatorColor.opacity(0.8)))
        .accessibilityElement(children: .contain)
    }
}
