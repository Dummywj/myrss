import MyRSSKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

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

    @Environment(\.readerTheme) private var theme
    package let model: Model
    package let layout: ReaderLayout
    package let titleSize: Double
    private let translationModel: String?
    package var onRead: () -> Void = {}
    package var onStar: () -> Void = {}
    package var onOpen: () -> Void = {}
    package var onTranslate: () -> Void = {}
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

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

    private var displayTitle: String { model.title.isEmpty ? "无标题" : model.title }

    private var displayByline: String {
        if let translationModel {
            return model.meta.isEmpty ? translationModel : "\(model.meta) · \(translationModel)"
        }
        return model.meta
    }

    package var body: some View {
        let palette = theme.palette
        VStack(alignment: .leading, spacing: 10) {
            #if os(macOS)
            Text(displayTitle)
                .font(.system(size: titleSize * 1.04, weight: .bold)).lineSpacing(3)
                .foregroundStyle(palette.primaryTextColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            #else
            SelectableHeaderText(
                text: displayTitle,
                font: .system(size: titleSize * 1.04, weight: .bold),
                lineSpacing: 3,
                lineLimit: 0,
                lineBreakMode: .byWordWrapping,
                colorHex: palette.primaryText,
                tintHex: palette.accent,
                isDark: palette.colorScheme == .dark,
                expandsHorizontally: true,
                dynamicTypeSize: dynamicTypeSize,
                accessibilityIdentifier: "readerHeaderTitle"
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
            HStack(spacing: 8) {
                byline
                    #if os(macOS)
                    .textSelection(.enabled)
                    #endif
                if let badge = model.badge { TypeBadge(text: badge).layoutPriority(1) }
            }
            .font(.footnote).foregroundStyle(palette.secondaryTextColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { buttons }
                VStack(alignment: .leading, spacing: 10) { buttons }
            }
            .buttonStyle(.plain).labelStyle(.titleAndIcon)
            .font(.caption).foregroundStyle(palette.secondaryTextColor)
        }
        .frame(width: layout.width, alignment: .leading)
        .padding(.leading, layout.leading)
        .padding(.top, 14).padding(.bottom, 26)
    }

    @ViewBuilder private var byline: some View {
        #if os(macOS)
        if translationModel != nil {
            Text(verbatim: displayByline).lineLimit(1).truncationMode(.middle)
        } else {
            Text(model.meta).lineLimit(2)
        }
        #else
        if !displayByline.isEmpty {
            let palette = theme.palette
            SelectableHeaderText(
                text: displayByline,
                font: .textStyle(.footnote),
                lineSpacing: 0,
                lineLimit: translationModel != nil ? 1 : 2,
                lineBreakMode: translationModel != nil ? .byTruncatingMiddle : .byTruncatingTail,
                colorHex: palette.secondaryText,
                tintHex: palette.accent,
                isDark: palette.colorScheme == .dark,
                expandsHorizontally: false,
                dynamicTypeSize: dynamicTypeSize,
                accessibilityIdentifier: "readerHeaderByline"
            )
        }
        #endif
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
        contentShape(Rectangle())
    }
}

#if os(iOS)
/// Read-only `UITextView` that supports native partial text selection and system edit actions
/// (Copy / Look Up / Translate / Share) while allowing vertical drags to scroll the enclosing reader.
package final class SelectableHeaderTextView: UITextView {
    struct Configuration: Equatable {
        enum FontSpec: Equatable {
            case system(size: CGFloat, weight: UIFont.Weight)
            case textStyle(UIFont.TextStyle)
        }

        let text: String
        let font: FontSpec
        let lineSpacing: CGFloat
        let lineLimit: Int
        let lineBreakMode: NSLineBreakMode
        let colorHex: String
        let tintHex: String
        let isDark: Bool
        let contentSizeCategory: UIContentSizeCategory
        let accessibilityIdentifier: String
    }

    private var appliedConfiguration: Configuration?

    init() {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false
        isSelectable = true
        // Keep the native selection recognizers in the hit-testing chain. The enclosing reader
        // installs its scroll pan recognizer on the container, so this must remain interactive.
        isUserInteractionEnabled = true
        isScrollEnabled = false
        backgroundColor = .clear
        isOpaque = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        dataDetectorTypes = []
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.reapplyForCurrentTraits()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ configuration: Configuration) {
        guard configuration != appliedConfiguration else { return }
        let textChanged = appliedConfiguration?.text != configuration.text
        appliedConfiguration = configuration

        if textChanged {
            selectedRange = NSRange(location: 0, length: 0)
            if isFirstResponder { resignFirstResponder() }
        }

        textContainer.maximumNumberOfLines = configuration.lineLimit
        textContainer.lineBreakMode = configuration.lineBreakMode

        let resolvedFont: UIFont = switch configuration.font {
        case .system(let size, let weight):
            UIFont.systemFont(ofSize: size, weight: weight)
        case .textStyle(let style):
            UIFont.preferredFont(forTextStyle: style, compatibleWith: traitCollection)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = configuration.lineSpacing
        paragraph.alignment = .natural
        // Setting tail truncation on NSParagraphStyle truncates at line 1 in TextKit;
        // keep word wrapping on the paragraph and let textContainer enforce multi-line limits.
        paragraph.lineBreakMode = configuration.lineLimit == 1 ? configuration.lineBreakMode : .byWordWrapping

        let resolvedColor = UIColor(Color(hex: configuration.colorHex))
        tintColor = UIColor(Color(hex: configuration.tintHex))
        overrideUserInterfaceStyle = configuration.isDark ? .dark : .light
        attributedText = NSAttributedString(string: configuration.text, attributes: [
            .font: resolvedFont,
            .foregroundColor: resolvedColor,
            .paragraphStyle: paragraph,
        ])
        accessibilityIdentifier = configuration.accessibilityIdentifier
        accessibilityLabel = configuration.text
        invalidateIntrinsicContentSize()
    }

    private func reapplyForCurrentTraits() {
        guard let current = appliedConfiguration else { return }
        let updated = Configuration(
            text: current.text,
            font: current.font,
            lineSpacing: current.lineSpacing,
            lineLimit: current.lineLimit,
            lineBreakMode: current.lineBreakMode,
            colorHex: current.colorHex,
            tintHex: current.tintHex,
            isDark: current.isDark,
            contentSizeCategory: traitCollection.preferredContentSizeCategory,
            accessibilityIdentifier: current.accessibilityIdentifier
        )
        apply(updated)
    }
}

private struct SelectableHeaderText: UIViewRepresentable {
    let text: String
    let font: SelectableHeaderTextView.Configuration.FontSpec
    let lineSpacing: CGFloat
    let lineLimit: Int
    let lineBreakMode: NSLineBreakMode
    let colorHex: String
    let tintHex: String
    let isDark: Bool
    let expandsHorizontally: Bool
    let dynamicTypeSize: DynamicTypeSize
    let accessibilityIdentifier: String

    func makeUIView(context: Context) -> SelectableHeaderTextView {
        let view = SelectableHeaderTextView()
        view.apply(configuration(for: view))
        return view
    }

    func updateUIView(_ uiView: SelectableHeaderTextView, context: Context) {
        uiView.apply(configuration(for: uiView))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableHeaderTextView, context: Context) -> CGSize? {
        uiView.apply(configuration(for: uiView))
        let maxHeight = CGFloat.greatestFiniteMagnitude
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            if expandsHorizontally {
                let fitting = uiView.sizeThatFits(CGSize(width: proposedWidth, height: maxHeight))
                return CGSize(width: proposedWidth, height: ceil(fitting.height))
            }
            let unbounded = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: maxHeight))
            let targetWidth = min(ceil(unbounded.width), proposedWidth)
            let fitting = uiView.sizeThatFits(CGSize(width: targetWidth, height: maxHeight))
            return CGSize(width: min(ceil(fitting.width), proposedWidth), height: ceil(fitting.height))
        }
        let unbounded = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: maxHeight))
        return CGSize(width: ceil(unbounded.width), height: ceil(unbounded.height))
    }

    private func configuration(for view: SelectableHeaderTextView) -> SelectableHeaderTextView.Configuration {
        let _ = dynamicTypeSize
        return .init(
            text: text,
            font: font,
            lineSpacing: lineSpacing,
            lineLimit: lineLimit,
            lineBreakMode: lineBreakMode,
            colorHex: colorHex,
            tintHex: tintHex,
            isDark: isDark,
            contentSizeCategory: view.traitCollection.preferredContentSizeCategory,
            accessibilityIdentifier: accessibilityIdentifier
        )
    }
}
#endif
