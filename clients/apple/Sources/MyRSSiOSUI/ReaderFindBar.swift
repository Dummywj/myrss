#if canImport(UIKit)
import SwiftUI
import MyRSSSharedUI

struct ReaderFindBar: View {
    static let height: CGFloat = 38
    static let topPadding: CGFloat = 8

    @Binding var query: String
    let result: ReaderFindResult?
    let focusRequest: Int
    let move: (Int) -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 4) {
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

#endif
