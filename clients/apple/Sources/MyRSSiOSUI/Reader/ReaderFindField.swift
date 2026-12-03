import SwiftUI

struct ReaderFindField: View {
    @Binding var query: String
    let focusRequest: Int
    let move: (Int) -> Void
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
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
    }
}
