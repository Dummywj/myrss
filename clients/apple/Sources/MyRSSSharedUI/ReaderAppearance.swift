import MyRSSKit
import SwiftUI

extension EnvironmentValues {
    @Entry package var readerTheme: ReaderTheme = .original
    @Entry package var readerFontSize: Double = 17
}

extension View {
    package func readerAppearance(_ theme: ReaderTheme, size: Double) -> some View {
        environment(\.readerTheme, theme)
            .environment(\.readerFontSize, size)
            .environment(\.colorScheme, theme.isDark ? .dark : .light)
            .foregroundStyle(Color(hex: theme.ink))
            .background(Color(hex: theme.background))
    }
}

package struct ReaderAppearanceControls: View {
    let preferences: ClientPreferences
    let systemDark: Bool

    package init(_ preferences: ClientPreferences, systemDark: Bool) {
        self.preferences = preferences
        self.systemDark = systemDark
    }

    package var body: some View {
        let size = preferences.readerFontSize
        let current = preferences.effectiveTheme(systemDark: systemDark)
        VStack(spacing: 18) {
            HStack {
                sizeButton(-1)
                Spacer()
                Text("\(Int(size)) pt").font(.headline.monospacedDigit())
                if size != 17 {
                    Button("重置") { preferences.changeReaderSize(by: 0) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                sizeButton(1)
            }
            Divider()
            HStack(spacing: 8) {
                ForEach(ReaderTheme.allCases, id: \.self) { theme in
                    let selected = current == theme
                    let shape = RoundedRectangle(cornerRadius: 11)
                    Button {
                        preferences.selectTheme(theme, systemDark: systemDark)
                    } label: {
                        VStack(spacing: 5) {
                            Text("Aa").font(.system(size: 23, weight: .medium, design: .serif))
                            Text(theme.name).font(.caption)
                        }
                        .foregroundStyle(Color(hex: theme.ink))
                        .frame(maxWidth: .infinity).frame(height: 74)
                        .background(Color(hex: theme.background), in: shape)
                        .overlay(shape.strokeBorder(.primary.opacity(0.12)))
                        .overlay(shape.inset(by: -2).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Divider()
            Toggle("跟随系统深色", isOn: Binding(
                get: { preferences.readerFollowsSystemAppearance },
                set: { preferences.followSystem($0, systemDark: systemDark) }
            )).toggleStyle(.switch)
        }
        .padding(20)
        .frame(maxWidth: 380)
    }

    private func sizeButton(_ step: Int) -> some View {
        Button { preferences.changeReaderSize(by: step) } label: {
            HStack(spacing: 3) {
                Text("A").font(.system(size: step < 0 ? 16 : 22, weight: .medium))
                Image(systemName: step < 0 ? "minus" : "plus").font(.caption.bold())
            }.frame(width: 54, height: 32)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(step < 0 ? "缩小字号" : "放大字号")
        .disabled(step < 0 ? preferences.readerFontSize <= 14 : preferences.readerFontSize >= 26)
    }
}
