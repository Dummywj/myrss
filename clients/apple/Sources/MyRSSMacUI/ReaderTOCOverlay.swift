import AppKit
import MyRSSKit
import MyRSSSharedUI
import SwiftUI

/// Holds extracted top-level TOC items and the current active section index.
/// Only mutates `activeIndex` when crossing section boundaries, so scrolling stays zero-re-render.
@MainActor @Observable
final class ReaderTOCState {
    private(set) var items: [ReaderTOCItem] = []
    private(set) var activeIndex: Int?

    var isVisible: Bool { items.count >= ReaderTOC.minimumCount }

    func update(items: [ReaderTOCItem], scrollOffset: Double, maxScrollOffset: Double?) {
        if self.items != items { self.items = items }
        updateScroll(offset: scrollOffset, maxOffset: maxScrollOffset)
    }

    func updateScroll(offset: Double, maxOffset: Double?) {
        let next = ReaderTOC.activeIndex(items: items, scrollOffset: offset, maxScrollOffset: maxOffset)
        if activeIndex != next { activeIndex = next }
    }

    func reset() {
        if !items.isEmpty { items = [] }
        if activeIndex != nil { activeIndex = nil }
    }
}

/// Tracks expanded TOC card bounds so `ReaderHeaderWheelBridge` never steals wheel events over the TOC.
@MainActor
enum ReaderTOCWheelGuard {
    private struct WeakView { weak var view: NSView? }
    private static var views: [ObjectIdentifier: WeakView] = [:]

    static func register(_ view: NSView) {
        prune()
        views[ObjectIdentifier(view)] = WeakView(view: view)
    }

    static func unregister(_ view: NSView) {
        views.removeValue(forKey: ObjectIdentifier(view))
    }

    static func contains(windowPoint: NSPoint, in window: NSWindow) -> Bool {
        prune()
        for entry in views.values {
            guard let view = entry.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
            let local = view.convert(windowPoint, from: nil)
            if view.bounds.intersection(view.visibleRect).contains(local) { return true }
        }
        return false
    }

    private static func prune() {
        views = views.filter { $0.value.view != nil }
    }
}

/// Captures stray wheel events on non-scrolling parts of the expanded TOC card so they never leak to WebKit.
private struct ReaderTOCWheelCapture: NSViewRepresentable {
    func makeNSView(context: Context) -> CaptureView { CaptureView() }
    func updateNSView(_ nsView: CaptureView, context: Context) {}

    static func dismantleNSView(_ nsView: CaptureView, coordinator: ()) {
        ReaderTOCWheelGuard.unregister(nsView)
    }

    final class CaptureView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                ReaderTOCWheelGuard.register(self)
            } else {
                ReaderTOCWheelGuard.unregister(self)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            // Absorb wheel events on the card background/header so the underlying reader never scrolls.
        }
    }
}

/// Top-left macOS reader TOC: compact edge tick bar at rest, expanding on hover into a frosted card.
struct ReaderTOCOverlay: View {
    static let cardWidth: CGFloat = 260
    static let leadingPadding: CGFloat = 8
    static let collapseDelayMilliseconds = 150

    let state: ReaderTOCState
    let topPadding: CGFloat
    let availableHeight: CGFloat
    let onSelect: (ReaderTOCItem) -> Void

    @Environment(\.readerTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isExpanded = false
    @State private var isHovering = false
    @State private var hoveredIndex: Int?
    @State private var collapseTask: Task<Void, Never>?
    @State private var listContentHeight: CGFloat = 0

    private var expandAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.16)
    }

    private var maxCardHeight: CGFloat {
        let fallback: CGFloat = 460
        let raw = availableHeight > 0 ? availableHeight - topPadding - 24 : fallback
        return max(160, min(560, raw))
    }

    var body: some View {
        if state.isVisible {
            ZStack(alignment: .topLeading) {
                if isExpanded {
                    expandedCard
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
                } else {
                    collapsedRail
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .onHover { handleHover($0) }
            .padding(.leading, Self.leadingPadding)
            .padding(.top, topPadding)
            .onChange(of: state.isVisible) { _, visible in
                if !visible { collapseImmediately() }
            }
            .onChange(of: state.items) {
                listContentHeight = 0
            }
            .onDisappear { collapseImmediately() }
        }
    }

    private var collapsedRail: some View {
        let palette = theme.palette
        let items = ReaderTOC.railItems(from: state.items, activeIndex: state.activeIndex)
        let spacing = tickSpacing(for: items.count)
        let inactiveColor = palette.tertiaryTextColor.opacity(theme.isDark ? 0.62 : 0.52)

        return VStack(alignment: .leading, spacing: spacing) {
            ForEach(items) { item in
                let isActive = item.index == state.activeIndex
                Capsule(style: .continuous)
                    .fill(isActive ? palette.accentColor : inactiveColor)
                    .frame(width: isActive ? 14 : 8, height: 2)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isActive)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .frame(minWidth: 16, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("目录")
        .accessibilityValue("共 \(state.items.count) 节")
    }

    private var expandedCard: some View {
        let palette = theme.palette
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let maxListHeight = max(120, maxCardHeight - 36)
        let listHeight = listContentHeight > 0 ? min(listContentHeight, maxListHeight) : min(CGFloat(state.items.count) * 32 + 12, maxListHeight)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("目录")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.tertiaryTextColor)
                Spacer(minLength: 0)
                Text("\(state.items.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.tertiaryTextColor.opacity(0.85))
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            ThemeDivider(opacity: 0.7)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: listContentHeight > maxListHeight) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(state.items) { item in
                            tocRow(item, palette: palette)
                                .id(item.index)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height.isFinite, height > 0, abs(height - listContentHeight) >= 0.5 {
                            listContentHeight = height
                        }
                    }
                }
                .frame(height: listHeight)
                .onAppear {
                    if let active = state.activeIndex {
                        proxy.scrollTo(active, anchor: .center)
                    }
                }
                .onChange(of: state.activeIndex) { _, active in
                    guard let active else { return }
                    if reduceMotion {
                        proxy.scrollTo(active, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            proxy.scrollTo(active, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: Self.cardWidth, alignment: .leading)
        .background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(palette.cardBackgroundColor.opacity(theme.isDark ? 0.84 : 0.86))
                ReaderTOCWheelCapture()
            }
            .clipShape(shape)
            .shadow(color: .black.opacity(theme.isDark ? 0.36 : 0.12), radius: 12, x: 0, y: 4)
        }
        .overlay {
            shape.strokeBorder(palette.separatorColor, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
    }

    private func tocRow(_ item: ReaderTOCItem, palette: AppThemePalette) -> some View {
        let isActive = item.index == state.activeIndex
        let isHovered = hoveredIndex == item.index
        let rowShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        return Button {
            onSelect(item)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isActive ? palette.accentColor : Color.clear)
                    .frame(width: 2.5, height: 14)
                Text(item.text)
                    .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? palette.primaryTextColor : palette.secondaryTextColor)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                rowShape.fill(
                    isActive
                        ? palette.listSelectionColor.opacity(0.88)
                        : (isHovered ? palette.rowHoverColor.opacity(0.8) : Color.clear)
                )
            }
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredIndex = item.index
            } else if hoveredIndex == item.index {
                hoveredIndex = nil
            }
        }
        .accessibilityLabel(item.text)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }

    private func tickSpacing(for count: Int) -> CGFloat {
        switch count {
        case ...14: 7
        case 15...26: 5
        case 27...40: 3.5
        default: 2.5
        }
    }

    private func handleHover(_ hovering: Bool) {
        isHovering = hovering
        collapseTask?.cancel()
        collapseTask = nil
        if hovering {
            if !isExpanded {
                withAnimation(expandAnimation) { isExpanded = true }
            }
        } else if isExpanded {
            collapseTask = Task {
                try? await Task.sleep(for: .milliseconds(Self.collapseDelayMilliseconds))
                guard !Task.isCancelled, !isHovering else { return }
                withAnimation(expandAnimation) { isExpanded = false }
                hoveredIndex = nil
            }
        }
    }

    private func collapseImmediately() {
        collapseTask?.cancel()
        collapseTask = nil
        isHovering = false
        isExpanded = false
        hoveredIndex = nil
        listContentHeight = 0
    }
}
