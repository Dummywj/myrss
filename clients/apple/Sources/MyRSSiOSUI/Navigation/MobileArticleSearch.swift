import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit

struct MobileArticleSearchRow: View {
    @Environment(\.readerTheme) private var theme
    let begin: () -> Void

    var body: some View {
        let palette = theme.palette
        Section {
            Button(action: begin) {
                Label(MobileSearchField.prompt, systemImage: "magnifyingglass")
                    .font(.body)
                    .foregroundStyle(palette.secondaryTextColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .background(palette.controlBackgroundColor, in: RoundedRectangle(cornerRadius: 10))
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("articleSearchTrigger")
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .listSectionSpacing(3)
        .listSectionSeparator(.hidden)
    }
}

struct MobileArticleSearch: ViewModifier {
    @Environment(\.readerTheme) private var theme
    let model: ArticleSearchModel
    let library: LibraryModel
    let selectedID: String?
    let editor: MobileSearchEditor?
    let offersShortcut: Bool
    let begin: () -> Void
    let end: () -> Void
    let select: (String) -> Void

    func body(content: Content) -> some View {
        let palette = theme.palette
        content
            .opacity(editor == nil ? 1 : 0)
            .allowsHitTesting(editor == nil)
            .accessibilityHidden(editor != nil)
            .overlay {
                if let editor {
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            MobileSearchInput(model: model, editor: editor)
                                .frame(minHeight: 44)
                            Button("取消", action: end)
                                .padding(.vertical, 10)
                                .fixedSize()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        ThemeDivider()
                        ArticleSearchResults(model: model, library: library, selectedID: selectedID) { id in
                            editor.dismissKeyboard()
                            select(id)
                        } rerun: { query in
                            editor.dismissKeyboard()
                            model.rerun(query)
                        }
                    }
                    .background(palette.listBackgroundColor)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .toolbar(editor == nil ? .automatic : .hidden, for: .navigationBar)
            .background {
                if offersShortcut {
                    Button(MobileSearchField.prompt, action: begin)
                        .keyboardShortcut("k", modifiers: .command)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
    }
}

@MainActor
final class MobileSearchEditor {
    weak var field: MobileSearchField?
    private var wantsFocus = true

    func requestFocus() {
        wantsFocus = true
        focusIfNeeded()
    }

    func focusIfNeeded() {
        guard wantsFocus, let field, field.window != nil else { return }
        if field.becomeFirstResponder() { wantsFocus = false }
    }

    func dismissKeyboard() {
        wantsFocus = false
        field?.resignFirstResponder()
    }
}

private struct MobileSearchInput: UIViewRepresentable {
    let model: ArticleSearchModel
    let editor: MobileSearchEditor

    func makeUIView(context: Context) -> MobileSearchField {
        let field = MobileSearchField(model: model, editor: editor)
        editor.field = field
        return field
    }

    func updateUIView(_ field: MobileSearchField, context: Context) {
        if field.markedTextRange == nil, field.text != model.query {
            field.text = model.query
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MobileSearchField, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: max(36, uiView.intrinsicContentSize.height))
    }
}

final class MobileSearchField: UISearchTextField, UITextFieldDelegate {
    static let prompt = "搜索文章"

    private let model: ArticleSearchModel
    private weak var editor: MobileSearchEditor?

    init(model: ArticleSearchModel, editor: MobileSearchEditor) {
        self.model = model
        self.editor = editor
        super.init(frame: .zero)
        placeholder = Self.prompt
        accessibilityLabel = Self.prompt
        accessibilityIdentifier = "articleSearchInput"
        clearButtonMode = .always
        returnKeyType = .search
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        delegate = self
        addTarget(self, action: #selector(queryChanged), for: .editingChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        Task { @MainActor [weak self] in self?.editor?.focusIfNeeded() }
    }

    override func unmarkText() {
        super.unmarkText()
        // Committing a candidate can keep the same text without sending editingChanged.
        queryChanged()
    }

    @objc private func queryChanged() {
        guard markedTextRange == nil else { return }
        model.updateQuery(text ?? "") { [weak self] in self?.markedTextRange == nil }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard markedTextRange == nil else { return false }
        queryChanged()
        model.submit()
        editor?.dismissKeyboard()
        return false
    }
}
