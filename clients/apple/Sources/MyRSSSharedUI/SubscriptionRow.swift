import MyRSSKit
import SwiftUI

package struct SubscriptionRow: View {
    @Environment(\.readerTheme) private var theme
    private let subscription: Subscription

    package init(subscription: Subscription) { self.subscription = subscription }

    package var body: some View {
        let palette = theme.palette
        HStack(spacing: 8) {
            Image(systemName: subscription.paused ? "pause.circle" : "dot.radiowaves.left.and.right")
                .foregroundStyle(palette.secondaryTextColor)
                .frame(width: 18, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(subscription.displayTitle)
                    .foregroundStyle(palette.primaryTextColor)
                    .lineLimit(1)
                if subscription.paused {
                    Text("已暂停").font(.caption2).foregroundStyle(palette.tertiaryTextColor)
                }
            }
            Spacer(minLength: 4)
            UnreadCount(count: subscription.unreadCount)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Trailing unread count; hidden when zero to keep the sidebar quiet.
package struct UnreadCount: View {
    @Environment(\.readerTheme) private var theme
    private let count: Int

    package init(count: Int) { self.count = count }

    package var body: some View {
        if count > 0 {
            Text(count, format: .number)
                .font(.caption.monospacedDigit())
                .foregroundStyle(theme.palette.secondaryTextColor)
                .accessibilityLabel("\(count) 篇未读")
        }
    }
}
