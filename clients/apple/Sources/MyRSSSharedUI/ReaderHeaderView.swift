import MyRSSKit
import SwiftUI

/// Title, meta line and action row of the reader, laid out in the reading column. Native, so it is never
/// re-laid-out when the article body loads into the web view below it.
package struct ReaderHeaderView: View {
    package struct Action {
        package init(title: String, symbol: String, isEnabled: Bool = true) {
            self.title = title
            self.symbol = symbol
            self.isEnabled = isEnabled
        }
        package let title: String
        package let symbol: String
        package var isEnabled = true

        package var opacity: Double { isEnabled ? 1 : 0.4 }
    }

    package struct Model: Equatable {
        package init(title: String, meta: String, badge: String? = nil, isRead: Bool, isStarred: Bool,
                     canOpen: Bool, translationLabel: String? = nil) {
            self.title = title
            self.meta = meta
            self.badge = badge
            self.isRead = isRead
            self.isStarred = isStarred
            self.canOpen = canOpen
            self.translationLabel = translationLabel
        }
        package var title: String
        package var meta: String
        package var badge: String?
        package var isRead: Bool
        package var isStarred: Bool
        package var canOpen: Bool
        /// "查看原文" / "查看译文", nil when the article has no distinct translation.
        package var translationLabel: String?

        package var readAction: Action {
            Action(title: isRead ? "标记未读" : "标记已读", symbol: isRead ? "envelope" : "envelope.open")
        }

        package var starAction: Action {
            Action(title: isStarred ? "取消收藏" : "收藏", symbol: isStarred ? "star.fill" : "star")
        }

        package var openAction: Action {
            Action(title: "打开原文", symbol: "arrow.up.right.square", isEnabled: canOpen)
        }
    }

    package let model: Model
    package let layout: ReaderLayout
    package let titleSize: Double
    private let translationModel: String?
    package var onRead: () -> Void = {}
    package var onStar: () -> Void = {}
    package var onOpen: () -> Void = {}
    package var onTranslate: () -> Void = {}

    package init(model: Model, layout: ReaderLayout, titleSize: Double, translationModel: String? = nil,
                 onRead: @escaping () -> Void = {}, onStar: @escaping () -> Void = {},
                 onOpen: @escaping () -> Void = {}, onTranslate: @escaping () -> Void = {}) {
        self.model = model
        self.layout = layout
        self.titleSize = titleSize
        self.translationModel = translationModel
        self.onRead = onRead
        self.onStar = onStar
        self.onOpen = onOpen
        self.onTranslate = onTranslate
    }

    package var body: some View {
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
                byline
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

    @ViewBuilder private var byline: some View {
        if let translationModel {
            let text = model.meta.isEmpty ? translationModel : "\(model.meta) · \(translationModel)"
            Text(verbatim: text).lineLimit(1).truncationMode(.middle)
        } else {
            Text(model.meta).lineLimit(2)
        }
    }

    @ViewBuilder private var buttons: some View {
        button(model.readAction, perform: onRead)
        button(model.starAction, perform: onStar)
        button(model.openAction, perform: onOpen)
            .accessibilityIdentifier("readerHeaderOpenSource")
        if let label = model.translationLabel {
            Button(action: onTranslate) { Text(label).readerHeaderActionHitRegion() }
                .accessibilityHint("切换当前文章的正文语言")
        }
    }

    private func button(_ action: Action, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(action.title, systemImage: action.symbol).readerHeaderActionHitRegion()
        }
        .disabled(!action.isEnabled)
        .opacity(action.opacity)
    }
}

package struct ReaderHeaderActionFrames: PreferenceKey {
    package static let coordinateSpace = "readerHeader"
    package static let defaultValue: [CGRect] = []

    package static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value += nextValue()
    }
}

extension View {
    @ViewBuilder func readerHeaderActionHitRegion() -> some View {
        #if os(iOS)
        contentShape(Rectangle())
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: ReaderHeaderActionFrames.self,
                                           value: [geometry.frame(in: .named(ReaderHeaderActionFrames.coordinateSpace))])
                }
                .allowsHitTesting(false)
            }
        #else
        contentShape(Rectangle())
        #endif
    }
}
