import MyRSSKit
import SwiftUI

extension EnvironmentValues {
    @Entry package var readerTheme: ReaderTheme = .original
    @Entry package var readerFontSize: Double = 17
}

extension View {
    package func appTheme(_ theme: ReaderTheme, preferredColorScheme: ColorScheme?) -> some View {
        let palette = theme.palette
        return environment(\.readerTheme, theme)
            .tint(palette.accentColor)
            .foregroundStyle(palette.primaryTextColor)
            .preferredColorScheme(preferredColorScheme)
    }

    @ViewBuilder package func themedToolbarBackground(_ color: Color) -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            toolbarBackground(color, for: .windowToolbar)
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        } else {
            toolbarBackground(color, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
        }
        #else
        if #available(iOS 26.0, *) {
            // Forcing a custom background visible at the scroll edge can suppress
            // the native large title in Liquid Glass. Let SwiftUI manage visibility.
            toolbarBackground(color, for: .navigationBar)
        } else if #available(iOS 18.0, *) {
            toolbarBackground(color, for: .navigationBar)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        } else {
            toolbarBackground(color, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        }
        #endif
    }

    package func readerAppearance(_ theme: ReaderTheme, size: Double) -> some View {
        environment(\.readerTheme, theme)
            .environment(\.readerFontSize, size)
            .environment(\.colorScheme, theme.isDark ? .dark : .light)
            .tint(theme.palette.accentColor)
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
        let palette = current.palette
        VStack(spacing: 18) {
            HStack {
                sizeButton(-1)
                Spacer()
                Text(ReaderLayout.formattedFontSize(size))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(palette.primaryTextColor)
                if size != ReaderLayout.defaultFontSize {
                    Button("重置") { preferences.changeReaderSize(by: 0) }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(palette.secondaryTextColor)
                }
                Spacer()
                sizeButton(1)
            }
            ThemeDivider()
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
                        .overlay(shape.strokeBorder(Color(hex: theme.palette.separator), lineWidth: 1))
                        .overlay(shape.inset(by: -2).strokeBorder(selected ? palette.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            ThemeDivider()
            Toggle("跟随系统深色", isOn: Binding(
                get: { preferences.readerFollowsSystemAppearance },
                set: { preferences.followSystem($0, systemDark: systemDark) }
            ))
            .toggleStyle(.switch)
            .foregroundStyle(palette.primaryTextColor)
        }
        .padding(20)
        .frame(maxWidth: 380)
        .foregroundStyle(palette.primaryTextColor)
        .tint(palette.accentColor)
        .background(palette.cardSubtleBackgroundColor)
        .environment(\.readerTheme, current)
        .environment(\.colorScheme, palette.swiftUIColorScheme)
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
        .disabled(step < 0 ? preferences.readerFontSize <= ReaderLayout.minFontSize : preferences.readerFontSize >= ReaderLayout.maxFontSize)
    }
}
