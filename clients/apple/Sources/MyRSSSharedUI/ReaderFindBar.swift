import MyRSSKit
import SwiftUI

package enum ReaderFindBarLayout {
    package static let height: CGFloat = 38
}

package struct ReaderFindBar<Field: View>: View {
    @Binding var query: String
    let result: ReaderFindResult?
    let move: (Int) -> Void
    let close: () -> Void
    @ViewBuilder let field: () -> Field
    @Environment(\.readerTheme) private var theme

    package init(query: Binding<String>, result: ReaderFindResult?, move: @escaping (Int) -> Void,
                 close: @escaping () -> Void, @ViewBuilder field: @escaping () -> Field) {
        _query = query
        self.result = result
        self.move = move
        self.close = close
        self.field = field
    }

    package var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let palette = theme.palette
        HStack(spacing: 4) {
            field()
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
                    .foregroundStyle(palette.secondaryTextColor)
                    .fixedSize()
                }
            }
            icon("上一处", image: "chevron.up") { move(-1) }.disabled(result?.total ?? 0 == 0)
            icon("下一处", image: "chevron.down") { move(1) }.disabled(result?.total ?? 0 == 0)
            icon("关闭查找", image: "xmark", action: close)
        }
        .font(.subheadline)
        .foregroundStyle(palette.primaryTextColor)
        .padding(.horizontal, 10)
        .frame(maxWidth: 328)
        .frame(height: ReaderFindBarLayout.height)
        .background {
            shape.fill(palette.cardBackgroundColor)
                .shadow(color: .black.opacity(theme.isDark ? 0.32 : 0.12), radius: 10, x: 0, y: 4)
        }
        .overlay { shape.strokeBorder(palette.separatorColor, lineWidth: 1).allowsHitTesting(false) }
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
        .foregroundStyle(theme.palette.secondaryTextColor)
        .accessibilityLabel(label)
    }
}
