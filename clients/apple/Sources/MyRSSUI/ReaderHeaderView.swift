import MyRSSKit
import SwiftUI

/// Title, meta line and action row of the reader, laid out in the reading column. Native, so it is never
/// re-laid-out when the article body loads into the web view below it.
struct ReaderHeaderView: View {
    struct Model: Equatable {
        var title: String
        var meta: String
        var badge: String?
        var isRead: Bool
        var isStarred: Bool
        var canOpen: Bool
        /// "查看原文" / "查看译文", nil when the article has no distinct translation.
        var translationLabel: String?
    }

    let model: Model
    let layout: ReaderLayout
    let titleSize: Double
    var onRead: () -> Void = {}
    var onStar: () -> Void = {}
    var onOpen: () -> Void = {}
    var onTranslate: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.title.isEmpty ? "无标题" : model.title)
                .font(.system(size: titleSize * 1.04, weight: .bold)).lineSpacing(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                .textSelection(.enabled)
                #else
                .allowsHitTesting(false)
                #endif
            HStack(spacing: 8) {
                Text(model.meta).lineLimit(2)
                    #if os(macOS)
                    .textSelection(.enabled)
                    #endif
                if let badge = model.badge { TypeBadge(text: badge) }
            }
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .allowsHitTesting(false)
            #endif
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { buttons }
                VStack(alignment: .leading, spacing: 10) { buttons }
            }
            .buttonStyle(.plain).labelStyle(.titleAndIcon)
            .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: layout.width, alignment: .leading)
        .padding(.leading, layout.leading)
        .padding(.top, 14).padding(.bottom, 26)
    }

    @ViewBuilder private var buttons: some View {
        Button(action: onRead) {
            Label(model.isRead ? "标记未读" : "标记已读", systemImage: model.isRead ? "envelope" : "envelope.open")
                .readerHeaderActionHitRegion()
        }
        Button(action: onStar) {
            Label(model.isStarred ? "取消收藏" : "收藏", systemImage: model.isStarred ? "star.fill" : "star")
                .readerHeaderActionHitRegion()
        }
        Button(action: onOpen) {
            Label("打开原文", systemImage: "arrow.up.right.square").readerHeaderActionHitRegion()
        }
        .disabled(!model.canOpen)
        .opacity(model.canOpen ? 1 : 0.4)
        if let label = model.translationLabel {
            Button(action: onTranslate) { Text(label).readerHeaderActionHitRegion() }
                .accessibilityHint("切换当前文章的正文语言")
        }
    }
}
