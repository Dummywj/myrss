import AppKit
import MyRSSKit
import SwiftUI

struct MacArticleSearchField: NSViewRepresentable {
    let model: ArticleSearchModel
    let focusRequest: Int

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "搜索文章"
        field.setAccessibilityLabel("搜索文章")
        field.delegate = field
        field.target = field
        field.action = #selector(Field.performSearchAction)
        field.sendsWholeSearchString = true
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.model = model
        if !field.hasMarkedText, field.inputText != model.query {
            field.stringValue = model.query
            (field.currentEditor() as? NSTextView)?.string = model.query
        }
        field.requestFocus(focusRequest)
    }

    static func dismantleNSView(_ field: Field, coordinator: Void) {
        field.stopMonitoringShortcuts()
    }

    final class Field: NSSearchField, NSSearchFieldDelegate {
        weak var model: ArticleSearchModel?
        private var focusRequest = 0
        private var handledFocusRequest = 0
        private var shortcutMonitor: Any?

        var hasMarkedText: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }
        private var editor: NSTextView? { currentEditor() as? NSTextView }
        var inputText: String { editor?.string ?? stringValue }

        func controlTextDidChange(_ notification: Notification) {
            updateQuery()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !hasMarkedText else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                submit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                cancelSearch()
                return true
            default:
                return false
            }
        }

        @objc func performSearchAction() {
            // With sendsWholeSearchString, the native clear button sends an empty action.
            if stringValue.isEmpty { cancelSearch() } else { submit() }
        }

        private func cancelSearch() {
            guard !hasMarkedText else { return }
            model?.end()
            editor?.string = ""
            stringValue = ""
            if editor != nil { window?.makeFirstResponder(nil) }
        }

        private func submit() {
            guard !hasMarkedText else { return }
            updateQuery()
            if model?.trimmedQuery.isEmpty == false { model?.submit() }
        }

        private func updateQuery() {
            model?.updateQuery(inputText) { [weak self] in
                self?.hasMarkedText == false
            }
        }

        func requestFocus(_ request: Int) {
            guard request != focusRequest else { return }
            focusRequest = request
            focusIfRequested()
        }

        private func focusIfRequested() {
            guard window != nil, focusRequest != handledFocusRequest else { return }
            let request = focusRequest
            DispatchQueue.main.async { [weak self] in
                guard let self, self.focusRequest == request, self.handledFocusRequest != request else { return }
                if self.focusEditor() { self.handledFocusRequest = request }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoringShortcuts()
            guard window != nil else { return }
            focusIfRequested()
            // The native first responder can consume these before the SwiftUI menu action.
            shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleShortcut(event) == true ? nil : event
            }
        }

        func stopMonitoringShortcuts() {
            if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
            shortcutMonitor = nil
        }

        private func focusEditor() -> Bool {
            guard !isHiddenOrHasHiddenAncestor else { return false }
            if editor != nil { return true }
            guard window?.makeFirstResponder(self) == true else { return false }
            return editor != nil
        }

        private func handleShortcut(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            // A toolbar field editor can route Escape through the window before
            // sending cancelOperation to the control's delegate.
            if modifiers.isEmpty, event.keyCode == 53,
               let editor, window.firstResponder === editor, !editor.hasMarkedText() {
                cancelSearch()
                return true
            }
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("k", .command), ("f", [.command, .shift]):
                return focusEditor()
            default:
                return false
            }
        }
    }
}
