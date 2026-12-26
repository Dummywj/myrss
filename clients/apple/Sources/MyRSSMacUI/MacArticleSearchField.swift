import AppKit
import MyRSSKit
import MyRSSSharedUI
import SwiftUI

struct MacArticleSearchField: NSViewRepresentable {
    @Environment(\.readerTheme) private var theme
    let model: ArticleSearchModel
    let focusRequest: Int
    let close: () -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "搜索文章"
        field.setAccessibilityLabel("搜索文章")
        field.delegate = field
        field.target = field
        field.action = #selector(Field.performSearchAction)
        field.sendsWholeSearchString = true
        field.textColor = NSColor.myrssHex(theme.palette.primaryText)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.model = model
        field.close = close
        let textColor = NSColor.myrssHex(theme.palette.primaryText)
        if field.textColor != textColor { field.textColor = textColor }
        if !field.hasMarkedText, field.inputText != model.query {
            field.stringValue = model.query
            (field.currentEditor() as? NSTextView)?.string = model.query
        }
        field.requestFocus(focusRequest)
    }

    static func dismantleNSView(_ field: Field, coordinator: Void) {
        field.stopMonitoringShortcuts()
        field.model = nil
        field.close = nil
        if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
    }

    final class Field: NSSearchField, NSSearchFieldDelegate {
        weak var model: ArticleSearchModel?
        var close: (() -> Void)?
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
                guard let close else { return false }
                close()
                return true
            default:
                return false
            }
        }

        @objc func performSearchAction() {
            // With sendsWholeSearchString, the native clear button sends an empty action.
            if stringValue.isEmpty {
                model?.end()
                editor?.string = ""
                _ = focusEditor()
            } else {
                submit()
            }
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
            guard let window, event.window === window, let close else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard modifiers.isEmpty, event.keyCode == 53, !hasMarkedText else { return false }
            if let editor, window.firstResponder === editor {
                close()
                return true
            }
            // An open reader Find bar owns Escape when article search is unfocused.
            guard !(window.firstResponder is NSTextView),
                  let content = window.contentView, !hasReaderFind(in: content) else { return false }
            close()
            return true
        }

        private func hasReaderFind(in view: NSView) -> Bool {
            if view is MacReaderFindField.Field { return !view.isHiddenOrHasHiddenAncestor }
            return view.subviews.contains(where: hasReaderFind(in:))
        }
    }
}

/// Keep the key equivalents available before the search field mounts and when a native responder has focus.
struct MacArticleSearchShortcuts: NSViewRepresentable {
    let focus: () -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.focus = focus }
    static func dismantleNSView(_ view: Monitor, coordinator: Void) { view.stopMonitoring() }

    final class Monitor: NSView {
        var focus: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      window.attachedSheet == nil, let focus = self.focus else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
                case ("k", .command), ("f", [.command, .shift]):
                    focus()
                    return nil
                default:
                    return event
                }
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
