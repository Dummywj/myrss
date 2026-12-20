import AppKit
import SwiftUI

/// Publish to the scene so the Edit menu can reach the reader from any responder in the window.
struct ReaderFindActions {
    let resize: (Int) -> Void
    let open: () -> Void
    let next: (() -> Void)?
    let previous: (() -> Void)?
}

extension FocusedValues {
    @Entry var readerFindActions: ReaderFindActions?
}

public struct ReaderFindCommands: Commands {
    @FocusedValue(\.readerFindActions) private var actions

    public init() {}

    private func resize(_ step: Int) {
        guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable != true else { return }
        actions?.resize(step)
    }

    public var body: some Commands {
        CommandGroup(after: .toolbar) {
            Group {
                Button("放大文章字号") { resize(1) }.keyboardShortcut("=")
                Button("放大文章字号") { resize(1) }.keyboardShortcut("+").hidden()
                Button("缩小文章字号") { resize(-1) }.keyboardShortcut("-")
                Button("重置文章字号") { resize(0) }.keyboardShortcut("0")
            }
            .disabled(actions == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button("在文章中查找…") { actions?.open() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(actions == nil)
            Button("查找下一个") { actions?.next?() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(actions?.next == nil)
            Button("查找上一个") { actions?.previous?() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(actions?.previous == nil)
        }
    }
}

/// AppKit's field editor owns Return and marked text. Handle newline commands after IME processing.
struct MacReaderFindField: NSViewRepresentable {
    @Binding var query: String
    let focusRequest: Int
    let move: (Int) -> Void
    let close: () -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "在文章中查找"
        field.setAccessibilityLabel("在文章中查找")
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != query { field.stringValue = query }
        field.move = move
        field.close = close
        field.requestFocus(focusRequest)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        field.stopMonitoring()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MacReaderFindField

        init(parent: MacReaderFindField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.query = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.move(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
            return true
        }
    }

    final class Field: NSTextField {
        var move: ((Int) -> Void)?
        var close: (() -> Void)?
        private var monitor: Any?
        private var focusRequest: Int?
        private var appliedFocus: Int?

        func requestFocus(_ request: Int) {
            guard request != focusRequest else { return }
            focusRequest = request
            focusIfRequested()
        }

        private func focusIfRequested() {
            guard window != nil, let request = focusRequest, request != appliedFocus else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.focusRequest == request, self.appliedFocus != request else { return }
                self.appliedFocus = request
                if window.makeFirstResponder(self) { self.selectText(nil) }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            focusIfRequested()
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.handleShortcut(event) else { return event }
                return nil
            }
        }

        func handleShortcut(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers.isEmpty, event.keyCode == 53,
               !((window.firstResponder as? NSTextView)?.delegate is MacArticleSearchField.Field),
               (currentEditor() as? NSTextView)?.hasMarkedText() != true, let close {
                close()
                return true
            }
            // The field editor and WebKit can handle the system's Find Next key equivalent
            // before SwiftUI dispatches the Edit menu action.
            if modifiers == .command || modifiers == [.command, .shift] {
                if event.charactersIgnoringModifiers?.lowercased() == "g", let move {
                    move(modifiers.contains(.shift) ? -1 : 1)
                    return true
                }
            }
            return false
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
