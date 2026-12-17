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
        field.action = #selector(Field.submit)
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
                model?.end()
                stringValue = ""
                textView.string = ""
                window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }

        @objc func submit() {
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
            focusRequest = request
            focusIfRequested()
        }

        private func focusIfRequested() {
            guard window != nil, focusRequest != handledFocusRequest else { return }
            let request = focusRequest
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window,
                      self.focusRequest == request, self.handledFocusRequest != request else { return }
                if window.makeFirstResponder(self) { self.handledFocusRequest = request }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
            shortcutMonitor = nil
            guard window != nil else { return }
            focusIfRequested()
            // The native first responder can consume these before the SwiftUI menu action.
            shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleShortcut(event) == true ? nil : event
            }
        }

        func handleShortcut(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
            case ("k", .command), ("f", [.command, .shift]):
                return editor != nil || window.makeFirstResponder(self)
            default:
                return false
            }
        }
    }
}
