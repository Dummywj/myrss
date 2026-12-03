import AppKit
import SwiftUI

struct MacChatDraftKeys: ViewModifier {
    let canSend: Bool
    let send: () -> Void
    @State private var draftEditorAnchor = NSView()

    func body(content: Content) -> some View {
        content
            .background(DraftEditorAnchor(view: draftEditorAnchor)
                .frame(width: 0, height: 0).accessibilityHidden(true))
            .onKeyPress(.return, phases: .down) { press in
                if press.modifiers.contains(.shift) {
                    // Use the window's field editor to preserve the caret and selection.
                    guard let editor = draftEditorAnchor.window?.firstResponder as? NSTextView else { return .ignored }
                    editor.insertNewlineIgnoringFieldEditor(nil)
                    return .handled
                }
                if canSend { send() }
                return .handled
            }
    }
}

/// Finds the field editor's owning window without replacing the SwiftUI TextField or its delegate.
private struct DraftEditorAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
