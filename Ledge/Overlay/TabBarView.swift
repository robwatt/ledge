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

/// Liquid Glass floating tab shelf perched directly above a grouped window's top edge.
struct TabBarView: View {
    private static let detachVerticalThreshold: CGFloat = 34
    private static let tabStripCoordinateSpace = "ledgeTabStrip"

    let group: TabGroup
    let actions: TabBarActions

    @Namespace private var glassNamespace
    @State private var hoveredWindowID: CGWindowID?
    @State private var draggedWindowID: CGWindowID?
    @State private var dragTranslation: CGSize = .zero
    @State private var tabFrames: [CGWindowID: CGRect] = [:]
    @State private var shelfDragStartMouseAX: CGPoint?

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    tabStripContent
                        .fixedSize(horizontal: true, vertical: false)

                    ScrollView(.horizontal, showsIndicators: false) {
                        tabStripContent
                    }
                }
                .coordinateSpace(name: Self.tabStripCoordinateSpace)

                // Empty shelf area acts as a native-feeling window drag handle (like Groupy / Chrome).
                Color.clear
                    .frame(minWidth: 12, maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(shelfMoveGesture)

                trailingControls
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(.snappy(duration: 0.2), value: group.tabs)
        .animation(.snappy(duration: 0.18), value: group.activeWindowID)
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
        .padding(.vertical, 2)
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
                    actions.onBeginGroupDrag()
                }
            }
            .onEnded { _ in
                guard shelfDragStartMouseAX != nil else { return }
                shelfDragStartMouseAX = nil
                actions.onEndGroupDrag()
            }
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
                .gesture(shelfMoveGesture)
                .help("Drag to move grouped window")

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
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .glassEffect(.regular.interactive(), in: .circle)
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
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .glassEffect(.regular.interactive(), in: .circle)
            .help("Group options")
        }
    }
}

private struct TabChipView: View {
    let tab: TabItem
    let isActive: Bool
    let isHovered: Bool
    let isDetaching: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onDetach: () -> Void
    let onClose: () -> Void
    let onUngroupAll: () -> Void

    var body: some View {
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
                        .font(.system(size: 12, weight: isActive || isDetaching ? .semibold : .regular))
                        .foregroundStyle(isDetaching ? .orange : (isActive ? .primary : .secondary))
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
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .frame(minWidth: 96, maxWidth: 220)
        .glassEffect(
            isDetaching
                ? .regular.tint(.orange.opacity(0.28)).interactive()
                : (isActive
                    ? .regular.tint(.accentColor.opacity(0.26)).interactive()
                    : .regular.interactive()),
            in: .rect(cornerRadius: 8)
        )
        .glassEffectID(tab.windowID, in: namespace)
        .contextMenu {
            Button("Switch to Tab", action: onSelect)
            Divider()
            Button("Detach from Group", action: onDetach)
            Button("Close Window", role: .destructive, action: onClose)
            Divider()
            Button("Ungroup All Windows", action: onUngroupAll)
        }
    }

    private var appIcon: Image {
        if let icon = NSRunningApplication(processIdentifier: tab.pid)?.icon {
            return Image(nsImage: icon)
        }
        return Image(systemName: "macwindow")
    }
}
