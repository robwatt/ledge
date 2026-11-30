import AppKit
import Foundation
import Observation

/// Central application coordinator connecting user settings, Accessibility permissions,
/// live window discovery, AX event observation, tab grouping, Drag-to-Group, global hotkeys,
/// app exclusions, and saved group profiles.
@Observable
@MainActor
final class AppCoordinator {
    private struct ActiveDragSession {
        let windowID: CGWindowID
        let initialAXFrame: CGRect
        var lastSeenAXFrame: CGRect
        var isMovingWindow: Bool
        var didFrameChange: Bool
        var lastCursorAXPoint: CGPoint
        var lastOptionPressed: Bool
    }

    let settings: LedgeSettings
    let permissions: PermissionsManager
    let windowCatalog: WindowCatalog
    let groupCoordinator: GroupCoordinator

    private let observerManager: AXObserverManager
    private let dragMonitor: DragMonitor
    private let hotKeyManager: HotKeyManager
    private let dropZonePresenter: any DropZonePresenting

    private var dragEngine = DragToGroupEngine()
    private var activeDragSession: ActiveDragSession?
    private var dwellTimerTask: Task<Void, Never>?

    private var eventLoopTask: Task<Void, Never>?
    private var dragLoopTask: Task<Void, Never>?
    private var hotKeyLoopTask: Task<Void, Never>?
    private var screenParametersTask: Task<Void, Never>?
    private var initialRefreshRetryTask: Task<Void, Never>?
    private var spaceChangeRefreshTask: Task<Void, Never>?

    private(set) var isEngineActive = false
    private(set) var isLaunchingProfile = false
    private(set) var recentEventCount = 0

    init(
        settings: LedgeSettings? = nil,
        permissions: PermissionsManager? = nil,
        windowCatalog: WindowCatalog? = nil,
        observerManager: AXObserverManager? = nil,
        groupCoordinator: GroupCoordinator? = nil,
        dragMonitor: DragMonitor? = nil,
        hotKeyManager: HotKeyManager? = nil,
        dropZonePresenter: (any DropZonePresenting)? = nil
    ) {
        let resolvedSettings = settings ?? LedgeSettings()
        let resolvedPermissions = permissions ?? PermissionsManager()
        let resolvedCatalog = windowCatalog ?? WindowCatalog()
        let resolvedObserver = observerManager ?? AXObserverManager()

        resolvedCatalog.isBundleExcluded = { [weak resolvedSettings] bundleID in
            resolvedSettings?.isBundleExcluded(bundleID) ?? false
        }

        self.settings = resolvedSettings
        self.permissions = resolvedPermissions
        self.windowCatalog = resolvedCatalog
        self.observerManager = resolvedObserver
        self.dragMonitor = dragMonitor ?? DragMonitor()
        self.hotKeyManager = hotKeyManager ?? HotKeyManager()
        self.dropZonePresenter = dropZonePresenter ?? DropZoneOverlayController()
        self.groupCoordinator = groupCoordinator ?? GroupCoordinator(
            windowCatalog: resolvedCatalog,
            settings: resolvedSettings
        )

        resolvedPermissions.onStatusChanged = { [weak self] _ in
            self?.syncEngineState()
        }
    }

    /// Bootstraps permission checking and starts window tracking if authorized.
    func start() {
        permissions.refreshStatus()

        if permissions.isAccessibilityGranted {
            syncEngineState()
        } else {
            permissions.startPollingUntilGranted()
        }
    }

    /// Toggles pause state and starts/stops the Accessibility observation engine accordingly.
    func setPaused(_ paused: Bool) {
        settings.isPaused = paused
        syncEngineState()
    }

    /// Re-synchronizes global hotkey registration after Settings toggles.
    func syncHotKeys() {
        if isEngineActive && settings.globalShortcutsEnabled {
            startHotKeysIfNeeded()
        } else {
            stopHotKeys()
        }
    }

    /// Manually triggers a full refresh of open windows, permission status, and tab shelves.
    func refreshNow() {
        permissions.refreshStatus()
        syncEngineState()
        if isEngineActive {
            windowCatalog.refreshAllWindows()
            pruneClosedGroupedWindows()
            groupCoordinator.refreshAllPanels()
        }
    }

    /// Focuses and raises a discovered window by its `CGWindowID`.
    func focusWindow(id windowID: CGWindowID) {
        if let group = groupCoordinator.group(containing: windowID) {
            groupCoordinator.switchTab(in: group.id, to: windowID)
        } else {
            windowCatalog.axWindow(for: windowID)?.raiseAndActivate()
        }
    }

    /// Groups the specified windows under a shared floating tab shelf.
    @discardableResult
    func groupWindows(_ windowIDs: [CGWindowID]) -> TabGroup? {
        groupCoordinator.createGroup(from: windowIDs)
    }

    /// Convenience action that groups the two frontmost ungrouped windows.
    @discardableResult
    func groupTopTwoWindows() -> TabGroup? {
        let candidates = groupCoordinator.ungroupedWindows().filter { !$0.isMinimized && !$0.isFullScreen }
        guard candidates.count >= 2 else { return nil }
        return groupCoordinator.createGroup(from: [candidates[0].windowID, candidates[1].windowID])
    }

    /// Adds an application to the exclusion list, detaching any of its currently grouped windows.
    func excludeApplication(bundleIdentifier: String) {
        settings.addExcludedBundleIdentifier(bundleIdentifier)
        groupCoordinator.removeWindows(matchingBundleIdentifier: bundleIdentifier)
        if isEngineActive {
            windowCatalog.refreshAllWindows()
            groupCoordinator.refreshAllPanels()
        }
    }

    /// Removes an application from the exclusion list and rediscovers its open windows.
    func includeApplication(bundleIdentifier: String) {
        settings.removeExcludedBundleIdentifier(bundleIdentifier)
        if isEngineActive {
            windowCatalog.refreshAllWindows()
        }
    }

    /// Saves an active tab group as a reusable workspace profile.
    @discardableResult
    func saveGroupProfile(for groupID: UUID, name: String? = nil) -> SavedGroupProfile? {
        groupCoordinator.saveGroupProfile(for: groupID, name: name)
    }

    /// Launches any applications in `profile` that are not already running, waits briefly
    /// for their standard windows to appear, and groups them automatically.
    func launchAndGroup(profile: SavedGroupProfile) async {
        guard isEngineActive, !isLaunchingProfile, profile.appEntries.count >= 2 else { return }
        isLaunchingProfile = true
        defer { isLaunchingProfile = false }

        let targetBundleIDs = profile.appEntries.map(\.bundleIdentifier)
        let runningBundleIDs = Set(
            NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier).map { $0.lowercased() }
        )

        let openConfig = NSWorkspace.OpenConfiguration()
        openConfig.activates = false

        var launchedBundleIDs = Set<String>()
        for bundleID in targetBundleIDs {
            let key = bundleID.lowercased()
            guard !runningBundleIDs.contains(key),
                  launchedBundleIDs.insert(key).inserted,
                  let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                continue
            }
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: openConfig)
        }

        // Poll up to ~3.5 seconds for freshly launched apps to open their standard windows.
        var matchedWindowIDs: [CGWindowID] = []
        for attempt in 0..<14 {
            windowCatalog.refreshAllWindows()
            matchedWindowIDs = matchWindows(for: profile.appEntries, in: windowCatalog.windows)
            if matchedWindowIDs.count >= profile.appEntries.count {
                break
            }
            if attempt < 13 {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        if matchedWindowIDs.count >= 2 {
            groupCoordinator.createGroup(
                from: matchedWindowIDs,
                canonicalAXFrameOverride: profile.savedAXFrame
            )
        }
    }

    /// Resolves one open window per saved profile app entry in profile order.
    func matchWindows(
        for entries: [SavedAppEntry],
        in snapshots: [WindowSnapshot]
    ) -> [CGWindowID] {
        var usedWindowIDs = Set<CGWindowID>()
        var matched: [CGWindowID] = []

        for entry in entries {
            let targetBundle = entry.bundleIdentifier.lowercased()
            if let snapshot = snapshots.first(where: {
                !usedWindowIDs.contains($0.windowID)
                    && !$0.isMinimized
                    && !$0.isFullScreen
                    && $0.bundleIdentifier?.lowercased() == targetBundle
            }) {
                usedWindowIDs.insert(snapshot.windowID)
                matched.append(snapshot.windowID)
            }
        }

        return matched
    }

    var observedApplicationCount: Int {
        observerManager.observedApplicationCount
    }

    // MARK: - Engine Lifecycle

    private func syncEngineState() {
        let shouldRun = permissions.isAccessibilityGranted && !settings.isPaused
        if shouldRun && !isEngineActive {
            startEngine()
        } else if !shouldRun && isEngineActive {
            stopEngine()
        }
    }

    private func startEngine() {
        isEngineActive = true
        windowCatalog.refreshAllWindows()
        groupCoordinator.refreshAllPanels()

        if windowCatalog.windows.isEmpty {
            scheduleInitialRefreshRetry()
        }

        let axStream = observerManager.start()
        eventLoopTask?.cancel()
        eventLoopTask = Task { [weak self] in
            for await event in axStream {
                guard let self else { return }
                self.handle(event: event)
            }
        }

        let mouseStream = dragMonitor.start()
        dragLoopTask?.cancel()
        dragLoopTask = Task { [weak self] in
            for await mouseEvent in mouseStream {
                guard let self else { return }
                self.handle(mouseEvent: mouseEvent)
            }
        }

        if settings.globalShortcutsEnabled {
            startHotKeysIfNeeded()
        }

        startScreenParameterMonitoring()
    }

    private func stopEngine() {
        initialRefreshRetryTask?.cancel()
        initialRefreshRetryTask = nil
        spaceChangeRefreshTask?.cancel()
        spaceChangeRefreshTask = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        dragLoopTask?.cancel()
        dragLoopTask = nil
        screenParametersTask?.cancel()
        screenParametersTask = nil

        stopHotKeys()
        cancelActiveDragSession()
        dragMonitor.stop()
        observerManager.stop()
        groupCoordinator.hideAllPanels()
        isEngineActive = false
    }

    private func startHotKeysIfNeeded() {
        guard !hotKeyManager.isRunning else { return }
        let stream = hotKeyManager.start()
        hotKeyLoopTask?.cancel()
        hotKeyLoopTask = Task { [weak self] in
            for await action in stream {
                guard let self else { return }
                self.handle(shortcutAction: action)
            }
        }
    }

    private func stopHotKeys() {
        hotKeyLoopTask?.cancel()
        hotKeyLoopTask = nil
        hotKeyManager.stop()
    }

    private func handle(shortcutAction: LedgeShortcutAction) {
        guard isEngineActive else { return }
        windowCatalog.refreshAllWindows()

        switch shortcutAction {
        case .nextTab:
            if let group = groupCoordinator.activeFocusedGroup() {
                groupCoordinator.cycleTab(in: group.id, direction: .next)
            }

        case .previousTab:
            if let group = groupCoordinator.activeFocusedGroup() {
                groupCoordinator.cycleTab(in: group.id, direction: .previous)
            }

        case .groupFrontmostTwo:
            groupTopTwoWindows()

        case .detachActiveTab:
            if let group = groupCoordinator.activeFocusedGroup() {
                groupCoordinator.detachWindow(group.activeWindowID)
            }

        case .ungroupActiveGroup:
            if let group = groupCoordinator.activeFocusedGroup() {
                groupCoordinator.ungroupAll(in: group.id)
            }
        }
    }

    private func startScreenParameterMonitoring() {
        screenParametersTask?.cancel()
        screenParametersTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didChangeScreenParametersNotification
            ) {
                guard let self else { return }
                self.groupCoordinator.handleActiveSpaceOrDisplayChanged()
            }
        }
    }

    private func scheduleInitialRefreshRetry() {
        initialRefreshRetryTask?.cancel()
        initialRefreshRetryTask = Task { [weak self] in
            for delay in [Duration.milliseconds(350), Duration.seconds(1)] {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.isEngineActive else { return }
                self.windowCatalog.refreshAllWindows()
                self.groupCoordinator.refreshAllPanels()
                if !self.windowCatalog.windows.isEmpty {
                    return
                }
            }
        }
    }

    /// Prunes grouped windows that no longer exist anywhere in WindowServer across all Spaces.
    /// Uses `allExistingWindowIDs()` rather than active-Space AX results so windows parked on
    /// other virtual desktops are never mistaken for closed windows.
    func pruneClosedGroupedWindows() {
        let existingWindowServerIDs = windowCatalog.allExistingWindowIDs()
        guard !existingWindowServerIDs.isEmpty else { return }

        let staleIDs = groupCoordinator.groups
            .flatMap { $0.tabs.map(\.windowID) }
            .filter { !existingWindowServerIDs.contains($0) }

        for staleID in staleIDs {
            groupCoordinator.handleWindowDestroyed(windowID: staleID)
        }
    }

    private func scheduleSpaceChangeRefresh() {
        spaceChangeRefreshTask?.cancel()
        spaceChangeRefreshTask = Task { [weak self] in
            // Re-sync after the macOS Spaces swipe animation settles so newly on-screen
            // grouped windows always regain their floating tab shelves.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.isEngineActive else { return }
            self.windowCatalog.refreshAllWindows()
            self.groupCoordinator.handleActiveSpaceOrDisplayChanged()
        }
    }

    // MARK: - Global Drag Tracking & Drag-to-Group

    private func handle(mouseEvent: GlobalMouseEvent) {
        guard isEngineActive else { return }
        if groupCoordinator.isShelfDragActive {
            cancelActiveDragSession()
            return
        }
        let displays = DisplayMetrics.currentScreens()
        guard let primaryHeight = displays.first?.primaryScreenHeight else { return }
        let cursorAXPoint = CoordinateConverter.appKitPointToAX(
            mouseEvent.appKitLocation,
            primaryScreenHeight: primaryHeight
        )

        switch mouseEvent.kind {
        case .leftMouseDown:
            beginDragSessionIfNeeded(
                at: cursorAXPoint,
                isOptionPressed: mouseEvent.isOptionPressed
            )

        case .leftMouseDragged:
            updateActiveDragSession(
                cursorAXPoint: cursorAXPoint,
                isOptionPressed: mouseEvent.isOptionPressed,
                displays: displays,
                now: mouseEvent.timestamp
            )

        case .flagsChanged:
            guard var session = activeDragSession else { return }
            session.lastOptionPressed = mouseEvent.isOptionPressed
            activeDragSession = session
            if session.isMovingWindow {
                evaluateDropTarget(
                    for: session,
                    displays: displays,
                    now: mouseEvent.timestamp
                )
            }

        case .leftMouseUp:
            finishActiveDragSession()
        }
    }

    private func beginDragSessionIfNeeded(
        at cursorAXPoint: CGPoint,
        isOptionPressed: Bool
    ) {
        cancelActiveDragSession()

        let onScreen = windowCatalog.currentOnScreenZOrder()
        guard let targetSnapshot = topMostManageableWindow(
            containing: cursorAXPoint,
            onScreenZOrder: onScreen
        ) else {
            return
        }

        let liveFrame = windowCatalog.axWindow(for: targetSnapshot.windowID)?.axFrame ?? targetSnapshot.axFrame
        activeDragSession = ActiveDragSession(
            windowID: targetSnapshot.windowID,
            initialAXFrame: liveFrame,
            lastSeenAXFrame: liveFrame,
            isMovingWindow: false,
            didFrameChange: false,
            lastCursorAXPoint: cursorAXPoint,
            lastOptionPressed: isOptionPressed
        )
    }

    private func updateActiveDragSession(
        cursorAXPoint: CGPoint,
        isOptionPressed: Bool,
        displays: [DisplayMetrics],
        now: TimeInterval
    ) {
        guard var session = activeDragSession else { return }
        session.lastCursorAXPoint = cursorAXPoint
        session.lastOptionPressed = isOptionPressed

        if let liveFrame = windowCatalog.axWindow(for: session.windowID)?.axFrame {
            if liveFrame != session.lastSeenAXFrame {
                session.lastSeenAXFrame = liveFrame
                session.didFrameChange = true
                groupCoordinator.handleLiveDragFrameUpdate(windowID: session.windowID, axFrame: liveFrame)
            }

            if !session.isMovingWindow {
                session.isMovingWindow = DragToGroupEngine.isWindowMoveDrag(
                    initialAXFrame: session.initialAXFrame,
                    currentAXFrame: liveFrame
                )
            }
        }

        activeDragSession = session

        if session.isMovingWindow {
            evaluateDropTarget(for: session, displays: displays, now: now)
        }
    }

    private func evaluateDropTarget(
        for session: ActiveDragSession,
        displays: [DisplayMetrics],
        now: TimeInterval
    ) {
        let candidates = groupCoordinator.dragDropCandidates(
            excluding: session.windowID,
            displays: displays
        )

        let evaluation = dragEngine.evaluate(
            cursorAXPoint: session.lastCursorAXPoint,
            isOptionPressed: session.lastOptionPressed,
            mode: settings.dragToGroupMode,
            hoverDwellDuration: settings.hoverDwellDuration,
            tabBarHeight: CGFloat(settings.tabBarHeight),
            candidates: candidates,
            displays: displays,
            now: now
        )

        switch evaluation {
        case .none:
            dwellTimerTask?.cancel()
            dwellTimerTask = nil
            dropZonePresenter.hide()

        case let .hoveringPendingDwell(_, remainingSeconds):
            dropZonePresenter.hide()
            scheduleDwellReevaluation(after: remainingSeconds)

        case let .armed(match):
            dwellTimerTask?.cancel()
            dwellTimerTask = nil
            dropZonePresenter.show(match: match)
        }
    }

    private func scheduleDwellReevaluation(after remainingSeconds: TimeInterval) {
        dwellTimerTask?.cancel()
        let delayMilliseconds = max(20, Int((remainingSeconds * 1000).rounded(.up)))
        dwellTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self, let session = self.activeDragSession, session.isMovingWindow else {
                return
            }
            let displays = DisplayMetrics.currentScreens()
            self.evaluateDropTarget(
                for: session,
                displays: displays,
                now: ProcessInfo.processInfo.systemUptime
            )
        }
    }

    private func finishActiveDragSession() {
        let completedSession = activeDragSession
        let armedMatch = dragEngine.armedMatch

        cancelActiveDragSession()

        guard let session = completedSession else { return }

        if let armedMatch, session.isMovingWindow {
            windowCatalog.refreshAllWindows()
            groupCoordinator.mergeWindowOrGroup(
                session.windowID,
                ontoTargetWindow: armedMatch.targetWindowID,
                targetGroupID: armedMatch.targetGroupID
            )
        } else if session.didFrameChange,
                  let group = groupCoordinator.group(containing: session.windowID) {
            if let finalFrame = windowCatalog.axWindow(for: session.windowID)?.axFrame {
                groupCoordinator.handleLiveDragFrameUpdate(windowID: session.windowID, axFrame: finalFrame)
            }
            groupCoordinator.flushDeferredSync(for: group.id)
        }
    }

    private func cancelActiveDragSession() {
        dwellTimerTask?.cancel()
        dwellTimerTask = nil
        activeDragSession = nil
        dragEngine.reset()
        dropZonePresenter.hide()
    }

    private func topMostManageableWindow(
        containing axPoint: CGPoint,
        onScreenZOrder: [CGWindowID: Int]
    ) -> WindowSnapshot? {
        let onScreenCandidates = windowCatalog.windows
            .filter {
                !$0.isMinimized
                    && !$0.isFullScreen
                    && !settings.isBundleExcluded($0.bundleIdentifier)
                    && onScreenZOrder[$0.windowID] != nil
            }
            .sorted {
                (onScreenZOrder[$0.windowID] ?? Int.max) < (onScreenZOrder[$1.windowID] ?? Int.max)
            }

        return onScreenCandidates.first { snapshot in
            let frame = windowCatalog.axWindow(for: snapshot.windowID)?.axFrame ?? snapshot.axFrame
            return frame.contains(axPoint)
        }
    }

    // MARK: - AXObserver Event Handling

    private func handle(event: AXWindowEvent) {
        recentEventCount += 1

        switch event {
        case let .windowMoved(pid, windowID, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID, let axFrame = axWindow.axFrame {
                if activeDragSession?.windowID == id {
                    groupCoordinator.handleLiveDragFrameUpdate(windowID: id, axFrame: axFrame)
                } else {
                    groupCoordinator.handleWindowMovedOrResized(windowID: id, axFrame: axFrame)
                }
            }

        case let .windowResized(pid, windowID, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                if axWindow.isFullScreen {
                    groupCoordinator.handleWindowFullScreenChanged(windowID: id, isFullScreen: true)
                } else if let axFrame = axWindow.axFrame {
                    if activeDragSession?.windowID == id {
                        groupCoordinator.handleLiveDragFrameUpdate(windowID: id, axFrame: axFrame)
                    } else {
                        groupCoordinator.handleWindowMovedOrResized(windowID: id, axFrame: axFrame)
                    }
                }
            }

        case let .windowTitleChanged(pid, windowID, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                groupCoordinator.handleWindowTitleChanged(windowID: id, title: axWindow.title)
            }

        case let .windowMinimized(pid, windowID, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                groupCoordinator.handleWindowMinimized(windowID: id, isMinimized: true)
            }

        case let .windowDeminiaturized(pid, windowID, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                groupCoordinator.handleWindowMinimized(windowID: id, isMinimized: false)
            }

        case let .windowCreated(pid, _, elementRef):
            windowCatalog.updateWindow(from: elementRef.element, pid: pid)

        case let .windowDestroyed(_, windowID, _):
            if let windowID {
                // `kAXUIElementDestroyedNotification` also fires for child elements (popovers,
                // tooltips, sheets) whose `_AXUIElementGetWindow` resolves to their parent window.
                // Confirm the window is genuinely gone from WindowServer before removing it.
                let existingIDs = windowCatalog.allExistingWindowIDs()
                if !existingIDs.isEmpty && existingIDs.contains(windowID) {
                    return
                }
                windowCatalog.removeWindow(windowID: windowID)
                groupCoordinator.handleWindowDestroyed(windowID: windowID)
            } else {
                pruneClosedGroupedWindows()
            }

        case let .applicationTerminated(pid):
            windowCatalog.removeWindows(for: pid)
            groupCoordinator.handleApplicationTerminated(pid: pid)

        case let .focusedWindowChanged(pid, windowID, elementRef),
             let .mainWindowChanged(pid, windowID, elementRef):
            windowCatalog.refreshAllWindows()
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                groupCoordinator.handleWindowFocused(windowID: id)
            } else {
                groupCoordinator.refreshAllPanels()
            }

        case .applicationLaunched,
             .applicationActivated:
            windowCatalog.refreshAllWindows()
            groupCoordinator.refreshAllPanels()

        case .activeSpaceChanged:
            windowCatalog.refreshAllWindows()
            groupCoordinator.handleActiveSpaceOrDisplayChanged()
            scheduleSpaceChangeRefresh()
        }
    }
}
