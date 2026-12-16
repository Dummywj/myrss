import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit

struct MobileArticleSearch: ViewModifier {
    let model: ArticleSearchModel
    let library: LibraryModel
    let scope: ArticleScope
    let selectedID: String?
    let readerIsPushed: Bool
    let pushesReader: Bool
    let active: Bool
    let select: (String) -> Void

    @State private var presented = false
    @State private var showingResults = false
    @State private var openingReader = false
    @State private var editor = MobileSearchEditor()

    func body(content: Content) -> some View {
        ZStack {
            content
                .opacity(showingResults ? 0 : 1)
                .allowsHitTesting(!showingResults)
                .accessibilityHidden(showingResults)
            if showingResults {
                ArticleSearchResults(model: model, library: library, selectedID: selectedID,
                                     select: openArticle, rerun: rerun)
            }
        }
        .background {
            MobileSearchEditorAnchor(editor: editor)
                .frame(width: 0, height: 0)
        }
        .searchable(text: text, isPresented: $presented, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: MobileSearchEditor.prompt)
        .onSubmit(of: .search) {
            model.submit()
            editor.dismissKeyboard()
        }
        .onAppear { editor.observeComposition { model.updateQuery(model.query, inputReady: committed) } }
        .onDisappear { editor.stopObservingComposition() }
        .onChange(of: presented) { _, isPresented in
            guard active else { return }
            if isPresented {
                beginIfNeeded()
            } else if showingResults && !openingReader {
                showingResults = false
                model.end()
            }
        }
        .onChange(of: active) { _, isActive in
            if !isActive, showingResults, !openingReader {
                showingResults = false
                model.end()
            }
        }
        .onChange(of: readerIsPushed) { _, pushed in
            if !pushed {
                if openingReader {
                    openingReader = false
                    presented = true
                } else if !presented && showingResults {
                    showingResults = false
                    model.end()
                }
            }
        }
        .onChange(of: model.articles.client.requests.isAuthorized) { _, authorized in
            if !authorized, showingResults {
                presented = false
                openingReader = false
                showingResults = false
                model.end()
            }
        }
        .background {
            if UIDevice.current.userInterfaceIdiom == .pad {
                Button("搜索文章") {
                    beginIfNeeded()
                    presented = true
                }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
    }

    private var text: Binding<String> {
        Binding(get: { showingResults ? model.query : "" }, set: { value in
            guard active, presented || showingResults, !openingReader else { return }
            beginIfNeeded()
            model.updateQuery(value, inputReady: committed)
        })
    }

    private func beginIfNeeded() {
        guard active, !showingResults else { return }
        model.begin(currentScope: scope)
        showingResults = true
    }

    private func committed() -> Bool { editor.hasUnmarkedText }

    private func rerun(_ query: String) {
        if !presented { presented = true }
        model.rerun(query)
        editor.dismissKeyboard()
    }

    private func openArticle(_ id: String) {
        openingReader = pushesReader
        editor.dismissKeyboard()
        select(id)
    }


}

/// SwiftUI owns the search controller and field delegate. Inspect its actual
/// UITextInput without replacing either, including at the debounce deadline.
@MainActor
final class MobileSearchEditor {
    static let prompt = "搜索文章"
    weak var anchor: UIViewController?
    weak var retainedField: UISearchTextField?
    private var compositionObserver: NSObjectProtocol?
    private var compositionCommitted: (() -> Void)?

    var hasUnmarkedText: Bool {
        guard let field, field.isFirstResponder, field.attributedPlaceholder?.string == Self.prompt else { return true }
        return field.markedTextRange == nil
    }

    func observeComposition(_ committed: @escaping () -> Void) {
        compositionCommitted = committed
        guard compositionObserver == nil else { return }
        compositionObserver = NotificationCenter.default.addObserver(
            forName: UITextField.textDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.field?.isFirstResponder == true, self.hasUnmarkedText else { return }
                self.compositionCommitted?()
            }
        }
    }

    func stopObservingComposition() {
        if let compositionObserver { NotificationCenter.default.removeObserver(compositionObserver) }
        compositionObserver = nil
        compositionCommitted = nil
    }

    func dismissKeyboard() {
        field?.resignFirstResponder()
    }

    var field: UISearchTextField? {
        guard let anchor, let window = anchor.viewIfLoaded?.window else { return nil }
        if let retainedField, retainedField.window === window, !retainedField.isHidden,
           retainedField.attributedPlaceholder?.string == Self.prompt {
            return retainedField
        }
        let visibleController = anchor.navigationController?.topViewController
        var controller: UIViewController? = anchor
        while let current = controller {
            if let field = current.navigationItem.searchController?.searchBar.searchTextField,
               field.window === window, field.attributedPlaceholder?.string == Self.prompt {
                retainedField = field
                return field
            }
            if current === anchor.navigationController { break }
            controller = current.parent
        }
        if let field = visibleController?.navigationItem.searchController?.searchBar.searchTextField,
           field.window === window, field.attributedPlaceholder?.string == Self.prompt {
            retainedField = field
            return field
        }
        // Search placement can move the field to the navigation toolbar.
        guard let field = Self.searchField(in: window, prompt: Self.prompt) else { return nil }
        retainedField = field
        return field
    }

    static func focusedSearchField(in view: UIView) -> UISearchTextField? {
        guard let field = searchField(in: view, prompt: Self.prompt), field.isFirstResponder else { return nil }
        return field
    }

    static func searchField(in view: UIView, prompt: String) -> UISearchTextField? {
        if let field = view as? UISearchTextField, field.attributedPlaceholder?.string == prompt { return field }
        for subview in view.subviews {
            if let field = searchField(in: subview, prompt: prompt) { return field }
        }
        return nil
    }


}

private struct MobileSearchEditorAnchor: UIViewControllerRepresentable {
    let editor: MobileSearchEditor

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        editor.anchor = controller
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        editor.anchor = controller
    }
}
