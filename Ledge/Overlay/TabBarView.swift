import AppKit
import SwiftUI

/// Actions dispatched from a floating `TabBarView` back to `GroupCoordinator`.
struct TabBarActions {
    let onSelectTab: @MainActor (CGWindowID) -> Void
    let onDetachTab: @MainActor (CGWindowID) -> Void
    let onDetachTabAtAXPoint: @MainActor (CGWindowID, CGPoint) -> Void
    let onReorderTab: @MainActor (CGWindowID, Int) -> Void
    let onCloseTab: @MainActor (CGWindowID) -> Void
    let onAddWindow: @MainActor (CGWindowID) -> Void
    let onSaveProfile: @MainActor () -> Void
    let onUngroupAll: @MainActor () -> Void
    let onBeginGroupDrag: @MainActor () -> Void
    let onUpdateGroupDrag: @MainActor (CGSize) -> Void
    let onEndGroupDrag: @MainActor () -> Void
    let ungroupedWindows: @MainActor () -> [WindowSnapshot]
}

/// Floating Liquid Glass pill shelf perched cleanly above a grouped window's top edge,
/// styled as a unified draggable outer pill with nested tab and control chips inside.
struct TabBarView: View {
    private static let detachVerticalThreshold: CGFloat = 34
    private static let tabStripCoordinateSpace = "ledgeTabStrip"

    let group: TabGroup
    let settings: LedgeSettings
    let actions: TabBarActions

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var glassNamespace
    @State private var hoveredWindowID: CGWindowID?
    @State private var draggedWindowID: CGWindowID?
    @State private var dragTranslation: CGSize = .zero
    @State private var tabFrames: [CGWindowID: CGRect] = [:]
    @State private var shelfDragStartMouseAX: CGPoint?
    @State private var isHoveringDragArea = false
    @State private var isDraggingShelf = false

    /// Whether the outer unified Liquid Glass pill is active (`shelfBackgroundOpacity >= 2%`).
    /// At `0%`, the outer pill dissolves and each tab/control renders as a standalone glass chip.
    private var showsOuterPill: Bool {
        settings.shelfBackgroundOpacity >= 0.02
    }

    /// Maps the 0%–100% shelf opacity setting smoothly from airy clear glass through regular
    /// Liquid Glass up to a rich frosted surface, tuned for both Light and Dark appearances
    /// and applied directly to the shelf container so all nested chips render crisply above glass.
    private var outerPillGlass: Glass {
        let opacity = settings.shelfBackgroundOpacity
        let isDark = colorScheme == .dark
        let tintBase = isDark ? Color(white: 0.10) : Color(white: 0.98)

        if opacity < 0.35 {
            // 2%–35%: crystal-clear Liquid Glass with a subtle theme-adaptive tint.
            let progress = max(0, (opacity - 0.02) / 0.33)
            let tintAlpha = isDark ? (0.14 + 0.24 * progress) : (0.08 + 0.20 * progress)
            return .clear.tint(tintBase.opacity(tintAlpha))
        } else {
            // 35%–100%: standard Liquid Glass smoothly building tint opacity up to solid frosted glass.
            let progress = min(1, (opacity - 0.35) / 0.65)
            let tintAlpha = isDark ? (0.16 + 0.68 * progress) : (0.06 + 0.64 * progress)
            return .regular.tint(tintBase.opacity(tintAlpha))
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            Group {
                if showsOuterPill {
                    shelfRow
                        .glassEffect(outerPillGlass, in: .capsule)
                } else {
                    shelfRow
                }
            }
            .padding(1)
        }
        .animation(.snappy(duration: 0.2), value: group.tabs)
        .animation(.snappy(duration: 0.18), value: group.activeWindowID)
        .animation(.easeOut(duration: 0.12), value: isHoveringDragArea)
        .onChange(of: group.tabs.map(\.windowID)) { _, currentIDs in
            if let dragged = draggedWindowID, !currentIDs.contains(dragged) {
                draggedWindowID = nil
                dragTranslation = .zero
            }
            if let hovered = hoveredWindowID, !currentIDs.contains(hovered) {
                hoveredWindowID = nil
            }
        }
        .onDisappear {
            if isDraggingShelf || shelfDragStartMouseAX != nil {
                shelfDragStartMouseAX = nil
                isDraggingShelf = false
                actions.onEndGroupDrag()
            }
            if isHoveringDragArea {
                isHoveringDragArea = false
            }
            NSCursor.arrow.set()
        }
    }

    private var shelfRow: some View {
        HStack(spacing: 5) {
            ViewThatFits(in: .horizontal) {
                tabStripContent
                    .fixedSize(horizontal: true, vertical: false)

                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        tabStripContent
                    }
                    .onChange(of: group.activeWindowID) { _, activeID in
                        withAnimation(.snappy(duration: 0.2)) {
                            scrollProxy.scrollTo(activeID, anchor: .center)
                        }
                    }
                    .onAppear {
                        scrollProxy.scrollTo(group.activeWindowID, anchor: .center)
                    }
                }
            }
            .layoutPriority(1)
            .coordinateSpace(name: Self.tabStripCoordinateSpace)

            // Open shelf space acts as a native-feeling draggable bar for moving the whole group.
            shelfDragRegion

            trailingControls
                .layoutPriority(2)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var shelfDragRegion: some View {
        let isDark = colorScheme == .dark
        return Capsule(style: .continuous)
            .fill(
                isDraggingShelf
                    ? Color.primary.opacity(isDark ? 0.14 : 0.08)
                    : (isHoveringDragArea ? Color.primary.opacity(isDark ? 0.08 : 0.045) : Color.clear)
            )
            .frame(minWidth: 16, maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .gesture(shelfMoveGesture)
            .onHover { hovering in
                isHoveringDragArea = hovering
                if hovering {
                    if !isDraggingShelf {
                        NSCursor.openHand.set()
                    }
                } else if !isDraggingShelf {
                    NSCursor.arrow.set()
                }
            }
            .help("Drag to move grouped windows")
    }

    private var tabStripContent: some View {
        HStack(spacing: 4) {
            ForEach(group.tabs) { tab in
                let isDragging = draggedWindowID == tab.windowID
                let isDetaching = isDragging && abs(dragTranslation.height) >= Self.detachVerticalThreshold

                TabChipView(
                    tab: tab,
                    isActive: tab.windowID == group.activeWindowID,
                    isHovered: hoveredWindowID == tab.windowID,
                    isDetaching: isDetaching,
                    usesStandaloneGlass: !showsOuterPill,
                    namespace: glassNamespace,
                    onSelect: { actions.onSelectTab(tab.windowID) },
                    onDetach: { actions.onDetachTab(tab.windowID) },
                    onClose: { actions.onCloseTab(tab.windowID) },
                    onUngroupAll: actions.onUngroupAll
                )
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(Self.tabStripCoordinateSpace))
                } action: { newFrame in
                    tabFrames[tab.windowID] = newFrame
                }
                .offset(
                    x: isDragging ? dragTranslation.width : 0,
                    y: isDetaching ? max(-10, min(10, dragTranslation.height * 0.2)) : 0
                )
                .scaleEffect(isDetaching ? 0.94 : 1.0)
                .opacity(isDetaching ? 0.8 : 1.0)
                .zIndex(isDragging ? 10 : 0)
                .simultaneousGesture(tabDragGesture(for: tab))
                .onHover { hovering in
                    hoveredWindowID = hovering
                        ? tab.windowID
                        : (hoveredWindowID == tab.windowID ? nil : hoveredWindowID)
                }
            }
        }
    }

    // MARK: - Drag-to-Reorder & Drag-Out-to-Detach

    private func tabDragGesture(for tab: TabItem) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.tabStripCoordinateSpace))
            .onChanged { value in
                draggedWindowID = tab.windowID
                dragTranslation = value.translation

                // Only reorder horizontally when the user stays within the shelf band.
                guard abs(value.translation.height) < Self.detachVerticalThreshold,
                      let draggedFrame = tabFrames[tab.windowID],
                      let currentIndex = group.tabs.firstIndex(where: { $0.windowID == tab.windowID }) else {
                    return
                }

                let draggedMidX = draggedFrame.midX + value.translation.width

                if value.translation.width > 0, currentIndex + 1 < group.tabs.count {
                    let nextTab = group.tabs[currentIndex + 1]
                    if let nextFrame = tabFrames[nextTab.windowID], draggedMidX > nextFrame.midX {
                        actions.onReorderTab(tab.windowID, currentIndex + 1)
                    }
                } else if value.translation.width < 0, currentIndex - 1 >= 0 {
                    let prevTab = group.tabs[currentIndex - 1]
                    if let prevFrame = tabFrames[prevTab.windowID], draggedMidX < prevFrame.midX {
                        actions.onReorderTab(tab.windowID, currentIndex - 1)
                    }
                }
            }
            .onEnded { value in
                let shouldDetach = abs(value.translation.height) >= Self.detachVerticalThreshold
                draggedWindowID = nil
                dragTranslation = .zero

                guard shouldDetach else { return }

                if let primaryHeight = NSScreen.screens.first?.frame.height {
                    let cursorAXPoint = CoordinateConverter.appKitPointToAX(
                        NSEvent.mouseLocation,
                        primaryScreenHeight: primaryHeight
                    )
                    actions.onDetachTabAtAXPoint(tab.windowID, cursorAXPoint)
                } else {
                    actions.onDetachTab(tab.windowID)
                }
            }
    }

    private var shelfMoveGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { _ in
                guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
                let currentAX = CoordinateConverter.appKitPointToAX(
                    NSEvent.mouseLocation,
                    primaryScreenHeight: primaryHeight
                )
                if let startAX = shelfDragStartMouseAX {
                    let delta = CGSize(
                        width: currentAX.x - startAX.x,
                        height: currentAX.y - startAX.y
                    )
                    actions.onUpdateGroupDrag(delta)
                } else {
                    shelfDragStartMouseAX = currentAX
                    isDraggingShelf = true
                    NSCursor.closedHand.set()
                    actions.onBeginGroupDrag()
                }
            }
            .onEnded { _ in
                guard shelfDragStartMouseAX != nil else { return }
                shelfDragStartMouseAX = nil
                isDraggingShelf = false
                if isHoveringDragArea {
                    NSCursor.openHand.set()
                } else {
                    NSCursor.arrow.set()
                }
                actions.onEndGroupDrag()
            }
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            controlChipIcon("line.3.horizontal", size: 10, color: .primary.opacity(0.75))
                .contentShape(Circle())
                .gesture(shelfMoveGesture)
                .onHover { hovering in
                    if hovering && !isDraggingShelf {
                        NSCursor.openHand.set()
                    } else if !hovering && !isDraggingShelf && !isHoveringDragArea {
                        NSCursor.arrow.set()
                    }
                }
                .help("Drag to move grouped windows")

            Menu {
                let candidates = actions.ungroupedWindows()
                if candidates.isEmpty {
                    Text("No Ungrouped Windows")
                } else {
                    ForEach(candidates) { window in
                        Button {
                            actions.onAddWindow(window.windowID)
                        } label: {
                            Text("\(window.appName) — \(window.displayTitle)")
                        }
                    }
                }
            } label: {
                controlChipIcon("plus", size: 11, color: .primary.opacity(0.88))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("Add an open window to this group")

            Menu {
                Button("Save Group as Profile") {
                    actions.onSaveProfile()
                }
                Divider()
                Button("Ungroup All Windows", role: .destructive) {
                    actions.onUngroupAll()
                }
            } label: {
                controlChipIcon("ellipsis", size: 11, color: .primary.opacity(0.88))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("Group options")
        }
    }

    @ViewBuilder
    private func controlChipIcon(_ systemName: String, size: CGFloat, color: Color) -> some View {
        let icon = Image(systemName: systemName)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 22, height: 22)

        if showsOuterPill {
            let isDark = colorScheme == .dark
            icon
                .background {
                    Circle()
                        .fill(Color.primary.opacity(isDark ? 0.11 : 0.07))
                        .overlay {
                            Circle()
                                .strokeBorder(Color.primary.opacity(isDark ? 0.16 : 0.12), lineWidth: 0.5)
                        }
                }
        } else {
            icon
                .glassEffect(.regular.interactive(), in: .circle)
        }
    }
}

private struct TabChipView: View {
    let tab: TabItem
    let isActive: Bool
    let isHovered: Bool
    let isDetaching: Bool
    let usesStandaloneGlass: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onDetach: () -> Void
    let onClose: () -> Void
    let onUngroupAll: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if usesStandaloneGlass {
                chipContent
                    .glassEffect(standaloneGlassStyle, in: .capsule)
                    .glassEffectID(tab.windowID, in: namespace)
            } else {
                chipContent
                    .background(nestedChipBackground)
            }
        }
        .contextMenu {
            Button("Switch to Tab", action: onSelect)
            Divider()
            Button("Detach from Group", action: onDetach)
            Button("Close Window", role: .destructive, action: onClose)
            Divider()
            Button("Ungroup All Windows", action: onUngroupAll)
        }
    }

    private var chipContent: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    if isDetaching {
                        Image(systemName: "arrow.up.right.square.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.orange)
                    } else {
                        appIcon
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 14, height: 14)
                    }

                    Text(isDetaching ? "Release to Detach" : tab.displayTitle)
                        .font(.system(size: 12, weight: isActive || isDetaching ? .semibold : .medium))
                        .foregroundStyle(
                            isDetaching
                                ? Color.orange
                                : (isActive
                                    ? Color.primary
                                    : Color.primary.opacity(isHovered ? 0.92 : 0.76))
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isDetaching && (isHovered || isActive) {
                HStack(spacing: 2) {
                    Button(action: onDetach) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Detach window from group")

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Close window")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3.5)
        .frame(minWidth: 96, maxWidth: 220)
        .frame(maxHeight: .infinity)
    }

    private var standaloneGlassStyle: Glass {
        let isDark = colorScheme == .dark
        if isDetaching {
            return .regular.tint(.orange.opacity(isDark ? 0.36 : 0.28)).interactive()
        } else if isActive {
            return .regular.tint(.accentColor.opacity(isDark ? 0.34 : 0.26)).interactive()
        } else {
            return .regular.interactive()
        }
    }

    private var nestedChipBackground: some View {
        let isDark = colorScheme == .dark
        return ZStack {
            if isDetaching {
                Capsule(style: .continuous)
                    .fill(Color.orange.opacity(isDark ? 0.32 : 0.24))
                Capsule(style: .continuous)
                    .strokeBorder(Color.orange.opacity(isDark ? 0.65 : 0.55), lineWidth: 0.75)
            } else if isActive {
                Capsule(style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.20) : Color.white.opacity(0.88))
                Capsule(style: .continuous)
                    .fill(Color.accentColor.opacity(isDark ? 0.22 : 0.13))
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [Color.white.opacity(0.32), Color.white.opacity(0.10)]
                                : [Color.white.opacity(0.70), Color.black.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                    .shadow(
                        color: Color.black.opacity(isDark ? 0.32 : 0.12),
                        radius: isDark ? 2.0 : 1.5,
                        y: 0.5
                    )
            } else {
                Capsule(style: .continuous)
                    .fill(
                        isDark
                            ? Color.white.opacity(isHovered ? 0.14 : 0.07)
                            : Color.black.opacity(isHovered ? 0.10 : 0.05)
                    )
                Capsule(style: .continuous)
                    .strokeBorder(
                        isDark
                            ? Color.white.opacity(isHovered ? 0.22 : 0.12)
                            : Color.black.opacity(isHovered ? 0.16 : 0.09),
                        lineWidth: 0.5
                    )
            }
        }
    }

    private var appIcon: Image {
        if let icon = NSRunningApplication(processIdentifier: tab.pid)?.icon {
            return Image(nsImage: icon)
        }
        return Image(systemName: "macwindow")
    }
}
