import AppKit
import MyRSSKit
import SwiftUI

struct MacArticleSearchField: NSViewRepresentable {
    let model: ArticleSearchModel
    let focusRequest: Int
    let close: () -> Void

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
        field.close = close
        if !field.hasMarkedText, field.inputText != model.query {
            field.stringValue = model.query
            (field.currentEditor() as? NSTextView)?.string = model.query
        }
        field.requestFocus(focusRequest)
    }

    final class Field: NSSearchField, NSSearchFieldDelegate {
        weak var model: ArticleSearchModel?
        var close: (() -> Void)?
        private var focusRequest: Int?
        private var monitor: Any?

        var hasMarkedText: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }
        private var editor: NSTextView? { currentEditor() as? NSTextView }
        var inputText: String { editor?.string ?? stringValue }

        func controlTextDidChange(_ notification: Notification) {
            updateQuery()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)), !hasMarkedText else { return false }
            submit()
            return true
        }

        @objc func submit() {
            guard !hasMarkedText else { return }
            updateQuery()
            model?.submit()
        }

        private func updateQuery() {
            guard let model else { return }
            if inputText.isEmpty, !model.query.isEmpty, !hasMarkedText {
                close?()
            } else {
                model.updateQuery(inputText) { [weak self] in
                    guard let self else { return false }
                    return !self.hasMarkedText && self.inputText == self.model?.query
                }
            }
        }

        func requestFocus(_ request: Int) {
            guard window != nil, request != focusRequest else { return }
            focusRequest = request
            DispatchQueue.main.async { [weak self] in
                guard let self, self.focusRequest == request else { return }
                self.window?.makeFirstResponder(self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      !self.hasMarkedText else { return event }
                self.close?()
                return nil
            }
        }
    }
}
