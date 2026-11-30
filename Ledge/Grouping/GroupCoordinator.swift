import AppKit
import CoreGraphics
import Foundation
import Observation

/// Coordinates all active `TabGroup`s, deferred background window synchronization,
/// Accessibility feedback-loop suppression, synchronized minimize/restore, and floating shelves.
@Observable
@MainActor
final class GroupCoordinator {
    /// Delay after live move/resize notifications settle before syncing background windows.
    private static let deferredSyncDelay: Duration = .milliseconds(180)
    /// Duration to suppress echoing AX notifications after Ledge sets a window frame.
    private static let programmaticSuppressionDuration: TimeInterval = 0.25
    /// Duration to suppress echoing minimize/deminiaturize notifications during group sync.
    private static let minimizeSuppressionDuration: TimeInterval = 0.50

    private(set) var groups: [TabGroup] = []

    private let windowCatalog: WindowCatalog
    private let settings: LedgeSettings
    private let presenter: any TabBarPresenting
    private let displayMetricsProvider: @MainActor () -> [DisplayMetrics]

    private struct MinimizeSuppression {
        let suppressedIsMinimized: Bool
        let deadline: TimeInterval
    }

    private var syncGuard = GeometrySyncGuard()
    private var minimizeSuppressions: [CGWindowID: MinimizeSuppression] = [:]
    private var deferredSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var shelfDragStartFrames: [UUID: CGRect] = [:]

    var isShelfDragActive: Bool {
        !shelfDragStartFrames.isEmpty
    }

    init(
        windowCatalog: WindowCatalog,
        settings: LedgeSettings,
        presenter: (any TabBarPresenting)? = nil,
        displayMetricsProvider: (@MainActor () -> [DisplayMetrics])? = nil
    ) {
        self.windowCatalog = windowCatalog
        self.settings = settings
        self.presenter = presenter ?? TabBarPanelController()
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
                candidates.append(
                    DragDropCandidate(
                        targetWindowID: snapshot.windowID,
                        targetGroupID: nil,
                        targetTabCount: 1,
                        windowAXFrame: snapshot.axFrame,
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

        windowCatalog.axWindow(for: preferredActiveID)?.raiseAndActivate()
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
                windowCatalog.axWindow(for: draggedWindowID)?.raiseAndActivate()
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
            windowCatalog.axWindow(for: windowID)?.raiseAndActivate()
        }
        refreshPanel(for: targetGroup, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        return true
    }

    /// Switches the active tab in `groupID`, synchronizing its frame before raising it.
    func switchTab(in groupID: UUID, to windowID: CGWindowID) {
        guard let group = group(id: groupID),
              group.contains(windowID: windowID) else {
            return
        }

        if let axWindow = windowCatalog.axWindow(for: windowID) {
            let currentFrame = axWindow.axFrame
            if currentFrame == nil || !framesApproximatelyEqual(currentFrame, group.canonicalAXFrame) {
                applyFrame(group.canonicalAXFrame, to: windowID)
            }
            axWindow.raiseAndActivate()
        }

        group.selectTab(windowID: windowID)
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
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
        guard let group = group(containing: windowID) else { return }
        let wasActive = group.activeWindowID == windowID
        let originFrame = group.canonicalAXFrame

        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)

        if nudgeOffset != .zero {
            let nudgedFrame = originFrame.offsetBy(dx: nudgeOffset.x, dy: nudgeOffset.y)
            applyFrame(nudgedFrame, to: windowID)
        }
        windowCatalog.axWindow(for: windowID)?.raiseAndActivate()

        finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActive)
    }

    /// Detaches a window torn off the tab shelf and places its top-center near `dropAXPoint`.
    func detachWindow(_ windowID: CGWindowID, toAXDropPoint dropAXPoint: CGPoint) {
        guard let group = group(containing: windowID) else { return }
        let wasActive = group.activeWindowID == windowID
        let size = group.canonicalAXFrame.size

        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)

        let targetOrigin = CGPoint(
            x: dropAXPoint.x - size.width * 0.5,
            y: dropAXPoint.y - 16
        )
        applyFrame(CGRect(origin: targetOrigin, size: size), to: windowID)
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

    /// Closes a grouped window via its Accessibility close button.
    func closeTab(_ windowID: CGWindowID) {
        let status = windowCatalog.axWindow(for: windowID)?.close()
        if status == nil || status == .invalidUIElement {
            handleWindowDestroyed(windowID: windowID)
        }
    }

    /// Dissolves a single group without closing any of its windows.
    func ungroupAll(in groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let group = groups.remove(at: index)
        cancelDeferredSync(for: group.id)
        for tab in group.tabs {
            syncGuard.clear(windowID: tab.windowID)
            minimizeSuppressions.removeValue(forKey: tab.windowID)
        }
        presenter.removePanel(for: group.id)
    }

    /// Dissolves all groups and tears down all floating tab shelves.
    func dissolveAllGroups() {
        for groupID in Array(deferredSyncTasks.keys) {
            cancelDeferredSync(for: groupID)
        }
        groups.removeAll()
        syncGuard.clearAll()
        minimizeSuppressions.removeAll()
        presenter.removeAllPanels()
    }

    /// Hides all floating shelves without dissolving group membership (e.g. while paused).
    func hideAllPanels() {
        for group in groups {
            presenter.syncPanel(
                for: group,
                placement: nil,
                shouldShow: false,
                actions: makeActions(for: group)
            )
        }
    }

    /// Recomputes placement and z-order visibility for all active group panels.
    func refreshAllPanels() {
        let onScreen = windowCatalog.currentOnScreenZOrder()
        for group in groups {
            refreshPanel(for: group, onScreenWindows: onScreen)
        }
    }

    // MARK: - Live AX & Drag Event Handling

    /// Fast-path frame update driven by `DragMonitor` while the user is actively holding
    /// and dragging/resizing a grouped window.
    func handleLiveDragFrameUpdate(windowID: CGWindowID, axFrame: CGRect) {
        syncGuard.purgeExpired()
        guard !syncGuard.isSuppressed(windowID: windowID),
              let group = group(containing: windowID),
              group.activeWindowID == windowID else {
            return
        }

        if !framesApproximatelyEqual(group.canonicalAXFrame, axFrame, tolerance: 0.5) {
            group.canonicalAXFrame = axFrame
            cancelDeferredSync(for: group.id)
            refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        }
    }

    /// Handles a move or resize notification from `AXObserver`.
    func handleWindowMovedOrResized(windowID: CGWindowID, axFrame: CGRect) {
        syncGuard.purgeExpired()
        guard !syncGuard.isSuppressed(windowID: windowID),
              let group = group(containing: windowID),
              group.activeWindowID == windowID else {
            return
        }

        group.canonicalAXFrame = axFrame
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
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
                group.selectTab(windowID: windowID)
                if let axFrame = windowCatalog.axWindow(for: windowID)?.axFrame,
                   !framesApproximatelyEqual(axFrame, group.canonicalAXFrame) {
                    applyFrame(group.canonicalAXFrame, to: windowID)
                }
            }
            refreshPanel(for: group, onScreenWindows: onScreen)
        } else {
            refreshAllPanels()
        }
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
                    windowCatalog.axWindow(for: sibling.windowID)?.setMinimized(true)
                }
            } else if !isMinimized {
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
        guard let group = group(containing: windowID) else { return }
        let wasActive = group.activeWindowID == windowID
        group.removeTab(windowID: windowID)
        syncGuard.clear(windowID: windowID)
        minimizeSuppressions.removeValue(forKey: windowID)
        finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActive)
    }

    func handleApplicationTerminated(pid: pid_t) {
        let affectedGroups = groups.filter { group in
            group.tabs.contains { $0.pid == pid }
        }

        for group in affectedGroups {
            let removedIDs = group.tabs.filter { $0.pid == pid }.map(\.windowID)
            let wasActiveRemoved = removedIDs.contains(group.activeWindowID)
            for windowID in removedIDs {
                group.removeTab(windowID: windowID)
                syncGuard.clear(windowID: windowID)
                minimizeSuppressions.removeValue(forKey: windowID)
            }
            finalizeGroupAfterRemoval(group, raiseNewActiveIfNeeded: wasActiveRemoved)
        }
    }

    func handleActiveSpaceOrDisplayChanged() {
        refreshAllPanels()
    }

    /// Immediately flushes any pending deferred background sync (called on mouse-up)
    /// and clamps the settled window below the menu-bar tab shelf clearance band if needed.
    func flushDeferredSync(for groupID: UUID) {
        cancelDeferredSync(for: groupID)
        guard let group = group(id: groupID) else { return }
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
        windowCatalog.axWindow(for: group.activeWindowID)?.raiseAndActivate()
    }

    /// Translates the active window and floating shelf while dragging from the tab shelf,
    /// clamping against the display's menu-bar clearance band so the shelf never overlaps the window.
    func updateShelfDrag(for groupID: UUID, deltaAX: CGSize) {
        guard let group = group(id: groupID),
              let startFrame = shelfDragStartFrames[groupID] else {
            return
        }

        let proposedFrame = startFrame.offsetBy(dx: deltaAX.width, dy: deltaAX.height)
        let displays = displayMetricsProvider()
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: proposedFrame,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            displays: displays
        )
        let clampedFrame = placement?.adjustedWindowAXFrame ?? proposedFrame

        if !framesApproximatelyEqual(group.canonicalAXFrame, clampedFrame, tolerance: 0.5) {
            group.canonicalAXFrame = clampedFrame
            applyFrame(clampedFrame, to: group.activeWindowID)
            refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
        }
    }

    /// Completes a shelf-initiated drag and synchronizes all background tabs to the final frame.
    func endShelfDrag(for groupID: UUID) {
        shelfDragStartFrames.removeValue(forKey: groupID)
        guard let group = group(id: groupID) else { return }
        enforceTopClearanceIfNeeded(for: group)
        syncBackgroundWindows(in: group)
        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
    }

    // MARK: - Private Synchronization Helpers

    private func removeWindowSilently(_ windowID: CGWindowID) {
        guard let existingGroup = group(containing: windowID) else { return }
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

        if raiseNewActiveIfNeeded, group.activeWindowID != 0 {
            applyFrame(group.canonicalAXFrame, to: group.activeWindowID)
            windowCatalog.axWindow(for: group.activeWindowID)?.raiseAndActivate()
        }

        refreshPanel(for: group, onScreenWindows: windowCatalog.currentOnScreenZOrder())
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
            guard !tab.isMinimized, !tab.isFullScreen else { continue }
            applyFrame(group.canonicalAXFrame, to: tab.windowID)
        }
    }

    private func applyFrame(_ axFrame: CGRect, to windowID: CGWindowID) {
        syncGuard.markProgrammaticWrite(
            for: windowID,
            duration: Self.programmaticSuppressionDuration
        )
        windowCatalog.axWindow(for: windowID)?.setFrame(axFrame)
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
        onScreenWindows: [CGWindowID: Int]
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
            && onScreenWindows[group.activeWindowID] != nil

        presenter.syncPanel(
            for: group,
            placement: placement,
            shouldShow: isActiveVisible,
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
