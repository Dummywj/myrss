import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ReaderFindBar: View {
    static let height: CGFloat = 38
    #if os(macOS)
    static let topPadding: CGFloat = 12
    #else
    static let topPadding: CGFloat = 8
    #endif

    @Binding var query: String
    let result: ReaderFindResult?
    let focusRequest: Int
    let move: (Int) -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @FocusState private var focused: Bool
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 4) {
            #if os(macOS)
            MacReaderFindField(query: $query, focusRequest: focusRequest, move: move, close: close)
                .frame(maxWidth: .infinity)
            #else
            TextField("在文章中查找", text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { move(1) }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    move(-1)
                    return .handled
                }
                .onKeyPress(.escape) { close(); return .handled }
                .onChange(of: focusRequest, initial: true) { _, _ in focused = true }
            #endif
            if !query.isEmpty {
                icon("在文章中查找", image: "xmark.circle.fill") { query = "" }
                    .accessibilityIdentifier("readerFindClear")
                if let result {
                    Group {
                        if result.total > 0 {
                            Text("第 \(result.current)/\(result.total) 处")
                        } else {
                            Text("无匹配")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                }
            }
            icon("上一处", image: "chevron.up") { move(-1) }.disabled(result?.total ?? 0 == 0)
            icon("下一处", image: "chevron.down") { move(1) }.disabled(result?.total ?? 0 == 0)
            icon("关闭查找", image: "xmark", action: close)
        }
        .font(.subheadline)
        .padding(.horizontal, 10)
        .frame(maxWidth: 328)
        .frame(height: Self.height)
        .background {
            shape.fill(colorScheme == .dark ? Color(hex: "#2b2c31") : .white)
                .shadow(color: .black.opacity(0.12), radius: 10, x: 0, y: 4)
        }
        .overlay { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        .contentShape(shape)
    }

    private func icon(_ label: String, image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
    }
}

#if os(macOS)
/// Publish to the scene so the Edit menu can reach the reader from any responder in the window.
struct ReaderFindActions {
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

    public var body: some Commands {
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
#endif
