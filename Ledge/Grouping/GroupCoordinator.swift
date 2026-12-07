import AppKit
import CoreGraphics
import Foundation
import Observation
import os

/// Abstraction over application-level hide/unhide so `GroupCoordinator` can hide inactive
/// cross-app tabs cleanly during drags and be unit-tested without touching live apps.
@MainActor
protocol AppVisibilityControlling: AnyObject {
    @discardableResult func hideApplication(pid: pid_t) -> Bool
    @discardableResult func unhideApplication(pid: pid_t) -> Bool
    func isApplicationRunning(pid: pid_t) -> Bool
}

@MainActor
final class SystemAppVisibilityController: AppVisibilityControlling {
    @discardableResult
    func hideApplication(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated else {
            return false
        }
        if app.isHidden { return true }
        return app.hide()
    }

    @discardableResult
    func unhideApplication(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated else {
            return false
        }
        if !app.isHidden { return true }
        return app.unhide()
    }

    func isApplicationRunning(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            return false
        }
        return !app.isTerminated
    }
}

/// Coalesces rapid live drag position/frame writes per window and executes Accessibility IPC
/// concurrently off the main actor so dragging stays smooth and never builds an IPC backlog.
private nonisolated final class LiveWindowMover: Sendable {
    private enum PendingWrite: Sendable {
        case position(CGPoint)
        case frame(CGRect)
    }

    private struct Slot: Sendable {
        var window: AXWindow
        var pending: PendingWrite?
        var isRunning: Bool
    }

    private let state = OSAllocatedUnfairLock(initialState: [CGWindowID: Slot]())

    func enqueuePosition(_ origin: CGPoint, for windowID: CGWindowID, axWindow: AXWindow) {
        enqueue(.position(origin), for: windowID, axWindow: axWindow)
    }

    func enqueueFrame(_ frame: CGRect, for windowID: CGWindowID, axWindow: AXWindow) {
        enqueue(.frame(frame), for: windowID, axWindow: axWindow)
    }

    func cancel(windowID: CGWindowID) {
        state.withLock { slots in
            slots[windowID]?.pending = nil
        }
    }

    func cancelAll() {
        state.withLock { slots in
            for key in slots.keys {
                slots[key]?.pending = nil
            }
        }
    }

    private func enqueue(_ write: PendingWrite, for windowID: CGWindowID, axWindow: AXWindow) {
        let shouldSpawn = state.withLock { slots -> Bool in
            if var existing = slots[windowID] {
                existing.window = axWindow
                existing.pending = write
                if existing.isRunning {
                    slots[windowID] = existing
                    return false
                }
                existing.isRunning = true
                slots[windowID] = existing
                return true
            } else {
                slots[windowID] = Slot(window: axWindow, pending: write, isRunning: true)
                return true
            }
        }

        guard shouldSpawn else { return }

        Task.detached(priority: .userInteractive) { [self] in
            while true {
                let next: (AXWindow, PendingWrite)? = self.state.withLock { slots in
                    guard var slot = slots[windowID] else { return nil }
                    guard let pending = slot.pending else {
                        slot.isRunning = false
                        slots[windowID] = slot
                        return nil
                    }
                    slot.pending = nil
                    slots[windowID] = slot
                    return (slot.window, pending)
                }

                guard let (window, write) = next else { break }
                switch write {
                case let .position(origin):
                    window.setPosition(origin)
                case let .frame(frame):
                    window.setFrame(frame)
                }
            }
        }
    }
}

/// Coordinates all active `TabGroup`s, hybrid inactive-tab hiding and live parallel sibling
/// synchronization, Accessibility feedback-loop suppression, synchronized minimize/restore,
/// and floating shelves.
@Observable
@MainActor
final class GroupCoordinator {
    /// Delay after live move/resize notifications settle before syncing background windows.
    private static let deferredSyncDelay: Duration = .milliseconds(180)
    /// Duration to suppress echoing AX notifications after Ledge sets a window frame.
    private static let programmaticSuppressionDuration: TimeInterval = 0.25
    /// Duration to suppress echoing minimize/deminiaturize notifications during group sync.
    private static let minimizeSuppressionDuration: TimeInterval = 0.50
    /// Grace window after calling `NSRunningApplication.unhide()` before pruning checks treat
    /// an asynchronously reappearing window as closed.
    private static let postUnhideGraceDuration: TimeInterval = 1.0

    private(set) var groups: [TabGroup] = []
    /// Process IDs currently hidden by Ledge because they only own inactive tabs.
    private(set) var hiddenByLedgePIDs: Set<pid_t> = []

    private let windowCatalog: WindowCatalog
    private let settings: LedgeSettings
    private let presenter: any TabBarPresenting
    private let visibilityController: any AppVisibilityControlling
    private let displayMetricsProvider: @MainActor () -> [DisplayMetrics]
    private let liveWindowMover = LiveWindowMover()

    private struct MinimizeSuppression {
        let suppressedIsMinimized: Bool
        let deadline: TimeInterval
    }

    private var syncGuard = GeometrySyncGuard()
    private var minimizeSuppressions: [CGWindowID: MinimizeSuppression] = [:]
    private var deferredSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var closeVerificationTasks: [CGWindowID: Task<Void, Never>] = [:]
    private var shelfDragStartFrames: [UUID: CGRect] = [:]
    private var shelfDragDisplays: [UUID: [DisplayMetrics]] = [:]
    private var recentlyUnhiddenDeadlines: [pid_t: TimeInterval] = [:]
    private var postUnhideRefreshTask: Task<Void, Never>?

    var isShelfDragActive: Bool {
        !shelfDragStartFrames.isEmpty
    }

    /// Returns `true` while `pid` is intentionally hidden by Ledge or still completing an
    /// asynchronous WindowServer unhide transition so its windows are never falsely pruned.
    func isPIDProtectedFromPruning(_ pid: pid_t) -> Bool {
        if hiddenByLedgePIDs.contains(pid) {
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let deadline = recentlyUnhiddenDeadlines[pid] {
            if deadline > now {
                return true
            }
            recentlyUnhiddenDeadlines.removeValue(forKey: pid)
        }
        return false
    }

    /// Clears any in-flight or stale shelf-drag tracking state so Drag-to-Group is never wedged
    /// if a SwiftUI `DragGesture` is interrupted or its panel closes mid-drag.
    func cancelAllShelfDrags() {
        guard !shelfDragStartFrames.isEmpty || !shelfDragDisplays.isEmpty else { return }
        let activeGroupIDs = Array(shelfDragStartFrames.keys)
        shelfDragStartFrames.removeAll()
        shelfDragDisplays.removeAll()
        for groupID in activeGroupIDs {
            if let group = group(id: groupID) {
                for tab in group.tabs {
                    liveWindowMover.cancel(windowID: tab.windowID)
                }
            }
        }
        NSCursor.arrow.set()
    }

    init(
        windowCatalog: WindowCatalog,
        settings: LedgeSettings,
        presenter: (any TabBarPresenting)? = nil,
        visibilityController: (any AppVisibilityControlling)? = nil,
        displayMetricsProvider: (@MainActor () -> [DisplayMetrics])? = nil
    ) {
        self.windowCatalog = windowCatalog
        self.settings = settings
        self.presenter = presenter ?? TabBarPanelController(settings: settings)
        self.visibilityController = visibilityController ?? SystemAppVisibilityController()
        self.displayMetricsProvider = displayMetricsProvider ?? { DisplayMetrics.currentScreens() }
    }

    // MARK: - Queries

    func group(containing windowID: CGWindowID) -> TabGroup? {
        groups.first { $0.contains(windowID: windowID) }
    }

    func group(id: UUID) -> TabGroup? {
        groups.first { $0.id == id }
    }

    func isWindowGrouped(_ windowID: CGWindowID) -> Bool {
        group(containing: windowID) != nil
    }

    func ungroupedWindows() -> [WindowSnapshot] {
        let groupedIDs = Set(groups.flatMap { $0.tabs.map(\.windowID) })
        return windowCatalog.windows.filter { !groupedIDs.contains($0.windowID) }
    }

    /// Returns the group whose active window is currently frontmost in WindowServer z-order,
    /// falling back to the first non-minimized group if no grouped window is currently topmost.
    func activeFocusedGroup() -> TabGroup? {
        guard !groups.isEmpty else { return nil }
        let onScreen = windowCatalog.currentOnScreenZOrder()

        let sortedVisible = groups
            .compactMap { group -> (TabGroup, Int)? in
                guard let zIndex = onScreen[group.activeWindowID] else { return nil }
                return (group, zIndex)
            }
            .sorted { $0.1 < $1.1 }

        if let frontmost = sortedVisible.first?.0 {
            return frontmost
        }
        return groups.first
    }

    /// Builds front-to-back Drag-to-Group target candidates from currently on-screen windows,
    /// excluding `draggedWindowID` and any tabs already belonging to the dragged window's group.
    func dragDropCandidates(
        excluding draggedWindowID: CGWindowID,
        displays: [DisplayMetrics]? = nil
    ) -> [DragDropCandidate] {
        let resolvedDisplays = displays ?? displayMetricsProvider()
        let onScreen = windowCatalog.currentOnScreenZOrder()
        let excludedIDs: Set<CGWindowID>
        if let draggedGroup = group(containing: draggedWindowID) {
            excludedIDs = Set(draggedGroup.tabs.map(\.windowID))
        } else {
            excludedIDs = [draggedWindowID]
        }

        var seenGroupIDs = Set<UUID>()
        var candidates: [DragDropCandidate] = []

        for snapshot in windowCatalog.windows {
            guard !excludedIDs.contains(snapshot.windowID),
                  !snapshot.isMinimized,
                  !snapshot.isFullScreen,
                  !settings.isBundleExcluded(snapshot.bundleIdentifier),
                  onScreen[snapshot.windowID] != nil else {
                continue
            }

            if let existingGroup = group(containing: snapshot.windowID) {
                guard existingGroup.activeWindowID == snapshot.windowID,
                      seenGroupIDs.insert(existingGroup.id).inserted else {
                    continue
                }

                let placement = CoordinateConverter.tabBarPlacement(
                    forWindowAXFrame: existingGroup.canonicalAXFrame,
                    tabBarHeight: CGFloat(settings.tabBarHeight),
                    displays: resolvedDisplays
                )
                candidates.append(
                    DragDropCandidate(
                        targetWindowID: snapshot.windowID,
                        targetGroupID: existingGroup.id,
                        targetTabCount: existingGroup.tabs.count,
                        windowAXFrame: existingGroup.canonicalAXFrame,
                        tabBarAXFrame: placement?.panelAXFrame,
                        appName: snapshot.appName,
                        title: snapshot.title
                    )
                )
            } else {
                let liveFrame = windowCatalog.liveWindowServerAXFrame(for: snapshot.windowID) ?? snapshot.axFrame
                candidates.append(
                    DragDropCandidate(
                        targetWindowID: snapshot.windowID,
                        targetGroupID: nil,
                        targetTabCount: 1,
                        windowAXFrame: liveFrame,
                        tabBarAXFrame: nil,
                        appName: snapshot.appName,
                        title: snapshot.title
                    )
                )
            }
        }

        return candidates
    }

    // MARK: - Group Lifecycle & Tab Actions

    /// Creates a new tab group from two or more open window IDs, anchored to `anchorWindowID`
    /// (or `canonicalAXFrameOverride` when restoring a saved profile) while activating `activeWindowID`.
    @discardableResult
    func createGroup(
        from windowIDs: [CGWindowID],
        activeWindowID: CGWindowID? = nil,
        anchorWindowID: CGWindowID? = nil,
        canonicalAXFrameOverride: CGRect? = nil
    ) -> TabGroup? {
        var uniqueIDs: [CGWindowID] = []
        var seen = Set<CGWindowID>()
        for windowID in windowIDs where seen.insert(windowID).inserted {
            uniqueIDs.append(windowID)
        }

        let snapshots = uniqueIDs.compactMap { windowID in
            windowCatalog.windows.first { $0.windowID == windowID }
        }
        guard snapshots.count >= 2 else { return nil }

        for snapshot in snapshots {
            removeWindowSilently(snapshot.windowID)
        }

        let preferredActiveID = activeWindowID.flatMap { id in
            snapshots.contains(where: { $0.windowID == id }) ? id : nil
        } ?? snapshots[0].windowID

        let preferredAnchorID = anchorWindowID.flatMap { id in
            snapshots.contains(where: { $0.windowID == id }) ? id : nil
        } ?? preferredActiveID

        guard let anchorSnapshot = snapshots.first(where: { $0.windowID == preferredAnchorID }) else {
            return nil
        }

        let requestedFrame = canonicalAXFrameOverride ?? anchorSnapshot.axFrame
        let displays = displayMetricsProvider()
        let initialPlacement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: requestedFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        )
        let canonicalFrame = initialPlacement?.adjustedWindowAXFrame ?? requestedFrame

        let tabs = snapshots.map { TabItem(snapshot: $0) }
        let group = TabGroup(
            tabs: tabs,
            activeWindowID: preferredActiveID,
            canonicalAXFrame: canonicalFrame
        )
        groups.append(group)

        let needsActiveFrameWrite = initialPlacement?.adjustedWindowAXFrame != nil
            || preferredActiveID != preferredAnchorID
            || canonicalAXFrameOverride != nil
        if needsActiveFrameWrite {
            applyFrame(canonicalFrame, to: preferredActiveID)
        }
        syncBackgroundWindows(in: group)

        if let activeTab = group.activeTab {
            unhideIfHiddenByLedge(pid: activeTab.pid)
        }
        windowCatalog.axWindow(for: preferredActiveID)?.raiseAndActivate()
        reconcileInactiveAppVisibility()
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())

        return group
    }

    /// Merges a dragged window (or its entire group) onto a target window or group,
    /// anchoring geometry to the target window and activating the dragged tab.
    @discardableResult
    func mergeWindowOrGroup(
        _ draggedWindowID: CGWindowID,
        ontoTargetWindow targetWindowID: CGWindowID,
        targetGroupID: UUID?
    ) -> TabGroup? {
        guard draggedWindowID != targetWindowID else { return nil }

        let draggedGroup = group(containing: draggedWindowID)
        let resolvedTargetGroup = targetGroupID.flatMap { group(id: $0) } ?? group(containing: targetWindowID)

        if let draggedGroup, let resolvedTargetGroup, draggedGroup.id == resolvedTargetGroup.id {
            return resolvedTargetGroup
        }

        if let resolvedTargetGroup {
            if let draggedGroup {
                let tabsToMove = draggedGroup.tabs
                ungroupAll(in: draggedGroup.id)

                for tab in tabsToMove {
                    resolvedTargetGroup.addTab(tab, activate: tab.windowID == draggedWindowID)
                    applyFrame(resolvedTargetGroup.canonicalAXFrame, to: tab.windowID)
                }
                resolvedTargetGroup.selectTab(windowID: draggedWindowID)
                if let activeTab = resolvedTargetGroup.activeTab {
                    unhideIfHiddenByLedge(pid: activeTab.pid)
                }
                windowCatalog.axWindow(for: draggedWindowID)?.raiseAndActivate()
                reconcileInactiveAppVisibility()
                refreshPanel(for: resolvedTargetGroup, onScreenWindows: windowCatalog.currentOnScreenZOrder())
                return resolvedTargetGroup
            } else {
                _ = addWindow(draggedWindowID, to: resolvedTargetGroup.id, activate: true)
                return resolvedTargetGroup
            }
        } else {
            let memberIDs: [CGWindowID]
            if let draggedGroup {
                let draggedTabIDs = draggedGroup.tabs.map(\.windowID)
                ungroupAll(in: draggedGroup.id)
                memberIDs = [targetWindowID] + draggedTabIDs
            } else {
                memberIDs = [targetWindowID, draggedWindowID]
            }
            return createGroup(
                from: memberIDs,
                activeWindowID: draggedWindowID,
                anchorWindowID: targetWindowID
            )
        }
    }

    /// Adds an existing open window into a target group and aligns its geometry.
    @discardableResult
    func addWindow(
        _ windowID: CGWindowID,
        to groupID: UUID,
        activate: Bool = true
    ) -> Bool {
        guard let targetGroup = group(id: groupID),
              let snapshot = windowCatalog.windows.first(where: { $0.windowID == windowID }) else {
            return false
        }

        if let existingGroup = group(containing: windowID) {
            if existingGroup.id == groupID {
                if activate {
                    switchTab(in: groupID, to: windowID)
                }
                return true
            }
            removeWindowSilently(windowID)
        }

        let added = targetGroup.addTab(TabItem(snapshot: snapshot), activate: activate)
        guard added else { return false }

        applyFrame(targetGroup.canonicalAXFrame, to: windowID)

        if activate {
            unhideIfHiddenByLedge(pid: snapshot.pid)
            windowCatalog.axWindow(for: windowID)?.raiseAndActivate()
        }
        reconcileInactiveAppVisibility()
        refreshPanel(for: targetGroup, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        return true
    }

    /// Switches the active tab in `groupID`, unhiding and synchronizing its frame before raising it.
    func switchTab(in groupID: UUID, to windowID: CGWindowID) {
        guard let group = group(id: groupID),
              let targetTab = group.tabs.first(where: { $0.windowID == windowID }) else {
            return
        }

        let wasHiddenByLedge = hiddenByLedgePIDs.contains(targetTab.pid)
        if wasHiddenByLedge {
            // Pre-position while still hidden so the window appears already aligned with zero jump.
            applyFrame(group.canonicalAXFrame, to: windowID)
            unhideIfHiddenByLedge(pid: targetTab.pid)
        }

        if let axWindow = windowCatalog.axWindow(for: windowID) {
            let currentFrame = axWindow.axFrame
            if wasHiddenByLedge || currentFrame == nil || !framesApproximatelyEqual(currentFrame, group.canonicalAXFrame) {
                applyFrame(group.canonicalAXFrame, to: windowID)
            }
            axWindow.raiseAndActivate()
        }

        group.selectTab(windowID: windowID)
        reconcileInactiveAppVisibility()
        refreshPanel(
            for: group,
            onScreenWindows: windowCatalog.currentOnScreenZOrder(),
            assumeActiveVisible: wasHiddenByLedge
        )
    }

    /// Cycles the active tab forward or backward inside a group.
    func cycleTab(in groupID: UUID, direction: TabCycleDirection) {
        guard let group = group(id: groupID),
              let nextWindowID = group.cycleActiveTab(direction) else {
            return
        }
        switchTab(in: groupID, to: nextWindowID)
    }

    /// Reorders a tab inside a group and refreshes its tab shelf.
    func reorderTab(in groupID: UUID, windowID: CGWindowID, toIndex index: Int) {
        guard let group = group(id: groupID) else { return }
        if group.moveTab(windowID: windowID, toIndex: index) {
            refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        }
    }

    /// Saves an active group as a reusable `SavedGroupProfile` in `LedgeSettings`.
    @discardableResult
    func saveGroupProfile(for groupID: UUID, name: String? = nil) -> SavedGroupProfile? {
        guard let group = group(id: groupID),
              let profile = SavedGroupProfile.from(group: group, name: name) else {
            return nil
        }
        settings.addProfile(profile)
        return profile
    }

    /// Detaches a window from its group, nudging it slightly so it is visually separated,
    /// and dissolves the group if fewer than two tabs remain.
    func detachWindow(
        _ windowID: CGWindowID,
        nudgeOffset: CGPoint = CGPoint(x: 24, y: 24)
    ) {
        guard let group = group(containing: windowID),
              let detachedTab = group.tabs.first(where: { $0.windowID == windowID }) else { return }
        let wasActive = group.activeWindowID == windowID
        let originFrame = group.canonicalAXFrame

        liveWindowMover.cancel(windowID: windowID)
        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)

        let targetFrame = nudgeOffset != .zero
            ? originFrame.offsetBy(dx: nudgeOffset.x, dy: nudgeOffset.y)
            : originFrame
        if hiddenByLedgePIDs.contains(detachedTab.pid) {
            applyFrame(targetFrame, to: windowID)
            unhideIfHiddenByLedge(pid: detachedTab.pid)
        } else if nudgeOffset != .zero {
            applyFrame(targetFrame, to: windowID)
        }
        windowCatalog.axWindow(for: windowID)?.raiseAndActivate()

        finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActive)
    }

    /// Detaches a window torn off the tab shelf and places its top-center near `dropAXPoint`.
    func detachWindow(_ windowID: CGWindowID, toAXDropPoint dropAXPoint: CGPoint) {
        guard let group = group(containing: windowID),
              let detachedTab = group.tabs.first(where: { $0.windowID == windowID }) else { return }
        let wasActive = group.activeWindowID == windowID
        let size = group.canonicalAXFrame.size

        liveWindowMover.cancel(windowID: windowID)
        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)

        let targetOrigin = CGPoint(
            x: dropAXPoint.x - size.width * 0.5,
            y: dropAXPoint.y - 16
        )
        applyFrame(CGRect(origin: targetOrigin, size: size), to: windowID)
        unhideIfHiddenByLedge(pid: detachedTab.pid)
        windowCatalog.axWindow(for: windowID)?.raiseAndActivate()

        finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActive)
    }

    /// Removes all grouped tabs belonging to an excluded bundle identifier.
    func removeWindows(matchingBundleIdentifier bundleIdentifier: String) {
        let target = bundleIdentifier.lowercased()
        let matchingIDs = groups
            .flatMap(\.tabs)
            .filter { $0.bundleIdentifier?.lowercased() == target }
            .map(\.windowID)

        for windowID in matchingIDs {
            detachWindow(windowID, nudgeOffset: .zero)
        }
    }

    /// Closes a grouped window via its Accessibility close button and verifies WindowServer
    /// teardown so apps like Chrome (which may omit `AXUIElementDestroyed`) still dissolve or
    /// update the floating shelf immediately.
    func closeTab(_ windowID: CGWindowID) {
        let axWindow = windowCatalog.axWindow(for: windowID)
        let status = axWindow?.close()
        if status == nil || status == .invalidUIElement {
            closeVerificationTasks.removeValue(forKey: windowID)?.cancel()
            windowCatalog.removeWindow(windowID: windowID)
            handleWindowDestroyed(windowID: windowID)
            return
        }
        scheduleCloseVerification(for: windowID)
    }

    private func scheduleCloseVerification(for windowID: CGWindowID) {
        closeVerificationTasks[windowID]?.cancel()
        closeVerificationTasks[windowID] = Task { [weak self] in
            defer { self?.closeVerificationTasks.removeValue(forKey: windowID) }
            for delay in [Duration.milliseconds(60), Duration.milliseconds(180), Duration.milliseconds(450)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                guard self.group(containing: windowID) != nil else { return }

                let existingIDs = self.windowCatalog.allExistingWindowIDs()
                let goneFromWindowServer = !existingIDs.isEmpty && !existingIDs.contains(windowID)
                let axInvalid: Bool
                if let handle = self.windowCatalog.axWindow(for: windowID) {
                    axInvalid = handle.windowID == nil
                } else {
                    axInvalid = false
                }

                if goneFromWindowServer || axInvalid {
                    self.windowCatalog.removeWindow(windowID: windowID)
                    self.handleWindowDestroyed(windowID: windowID)
                    self.windowCatalog.refreshAllWindows()
                    return
                }
            }
        }
    }

    /// Dissolves a single group without closing any of its windows.
    func ungroupAll(in groupID: UUID) {
        shelfDragStartFrames.removeValue(forKey: groupID)
        shelfDragDisplays.removeValue(forKey: groupID)
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let group = groups.remove(at: index)
        cancelDeferredSync(for: group.id)
        for tab in group.tabs {
            liveWindowMover.cancel(windowID: tab.windowID)
            syncGuard.clear(windowID: tab.windowID)
            minimizeSuppressions.removeValue(forKey: tab.windowID)
            if hiddenByLedgePIDs.contains(tab.pid) {
                applyFrame(group.canonicalAXFrame, to: tab.windowID)
            }
        }
        presenter.removePanel(for: group.id)
        reconcileInactiveAppVisibility()
    }

    /// Dissolves all groups and tears down all floating tab shelves.
    func dissolveAllGroups() {
        for groupID in Array(deferredSyncTasks.keys) {
            cancelDeferredSync(for: groupID)
        }
        shelfDragStartFrames.removeAll()
        shelfDragDisplays.removeAll()
        postUnhideRefreshTask?.cancel()
        postUnhideRefreshTask = nil
        for task in closeVerificationTasks.values {
            task.cancel()
        }
        closeVerificationTasks.removeAll()
        liveWindowMover.cancelAll()
        unhideAllManagedApps()
        groups.removeAll()
        syncGuard.clearAll()
        minimizeSuppressions.removeAll()
        presenter.removeAllPanels()
    }

    /// Hides all floating shelves without dissolving group membership (e.g. while paused),
    /// unhiding any apps previously hidden by Ledge so no windows are stranded invisible.
    func hideAllPanels() {
        shelfDragStartFrames.removeAll()
        shelfDragDisplays.removeAll()
        unhideAllManagedApps()
        for group in groups {
            presenter.syncPanel(
                for: group,
                placement: nil,
                shouldShow: false,
                actions: makeActions(for: group)
            )
        }
    }

    /// Unhides every application currently hidden by Ledge (called on pause, dissolve, or app quit).
    func unhideAllManagedApps() {
        guard !hiddenByLedgePIDs.isEmpty else { return }
        for group in groups {
            for tab in group.tabs where hiddenByLedgePIDs.contains(tab.pid) {
                applyFrame(group.canonicalAXFrame, to: tab.windowID)
            }
        }
        let pidsToUnhide = Array(hiddenByLedgePIDs)
        hiddenByLedgePIDs.removeAll()
        for pid in pidsToUnhide {
            visibilityController.unhideApplication(pid: pid)
        }
    }

    /// Recomputes placement and z-order visibility for all active group panels.
    func refreshAllPanels(allowCrossSpaceMove: Bool = true) {
        if !settings.isPaused {
            reconcileInactiveAppVisibility()
        }
        let onScreen = windowCatalog.currentOnScreenZOrder()
        for group in groups {
            refreshPanel(
                for: group,
                onScreenWindows: onScreen,
                allowCrossSpaceMove: allowCrossSpaceMove
            )
        }
    }

    // MARK: - Live AX & Drag Event Handling

    /// Ultra-fast geometry-only update driven at display refresh rate (`CADisplayLink` +
    /// live WindowServer bounds) while the user is actively dragging or resizing a grouped window.
    /// Avoids SwiftUI view reconstruction, full WindowServer z-order scans, and main-actor AX IPC.
    func handleFastDragFrameUpdate(
        windowID: CGWindowID,
        axFrame: CGRect,
        displays: [DisplayMetrics]
    ) {
        syncGuard.purgeExpired()
        guard !syncGuard.isSuppressed(windowID: windowID),
              let group = group(containing: windowID),
              group.activeWindowID == windowID else {
            return
        }

        let previousFrame = group.canonicalAXFrame
        guard !framesApproximatelyEqual(previousFrame, axFrame, tolerance: 0.25) else {
            return
        }

        let sizeChanged = abs(previousFrame.width - axFrame.width) > 0.5
            || abs(previousFrame.height - axFrame.height) > 0.5

        group.canonicalAXFrame = axFrame
        cancelDeferredSync(for: group.id)

        if let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: axFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        ) {
            presenter.updatePanelFrame(for: group.id, appKitFrame: placement.panelAppKitFrame)
        }

        moveVisibleBackgroundSiblingsLive(in: group, to: axFrame, sizeChanged: sizeChanged)
    }

    /// Repositions only the floating tab shelf panel for a short-horizon cursor-predicted
    /// drag frame without mutating `canonicalAXFrame` or moving sibling windows.
    func updatePanelForPredictedDragFrame(
        windowID: CGWindowID,
        axFrame: CGRect,
        displays: [DisplayMetrics]
    ) {
        guard !syncGuard.isSuppressed(windowID: windowID),
              let group = group(containing: windowID),
              group.activeWindowID == windowID else {
            return
        }

        if let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: axFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        ) {
            presenter.updatePanelFrame(for: group.id, appKitFrame: placement.panelAppKitFrame)
        }
    }

    /// Live frame update driven by `DragMonitor` or `AXObserver` while dragging/resizing.
    func handleLiveDragFrameUpdate(windowID: CGWindowID, axFrame: CGRect) {
        handleFastDragFrameUpdate(
            windowID: windowID,
            axFrame: axFrame,
            displays: displayMetricsProvider()
        )
    }

    /// Handles a move or resize notification from `AXObserver` outside of an active mouse drag.
    func handleWindowMovedOrResized(windowID: CGWindowID, axFrame: CGRect) {
        syncGuard.purgeExpired()
        let displays = displayMetricsProvider()
        guard !syncGuard.isSuppressed(windowID: windowID),
              axFrame.width >= 100,
              axFrame.height >= 100,
              displays.contains(where: { !$0.axFrame.intersection(axFrame).isNull }),
              let group = group(containing: windowID),
              group.activeWindowID == windowID else {
            return
        }

        let previousFrame = group.canonicalAXFrame
        let sizeChanged = abs(previousFrame.width - axFrame.width) > 0.5
            || abs(previousFrame.height - axFrame.height) > 0.5

        group.canonicalAXFrame = axFrame
        if let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: axFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        ) {
            presenter.updatePanelFrame(for: group.id, appKitFrame: placement.panelAppKitFrame)
        }
        moveVisibleBackgroundSiblingsLive(in: group, to: axFrame, sizeChanged: sizeChanged)
        scheduleDeferredBackgroundSync(for: group.id)
    }

    func handleWindowTitleChanged(windowID: CGWindowID, title: String) {
        guard let group = group(containing: windowID) else { return }
        if group.updateTab(windowID: windowID, title: title) {
            refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        }
    }

    func handleWindowFocused(windowID: CGWindowID) {
        let onScreen = windowCatalog.currentOnScreenZOrder()
        if let group = group(containing: windowID) {
            if group.activeWindowID != windowID {
                if let tab = group.tabs.first(where: { $0.windowID == windowID }) {
                    hiddenByLedgePIDs.remove(tab.pid)
                }
                group.selectTab(windowID: windowID)
                if let axFrame = windowCatalog.axWindow(for: windowID)?.axFrame,
                   !framesApproximatelyEqual(axFrame, group.canonicalAXFrame) {
                    applyFrame(group.canonicalAXFrame, to: windowID)
                }
                reconcileInactiveAppVisibility()
            } else {
                reconcileActiveWindowFrameIfNeeded(for: group, onScreenWindows: onScreen)
            }
            refreshPanel(for: group, onScreenWindows: onScreen)
        } else {
            if !hiddenByLedgePIDs.isEmpty {
                reconcileInactiveAppVisibility()
            }
            refreshAllPanels()
        }
    }

    /// Returns `true` if `pid` owns at least one inactive, non-minimized, non-fullscreen tab in any group.
    func hasInactiveTab(for pid: pid_t) -> Bool {
        groups.contains { group in
            group.tabs.contains {
                $0.pid == pid
                    && $0.windowID != group.activeWindowID
                    && !$0.isMinimized
                    && !$0.isFullScreen
            }
        }
    }

    /// Handles an external unhide or activation (e.g. `⌘Tab`, Dock click, or Mission Control)
    /// for any application owning a grouped tab:
    /// 1. If the app was previously hidden by Ledge and owns no ungrouped windows, switches to
    ///    its grouped tab immediately (preferring its focused window if known).
    /// 2. If the app was not hidden by Ledge (e.g. multi-window app or app with helper windows)
    ///    or now owns an ungrouped window:
    ///    - Switches any group whose inactive tab is the app's focused/main window.
    ///    - Updates any group where Dock activation raised an inactive tab of `pid` on-screen
    ///      strictly in front of the group's active window, without stealing focus from another
    ///      focused window of `pid`.
    @discardableResult
    func handleApplicationExternallyUnhiddenOrActivated(pid: pid_t) -> Bool {
        let ownsAnyGroupedTab = groups.contains { group in
            group.tabs.contains { $0.pid == pid }
        }
        guard ownsAnyGroupedTab || hiddenByLedgePIDs.contains(pid) else {
            return false
        }

        let wasHiddenByLedge = hiddenByLedgePIDs.contains(pid)
        let groupedWindowIDsForPID = Set(
            groups.flatMap(\.tabs)
                .filter { $0.pid == pid }
                .map(\.windowID)
        )
        let focusedWindowID = windowCatalog.focusedWindowID(for: pid)

        if wasHiddenByLedge {
            if !hasAnyUngroupedWindow(for: pid, groupedWindowIDs: groupedWindowIDsForPID) {
                if let focusedWindowID,
                   let focusedGroup = group(containing: focusedWindowID),
                   focusedGroup.activeWindowID != focusedWindowID,
                   focusedGroup.tabs.contains(where: {
                       $0.windowID == focusedWindowID && $0.pid == pid && !$0.isMinimized && !$0.isFullScreen
                   }) {
                    switchTab(in: focusedGroup.id, to: focusedWindowID)
                    return true
                }

                for group in groups {
                    if let inactiveTab = group.tabs.first(where: {
                        $0.pid == pid && $0.windowID != group.activeWindowID
                    }) {
                        switchTab(in: group.id, to: inactiveTab.windowID)
                        return true
                    }
                }

                unhideIfHiddenByLedge(pid: pid)
                return false
            }

            // App now owns an ungrouped window; unhide it so the new window is visible,
            // then still inspect whether one of its grouped tabs came to the foreground.
            unhideIfHiddenByLedge(pid: pid)
        }

        var didSwitchAnyGroup = false
        var handledGroupIDs = Set<UUID>()
        let onScreen = windowCatalog.currentOnScreenZOrder()

        if let focusedWindowID,
           let focusedGroup = group(containing: focusedWindowID),
           focusedGroup.tabs.contains(where: {
               $0.windowID == focusedWindowID && $0.pid == pid && !$0.isMinimized && !$0.isFullScreen
           }) {
            if focusedGroup.activeWindowID != focusedWindowID {
                selectExternallyForegroundedTab(
                    windowID: focusedWindowID,
                    in: focusedGroup,
                    onScreenWindows: onScreen
                )
                didSwitchAnyGroup = true
            }
            handledGroupIDs.insert(focusedGroup.id)
        }

        for group in groups where !handledGroupIDs.contains(group.id) {
            let activeZ = onScreen[group.activeWindowID]
            let foregroundCandidate = group.tabs
                .filter {
                    $0.pid == pid
                        && !$0.isMinimized
                        && !$0.isFullScreen
                }
                .compactMap { tab -> (TabItem, Int)? in
                    guard let z = onScreen[tab.windowID] else { return nil }
                    return (tab, z)
                }
                .min { $0.1 < $1.1 }

            guard let (frontTab, frontZ) = foregroundCandidate,
                  frontTab.windowID != group.activeWindowID else {
                continue
            }

            let isInFrontOfActive = activeZ.map { frontZ < $0 } ?? true
            if isInFrontOfActive {
                selectExternallyForegroundedTab(
                    windowID: frontTab.windowID,
                    in: group,
                    onScreenWindows: onScreen
                )
                didSwitchAnyGroup = true
            }
        }

        return didSwitchAnyGroup
    }

    private func selectExternallyForegroundedTab(
        windowID: CGWindowID,
        in group: TabGroup,
        onScreenWindows: [CGWindowID: Int]
    ) {
        if let tab = group.tabs.first(where: { $0.windowID == windowID }) {
            hiddenByLedgePIDs.remove(tab.pid)
        }
        group.selectTab(windowID: windowID)
        if let axWindow = windowCatalog.axWindow(for: windowID),
           !framesApproximatelyEqual(axWindow.axFrame, group.canonicalAXFrame) {
            applyFrame(group.canonicalAXFrame, to: windowID)
        }
        reconcileInactiveAppVisibility()
        refreshPanel(
            for: group,
            onScreenWindows: onScreenWindows,
            assumeActiveVisible: true
        )
    }

    /// Reconciles visibility whenever an application opens a new window so any app previously
    /// hidden by Ledge is immediately unhidden if it now has an ungrouped window.
    func handleWindowCreated(pid: pid_t) {
        guard hiddenByLedgePIDs.contains(pid) else { return }
        reconcileInactiveAppVisibility()
    }

    /// Handles minimize and deminiaturize transitions, optionally synchronizing all sibling tabs.
    func handleWindowMinimized(windowID: CGWindowID, isMinimized: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        minimizeSuppressions = minimizeSuppressions.filter { $0.value.deadline > now }

        if let suppression = minimizeSuppressions[windowID] {
            if suppression.suppressedIsMinimized == isMinimized {
                return
            }
            minimizeSuppressions.removeValue(forKey: windowID)
        }

        guard let group = group(containing: windowID) else {
            return
        }

        group.updateTab(windowID: windowID, isMinimized: isMinimized)

        if settings.syncMinimizeForGroup {
            if isMinimized && group.activeWindowID == windowID {
                for sibling in group.tabs where sibling.windowID != windowID && !sibling.isMinimized {
                    minimizeSuppressions[sibling.windowID] = MinimizeSuppression(
                        suppressedIsMinimized: true,
                        deadline: now + Self.minimizeSuppressionDuration
                    )
                    group.updateTab(windowID: sibling.windowID, isMinimized: true)
                    if !hiddenByLedgePIDs.contains(sibling.pid) {
                        windowCatalog.axWindow(for: sibling.windowID)?.setMinimized(true)
                    }
                }
            } else if !isMinimized {
                if let restoredTab = group.tabs.first(where: { $0.windowID == windowID }) {
                    unhideIfHiddenByLedge(pid: restoredTab.pid)
                }
                for sibling in group.tabs where sibling.windowID != windowID && sibling.isMinimized {
                    minimizeSuppressions[sibling.windowID] = MinimizeSuppression(
                        suppressedIsMinimized: false,
                        deadline: now + Self.minimizeSuppressionDuration
                    )
                    group.updateTab(windowID: sibling.windowID, isMinimized: false)
                    windowCatalog.axWindow(for: sibling.windowID)?.setMinimized(false)
                    applyFrame(group.canonicalAXFrame, to: sibling.windowID)
                }
                group.selectTab(windowID: windowID)
                applyFrame(group.canonicalAXFrame, to: windowID)
                windowCatalog.axWindow(for: windowID)?.raiseAndActivate()
                reconcileInactiveAppVisibility()
            }
        }

        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
    }

    func handleWindowFullScreenChanged(windowID: CGWindowID, isFullScreen: Bool) {
        guard let group = group(containing: windowID) else { return }
        group.updateTab(windowID: windowID, isFullScreen: isFullScreen)
        if isFullScreen {
            detachWindow(windowID, nudgeOffset: .zero)
        } else {
            refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        }
    }

    func handleWindowDestroyed(windowID: CGWindowID) {
        closeVerificationTasks.removeValue(forKey: windowID)?.cancel()
        guard let group = group(containing: windowID) else { return }
        let wasActive = group.activeWindowID == windowID
        liveWindowMover.cancel(windowID: windowID)
        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)
        finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActive)
    }

    func handleApplicationTerminated(pid: pid_t) {
        hiddenByLedgePIDs.remove(pid)
        let affectedGroups = groups.filter { group in
            group.tabs.contains { $0.pid == pid }
        }

        for group in affectedGroups {
            let removedIDs = group.tabs.filter { $0.pid == pid }.map(\.windowID)
            let wasActiveRemoved = removedIDs.contains(group.activeWindowID)
            for windowID in removedIDs {
                liveWindowMover.cancel(windowID: windowID)
                group.removeTab(windowID: windowID)
                syncGuard.clear(windowID: windowID)
                minimizeSuppressions.removeValue(forKey: windowID)
            }
            finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActiveRemoved)
        }
    }

    func handleActiveSpaceOrDisplayChanged(
        reconcileFrames: Bool = true,
        allowCrossSpaceMove: Bool = true
    ) {
        let onScreen = windowCatalog.currentOnScreenZOrder()
        if reconcileFrames {
            reconcileActiveWindowFramesFromLiveBounds(onScreenWindows: onScreen)
        }
        refreshAllPanels(allowCrossSpaceMove: allowCrossSpaceMove)
    }

    /// Reconciles each on-screen group's `canonicalAXFrame` against its active window's live
    /// WindowServer bounds so Space switches, window tiling, display changes, or missed AX move
    /// notifications can never leave a floating tab shelf misaligned with its window.
    func reconcileActiveWindowFramesFromLiveBounds(
        onScreenWindows: [CGWindowID: Int]? = nil
    ) {
        guard !settings.isPaused else { return }
        let onScreen = onScreenWindows ?? windowCatalog.currentOnScreenZOrder()
        for group in groups {
            reconcileActiveWindowFrameIfNeeded(for: group, onScreenWindows: onScreen)
        }
    }

    private func reconcileActiveWindowFrameIfNeeded(
        for group: TabGroup,
        onScreenWindows: [CGWindowID: Int]
    ) {
        guard !settings.isPaused,
              shelfDragStartFrames[group.id] == nil,
              deferredSyncTasks[group.id] == nil,
              let activeTab = group.activeTab,
              !activeTab.isMinimized,
              !activeTab.isFullScreen,
              !hiddenByLedgePIDs.contains(activeTab.pid),
              onScreenWindows[activeTab.windowID] != nil else {
            return
        }

        syncGuard.purgeExpired()
        guard !syncGuard.isSuppressed(windowID: activeTab.windowID) else { return }

        let displays = displayMetricsProvider()
        guard !displays.isEmpty,
              let liveFrame = windowCatalog.liveWindowServerAXFrame(for: activeTab.windowID),
              isSubstantiallyOnDisplays(liveFrame, displays: displays) else {
            return
        }

        if !framesApproximatelyEqual(liveFrame, group.canonicalAXFrame, tolerance: 1.5) {
            group.canonicalAXFrame = liveFrame
            enforceTopClearanceIfNeeded(for: group)
            syncBackgroundWindows(in: group)
        }
    }

    private func isSubstantiallyOnDisplays(_ axFrame: CGRect, displays: [DisplayMetrics]) -> Bool {
        guard axFrame.width >= 100, axFrame.height >= 100 else { return false }
        let totalArea = axFrame.width * axFrame.height
        var visibleArea: CGFloat = 0
        for display in displays {
            let intersection = display.axFrame.intersection(axFrame)
            if !intersection.isNull {
                visibleArea += intersection.width * intersection.height
            }
        }
        return visibleArea >= totalArea * 0.5
    }

    /// Immediately flushes any pending deferred background sync (called on mouse-up)
    /// and clamps the settled window below the menu-bar tab shelf clearance band if needed.
    func flushDeferredSync(for groupID: UUID) {
        cancelDeferredSync(for: groupID)
        guard let group = group(id: groupID) else { return }
        for tab in group.tabs {
            liveWindowMover.cancel(windowID: tab.windowID)
        }
        enforceTopClearanceIfNeeded(for: group)
        syncBackgroundWindows(in: group)
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
    }

    // MARK: - Direct Shelf Window Dragging

    /// Begins moving an entire tab group directly from its floating tab shelf.
    func beginShelfDrag(for groupID: UUID) {
        guard let group = group(id: groupID) else { return }
        cancelDeferredSync(for: groupID)
        shelfDragStartFrames[groupID] = group.canonicalAXFrame
        shelfDragDisplays[groupID] = displayMetricsProvider()
        windowCatalog.axWindow(for: group.activeWindowID)?.raiseAndActivate()
    }

    /// Translates the active window, floating shelf, and any visible sibling windows smoothly
    /// while dragging from the tab shelf, clamping against the menu-bar clearance band.
    func updateShelfDrag(for groupID: UUID, deltaAX: CGSize) {
        guard let group = group(id: groupID),
              let startFrame = shelfDragStartFrames[groupID] else {
            return
        }

        let proposedFrame = startFrame.offsetBy(dx: deltaAX.width, dy: deltaAX.height)
        let displays = shelfDragDisplays[groupID] ?? displayMetricsProvider()
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: proposedFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        )
        let clampedFrame = placement?.adjustedWindowAXFrame ?? proposedFrame

        let previousFrame = group.canonicalAXFrame
        guard !framesApproximatelyEqual(previousFrame, clampedFrame, tolerance: 0.25) else {
            return
        }

        let sizeChanged = abs(previousFrame.width - clampedFrame.width) > 0.5
            || abs(previousFrame.height - clampedFrame.height) > 0.5
        group.canonicalAXFrame = clampedFrame

        // Update the floating tab shelf first with zero IPC/SwiftUI overhead so it sticks 1:1 to the cursor.
        if let placement {
            presenter.updatePanelFrame(for: group.id, appKitFrame: placement.panelAppKitFrame)
        }

        // Move the active window and any visible siblings concurrently off the main actor.
        enqueueLiveMove(for: group.activeWindowID, to: clampedFrame, sizeChanged: sizeChanged)
        moveVisibleBackgroundSiblingsLive(in: group, to: clampedFrame, sizeChanged: sizeChanged)
    }

    /// Completes a shelf-initiated drag and synchronizes all windows to the final settled frame.
    func endShelfDrag(for groupID: UUID) {
        shelfDragStartFrames.removeValue(forKey: groupID)
        shelfDragDisplays.removeValue(forKey: groupID)
        guard let group = group(id: groupID) else { return }
        for tab in group.tabs {
            liveWindowMover.cancel(windowID: tab.windowID)
        }
        enforceTopClearanceIfNeeded(for: group)
        applyFrame(group.canonicalAXFrame, to: group.activeWindowID)
        syncBackgroundWindows(in: group)
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
    }

    // MARK: - Private Synchronization Helpers

    private func removeWindowSilently(_ windowID: CGWindowID) {
        guard let existingGroup = group(containing: windowID) else { return }
        liveWindowMover.cancel(windowID: windowID)
        existingGroup.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)
        finalizeGroupAfterRemoval(existingGroup, raiseNewActiveIfNeeded: false)
    }

    private func finalizeGroupAfterRemoval(_ group: TabGroup, raiseNewActiveIfNeeded: Bool) {
        if group.shouldDissolve {
            ungroupAll(in: group.id)
            return
        }

        var unhidNewActive = false
        if raiseNewActiveIfNeeded, group.activeWindowID != 0 {
            if let newActiveTab = group.activeTab {
                if hiddenByLedgePIDs.contains(newActiveTab.pid) {
                    applyFrame(group.canonicalAXFrame, to: newActiveTab.windowID)
                    unhideIfHiddenByLedge(pid: newActiveTab.pid)
                    unhidNewActive = true
                }
            }
            applyFrame(group.canonicalAXFrame, to: group.activeWindowID)
            windowCatalog.axWindow(for: group.activeWindowID)?.raiseAndActivate()
        }

        reconcileInactiveAppVisibility()
        refreshPanel(
            for: group,
            onScreenWindows: windowCatalog.currentOnScreenZOrder(),
            assumeActiveVisible: unhidNewActive
        )
    }

    /// Ensures a settled grouped window leaves room below the display's menu bar for its tab shelf,
    /// nudging (or slightly shrinking) the active window downward if it encroached on the shelf band.
    private func enforceTopClearanceIfNeeded(for group: TabGroup) {
        let displays = displayMetricsProvider()
        guard let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: group.canonicalAXFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        ),
        let adjustedFrame = placement.adjustedWindowAXFrame else {
            return
        }

        if !framesApproximatelyEqual(group.canonicalAXFrame, adjustedFrame, tolerance: 0.5) {
            group.canonicalAXFrame = adjustedFrame
            applyFrame(adjustedFrame, to: group.activeWindowID)
        }
    }

    private func syncBackgroundWindows(in group: TabGroup) {
        for tab in group.tabs where tab.windowID != group.activeWindowID {
            guard !tab.isMinimized,
                  !tab.isFullScreen,
                  !hiddenByLedgePIDs.contains(tab.pid) else {
                continue
            }
            applyFrame(group.canonicalAXFrame, to: tab.windowID)
        }
    }

    private func moveVisibleBackgroundSiblingsLive(
        in group: TabGroup,
        to axFrame: CGRect,
        sizeChanged: Bool
    ) {
        for tab in group.tabs where tab.windowID != group.activeWindowID {
            guard !tab.isMinimized,
                  !tab.isFullScreen,
                  !hiddenByLedgePIDs.contains(tab.pid) else {
                continue
            }
            enqueueLiveMove(for: tab.windowID, to: axFrame, sizeChanged: sizeChanged)
        }
    }

    private func enqueueLiveMove(
        for windowID: CGWindowID,
        to axFrame: CGRect,
        sizeChanged: Bool
    ) {
        syncGuard.markProgrammaticWrite(
            for: windowID,
            duration: Self.programmaticSuppressionDuration
        )
        guard let axWindow = windowCatalog.axWindow(for: windowID) else { return }
        if sizeChanged {
            liveWindowMover.enqueueFrame(axFrame, for: windowID, axWindow: axWindow)
        } else {
            liveWindowMover.enqueuePosition(axFrame.origin, for: windowID, axWindow: axWindow)
        }
    }

    private func applyFrame(_ axFrame: CGRect, to windowID: CGWindowID) {
        syncGuard.markProgrammaticWrite(
            for: windowID,
            duration: Self.programmaticSuppressionDuration
        )
        windowCatalog.axWindow(for: windowID)?.setFrame(axFrame)
    }

    /// Reconciles which inactive tab applications should be hidden vs. visible:
    /// - Hides any PID that only owns inactive tabs (and has no visible ungrouped windows).
    /// - Unhides any previously hidden PID that is no longer eligible (e.g. became active,
    ///   ungrouped, or detached).
    private func reconcileInactiveAppVisibility() {
        guard !settings.isPaused else { return }

        // 1. Unhide any previously hidden PID that should no longer be hidden.
        for pid in Array(hiddenByLedgePIDs) where !canSafelyHide(pid: pid) {
            unhideIfHiddenByLedge(pid: pid)
        }

        // 2. Hide any inactive-only PID that can be safely hidden so it never lingers during drags.
        var candidatePIDs = Set<pid_t>()
        for group in groups {
            for tab in group.tabs where tab.windowID != group.activeWindowID {
                candidatePIDs.insert(tab.pid)
            }
        }

        for pid in candidatePIDs where !hiddenByLedgePIDs.contains(pid) && canSafelyHide(pid: pid) {
            if visibilityController.hideApplication(pid: pid) {
                hiddenByLedgePIDs.insert(pid)
            }
        }
    }

    private func unhideIfHiddenByLedge(pid: pid_t) {
        guard hiddenByLedgePIDs.remove(pid) != nil else { return }
        recentlyUnhiddenDeadlines[pid] = ProcessInfo.processInfo.systemUptime + Self.postUnhideGraceDuration
        visibilityController.unhideApplication(pid: pid)
        schedulePostUnhideRefresh()
    }

    private func schedulePostUnhideRefresh() {
        postUnhideRefreshTask?.cancel()
        postUnhideRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            self.windowCatalog.refreshAllWindows()
            self.refreshAllPanels()
        }
    }

    private func canSafelyHide(pid: pid_t) -> Bool {
        // Never hide an app that owns the active tab of any group.
        for group in groups {
            if let activeTab = group.activeTab, activeTab.pid == pid {
                return false
            }
        }

        // Must own at least one non-minimized, non-fullscreen inactive tab.
        let groupedTabsForPID = groups
            .flatMap(\.tabs)
            .filter { $0.pid == pid }
        guard groupedTabsForPID.contains(where: { !$0.isMinimized && !$0.isFullScreen }) else {
            return false
        }

        // Never hide an app if it owns ANY ungrouped window anywhere (current Space,
        // another virtual desktop, full-screen Space, minimized, or newly created).
        let groupedWindowIDsForPID = Set(groupedTabsForPID.map(\.windowID))
        return !hasAnyUngroupedWindow(for: pid, groupedWindowIDs: groupedWindowIDsForPID)
    }

    private func hasAnyUngroupedWindow(
        for pid: pid_t,
        groupedWindowIDs: Set<CGWindowID>
    ) -> Bool {
        let hasCatalogUngroupedWindow = windowCatalog.windows.contains { snapshot in
            snapshot.pid == pid && !groupedWindowIDs.contains(snapshot.windowID)
        }
        if hasCatalogUngroupedWindow {
            return true
        }

        // Verify live against WindowServer across all Spaces; fail safe if unavailable.
        guard let liveIDs = windowCatalog.liveWindowIDs(for: pid) else {
            return true
        }
        return liveIDs.contains { !groupedWindowIDs.contains($0) }
    }

    private func scheduleDeferredBackgroundSync(for groupID: UUID) {
        cancelDeferredSync(for: groupID)
        deferredSyncTasks[groupID] = Task { [weak self] in
            try? await Task.sleep(for: Self.deferredSyncDelay)
            guard !Task.isCancelled, let self, let group = self.group(id: groupID) else {
                return
            }
            self.deferredSyncTasks.removeValue(forKey: groupID)
            self.enforceTopClearanceIfNeeded(for: group)
            self.syncBackgroundWindows(in: group)
            self.refreshPanel(for: group, onScreenWindows: self.windowCatalog.currentOnScreenZOrder())
        }
    }

    private func cancelDeferredSync(for groupID: UUID) {
        deferredSyncTasks.removeValue(forKey: groupID)?.cancel()
    }

    private func refreshPanel(
        for group: TabGroup,
        onScreenWindows: [CGWindowID: Int],
        assumeActiveVisible: Bool = false,
        allowCrossSpaceMove: Bool = true
    ) {
        let displays = displayMetricsProvider()
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: group.canonicalAXFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        )

        let activeTab = group.activeTab
        let isActiveVisible = !settings.isPaused
            && activeTab != nil
            && !(activeTab?.isMinimized ?? true)
            && !(activeTab?.isFullScreen ?? true)
            && (assumeActiveVisible || onScreenWindows[group.activeWindowID] != nil)

        presenter.syncPanel(
            for: group,
            placement: placement,
            shouldShow: isActiveVisible,
            allowCrossSpaceMove: allowCrossSpaceMove,
            actions: makeActions(for: group)
        )
    }

    private func makeActions(for group: TabGroup) -> TabBarActions {
        let groupID = group.id
        return TabBarActions(
            onSelectTab: { [weak self] windowID in
                self?.switchTab(in: groupID, to: windowID)
            },
            onDetachTab: { [weak self] windowID in
                self?.detachWindow(windowID)
            },
            onDetachTabAtAXPoint: { [weak self] windowID, axPoint in
                self?.detachWindow(windowID, toAXDropPoint: axPoint)
            },
            onReorderTab: { [weak self] windowID, destinationIndex in
                self?.reorderTab(in: groupID, windowID: windowID, toIndex: destinationIndex)
            },
            onCloseTab: { [weak self] windowID in
                self?.closeTab(windowID)
            },
            onAddWindow: { [weak self] windowID in
                self?.addWindow(windowID, to: groupID, activate: true)
            },
            onSaveProfile: { [weak self] in
                self?.saveGroupProfile(for: groupID)
            },
            onUngroupAll: { [weak self] in
                self?.ungroupAll(in: groupID)
            },
            onBeginGroupDrag: { [weak self] in
                self?.beginShelfDrag(for: groupID)
            },
            onUpdateGroupDrag: { [weak self] deltaAX in
                self?.updateShelfDrag(for: groupID, deltaAX: deltaAX)
            },
            onEndGroupDrag: { [weak self] in
                self?.endShelfDrag(for: groupID)
            },
            ungroupedWindows: { [weak self] in
                self?.ungroupedWindows() ?? []
            }
        )
    }

    private func framesApproximatelyEqual(_ lhs: CGRect?, _ rhs: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        guard let lhs else { return false }
        return abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.size.width - rhs.size.width) <= tolerance
            && abs(lhs.size.height - rhs.size.height) <= tolerance
    }
}
