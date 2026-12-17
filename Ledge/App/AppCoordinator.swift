import AppKit
import Foundation
import Observation
import QuartzCore

/// Runs a display-synchronized `CADisplayLink` callback exclusively while a grouped window
/// is being dragged so the floating tab shelf tracks WindowServer's live compositor position
/// at 60/120Hz with zero idle CPU overhead.
@MainActor
private final class DragDisplayLinkDriver: NSObject {
    private var displayLink: CADisplayLink?
    private var onTick: (@MainActor () -> Void)?

    func start(onTick: @escaping @MainActor () -> Void) {
        stop()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        self.onTick = onTick
        let link = screen.displayLink(target: self, selector: #selector(handleTick))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        onTick = nil
    }

    @objc private func handleTick() {
        onTick?()
    }
}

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
        var lastPresentedAXFrame: CGRect
        var dragCursorOffset: CGSize?
        var lastPredictionTimestamp: TimeInterval?
        var isMovingWindow: Bool
        var didFrameChange: Bool
        var lastCursorAXPoint: CGPoint
        var lastOptionPressed: Bool
        let cachedDisplays: [DisplayMetrics]
    }

    let settings: LedgeSettings
    let permissions: PermissionsManager
    let windowCatalog: WindowCatalog
    let groupCoordinator: GroupCoordinator

    private let observerManager: AXObserverManager
    private let dragMonitor: DragMonitor
    private let hotKeyManager: HotKeyManager
    private let dropZonePresenter: any DropZonePresenting
    private let dragDisplayLink = DragDisplayLinkDriver()

    private var dragEngine = DragToGroupEngine()
    private var activeDragSession: ActiveDragSession?
    private var dwellTimerTask: Task<Void, Never>?

    private var eventLoopTask: Task<Void, Never>?
    private var dragLoopTask: Task<Void, Never>?
    private var hotKeyLoopTask: Task<Void, Never>?
    private var screenParametersTask: Task<Void, Never>?
    private var initialRefreshRetryTask: Task<Void, Never>?
    private var spaceChangeRefreshTask: Task<Void, Never>?
    private var deferredPruneTask: Task<Void, Never>?
    private var deferredActivationSyncTask: Task<Void, Never>?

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
        self.dropZonePresenter = dropZonePresenter ?? DropZoneOverlayController(settings: resolvedSettings)
        self.groupCoordinator = groupCoordinator ?? GroupCoordinator(
            windowCatalog: resolvedCatalog,
            settings: resolvedSettings
        )

        resolvedPermissions.onStatusChanged = { [weak self] _ in
            self?.syncEngineState()
        }
        resolvedPermissions.onAccessLevelChanged = { [weak self] level in
            guard let self, self.isEngineActive, level.isGranted else { return }
            self.observerManager.refreshObservers(rebuildExisting: true)
            self.windowCatalog.refreshAllWindows()
            self.groupCoordinator.refreshAllPanels()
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

    /// Cleanly tears down observers, display links, and unhides any applications hidden by Ledge.
    func shutdown() {
        stopEngine()
        groupCoordinator.unhideAllManagedApps()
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
            observerManager.refreshObservers()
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
        deferredPruneTask?.cancel()
        deferredPruneTask = nil
        deferredActivationSyncTask?.cancel()
        deferredActivationSyncTask = nil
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
                self.groupCoordinator.handleActiveSpaceOrDisplayChanged(
                    reconcileFrames: true,
                    allowCrossSpaceMove: true
                )
                self.scheduleSpaceChangeRefresh()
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
    /// other virtual desktops are never mistaken for closed windows, and skips apps intentionally
    /// hidden by Ledge while they remain running.
    func pruneClosedGroupedWindows() {
        let existingWindowServerIDs = windowCatalog.allExistingWindowIDs()
        guard !existingWindowServerIDs.isEmpty else { return }

        let staleIDs = groupCoordinator.groups
            .flatMap(\.tabs)
            .filter { tab in
                if groupCoordinator.isPIDProtectedFromPruning(tab.pid) {
                    if let app = NSRunningApplication(processIdentifier: tab.pid), !app.isTerminated {
                        return false
                    }
                }
                return !existingWindowServerIDs.contains(tab.windowID)
            }
            .map(\.windowID)

        for staleID in staleIDs {
            windowCatalog.removeWindow(windowID: staleID)
            groupCoordinator.handleWindowDestroyed(windowID: staleID)
        }
    }

    private func scheduleDeferredPrune() {
        deferredPruneTask?.cancel()
        deferredPruneTask = Task { [weak self] in
            for delay in [Duration.milliseconds(150), Duration.milliseconds(400)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, self.isEngineActive else { return }
                let hadGroups = !self.groupCoordinator.groups.isEmpty
                self.pruneClosedGroupedWindows()
                if hadGroups {
                    self.windowCatalog.refreshAllWindows()
                    self.groupCoordinator.refreshAllPanels()
                }
            }
        }
    }

    private func scheduleSpaceChangeRefresh() {
        spaceChangeRefreshTask?.cancel()
        spaceChangeRefreshTask = Task { [weak self] in
            // Re-sync across multiple stages so both fast keyboard Space switches (~150 ms)
            // and slower trackpad Spaces swipe animations (~400–800 ms) finish cleanly:
            // outgoing-Space panels are ordered out once their windows leave on-screen z-order,
            // and incoming-Space panels snap to each active window's settled WindowServer bounds.
            let stepDelays: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(450)]
            for delay in stepDelays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.isEngineActive else { return }
                self.windowCatalog.refreshAllWindows()
                if let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    self.groupCoordinator.handleApplicationExternallyUnhiddenOrActivated(pid: frontmostPID)
                }
                self.groupCoordinator.handleActiveSpaceOrDisplayChanged(
                    reconcileFrames: true,
                    allowCrossSpaceMove: true
                )
            }
        }
    }

    private func scheduleDeferredActivationSync(for pid: pid_t) {
        deferredActivationSyncTask?.cancel()
        deferredActivationSyncTask = Task { [weak self] in
            // Give WindowServer and slow/unhiding apps a brief window to finish ordering
            // windows forward after a Dock click or Cmd+Tab activation.
            try? await Task.sleep(for: .milliseconds(120))
            guard let self,
                  !Task.isCancelled,
                  self.isEngineActive,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return
            }
            if !self.groupCoordinator.handleApplicationExternallyUnhiddenOrActivated(pid: pid) {
                self.windowCatalog.refreshAllWindows()
                self.groupCoordinator.refreshAllPanels()
            }
        }
    }

    // MARK: - Global Drag Tracking & Drag-to-Group

    private func handle(mouseEvent: GlobalMouseEvent) {
        guard isEngineActive else { return }

        if groupCoordinator.isShelfDragActive {
            switch mouseEvent.kind {
            case .leftMouseDown:
                // A brand-new mouse-down proves any previous shelf drag gesture ended without
                // delivering SwiftUI's `onEnded`; clear stale state so Drag-to-Group never wedges.
                groupCoordinator.cancelAllShelfDrags()
            case .leftMouseUp:
                cancelActiveDragSession()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(60))
                    guard let self else { return }
                    if self.groupCoordinator.isShelfDragActive && NSEvent.pressedMouseButtons == 0 {
                        self.groupCoordinator.cancelAllShelfDrags()
                    }
                }
                return
            case .leftMouseDragged, .flagsChanged:
                cancelActiveDragSession()
                return
            }
        }

        let displays = DisplayMetrics.currentScreens()
        guard let primaryHeight = displays.first?.primaryScreenHeight else { return }
        let cursorAXPoint = CoordinateConverter.appKitPointToAX(
            mouseEvent.appKitLocation,
            primaryScreenHeight: primaryHeight
        )

        switch mouseEvent.kind {
        case .leftMouseDown:
            // Ignore clicks landing on Ledge's own visible interactive panels/windows (e.g. tab shelf,
            // menu popover, settings) so clicking pill buttons never starts a bogus window drag session.
            if isPointInsideOwnInteractiveWindow(mouseEvent.appKitLocation) {
                cancelActiveDragSession()
                return
            }
            beginDragSessionIfNeeded(
                at: cursorAXPoint,
                isOptionPressed: mouseEvent.isOptionPressed,
                displays: displays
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
                    displays: session.cachedDisplays,
                    now: mouseEvent.timestamp
                )
            }

        case .leftMouseUp:
            finishActiveDragSession()
        }
    }

    private func beginDragSessionIfNeeded(
        at cursorAXPoint: CGPoint,
        isOptionPressed: Bool,
        displays: [DisplayMetrics]
    ) {
        cancelActiveDragSession()

        let onScreen = windowCatalog.currentOnScreenZOrder()
        var resolvedTarget = topMostManageableWindow(
            containing: cursorAXPoint,
            onScreenZOrder: onScreen
        )
        if resolvedTarget == nil {
            // Recover automatically if a newly unhidden or newly opened window wasn't cached yet.
            windowCatalog.refreshAllWindows()
            resolvedTarget = topMostManageableWindow(
                containing: cursorAXPoint,
                onScreenZOrder: windowCatalog.currentOnScreenZOrder()
            )
        }
        guard let targetSnapshot = resolvedTarget else {
            return
        }

        let liveFrame = windowCatalog.liveWindowServerAXFrame(for: targetSnapshot.windowID)
            ?? windowCatalog.axWindow(for: targetSnapshot.windowID)?.axFrame
            ?? targetSnapshot.axFrame
        activeDragSession = ActiveDragSession(
            windowID: targetSnapshot.windowID,
            initialAXFrame: liveFrame,
            lastSeenAXFrame: liveFrame,
            lastPresentedAXFrame: liveFrame,
            dragCursorOffset: nil,
            lastPredictionTimestamp: nil,
            isMovingWindow: false,
            didFrameChange: false,
            lastCursorAXPoint: cursorAXPoint,
            lastOptionPressed: isOptionPressed,
            cachedDisplays: displays
        )

        // Drive 60/120Hz WindowServer compositor tracking while dragging a grouped window so the
        // floating tab shelf and any visible siblings track with zero perceptible lag.
        if let group = groupCoordinator.group(containing: targetSnapshot.windowID),
           group.activeWindowID == targetSnapshot.windowID {
            dragDisplayLink.start { [weak self] in
                self?.pollDraggedWindowFrame()
            }
        }
    }

    private func pollDraggedWindowFrame() {
        guard var session = activeDragSession else {
            dragDisplayLink.stop()
            return
        }
        guard let liveFrame = windowCatalog.liveWindowServerAXFrame(for: session.windowID) else {
            return
        }

        if liveFrame != session.lastSeenAXFrame {
            session.lastSeenAXFrame = liveFrame
            session.lastPresentedAXFrame = liveFrame
            session.lastPredictionTimestamp = nil
            session.didFrameChange = true
            if !session.isMovingWindow {
                session.isMovingWindow = DragToGroupEngine.isWindowMoveDrag(
                    initialAXFrame: session.initialAXFrame,
                    currentAXFrame: liveFrame
                )
            }
            if session.isMovingWindow && isPureMoveFrame(liveFrame, initialFrame: session.initialAXFrame) {
                session.dragCursorOffset = CGSize(
                    width: liveFrame.origin.x - session.lastCursorAXPoint.x,
                    height: liveFrame.origin.y - session.lastCursorAXPoint.y
                )
            } else {
                session.dragCursorOffset = nil
            }
            activeDragSession = session
            groupCoordinator.handleFastDragFrameUpdate(
                windowID: session.windowID,
                axFrame: liveFrame,
                displays: session.cachedDisplays
            )
        } else if let predictedAt = session.lastPredictionTimestamp,
                  ProcessInfo.processInfo.systemUptime - predictedAt > 0.025,
                  session.lastPresentedAXFrame != liveFrame {
            // Target window stopped moving (e.g. clamped at screen edge or menu bar);
            // reconcile the shelf back to the authoritative WindowServer frame.
            session.lastPresentedAXFrame = liveFrame
            session.lastPredictionTimestamp = nil
            activeDragSession = session
            groupCoordinator.updatePanelForPredictedDragFrame(
                windowID: session.windowID,
                axFrame: liveFrame,
                displays: session.cachedDisplays
            )
        }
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

        if let liveFrame = windowCatalog.liveWindowServerAXFrame(for: session.windowID)
            ?? windowCatalog.axWindow(for: session.windowID)?.axFrame {
            if !session.isMovingWindow {
                session.isMovingWindow = DragToGroupEngine.isWindowMoveDrag(
                    initialAXFrame: session.initialAXFrame,
                    currentAXFrame: liveFrame
                )
            }

            let isPureMove = session.isMovingWindow
                && isPureMoveFrame(liveFrame, initialFrame: session.initialAXFrame)

            if liveFrame != session.lastSeenAXFrame {
                session.lastSeenAXFrame = liveFrame
                session.lastPresentedAXFrame = liveFrame
                session.lastPredictionTimestamp = nil
                session.didFrameChange = true
                session.dragCursorOffset = isPureMove
                    ? CGSize(
                        width: liveFrame.origin.x - cursorAXPoint.x,
                        height: liveFrame.origin.y - cursorAXPoint.y
                    )
                    : nil
                groupCoordinator.handleFastDragFrameUpdate(
                    windowID: session.windowID,
                    axFrame: liveFrame,
                    displays: session.cachedDisplays
                )
            } else if isPureMove, let offset = session.dragCursorOffset {
                // WindowServer hasn't composited the target app's response to this mouse event yet.
                // Advance the shelf along the calibrated cursor delta (bounded to avoid overshoot
                // if the window hits a display edge) and reconcile on the next CADisplayLink tick.
                let rawDeltaX = (cursorAXPoint.x + offset.width) - liveFrame.origin.x
                let rawDeltaY = (cursorAXPoint.y + offset.height) - liveFrame.origin.y
                let maxPredictionLead: CGFloat = 48
                let clampedDeltaX = min(max(rawDeltaX, -maxPredictionLead), maxPredictionLead)
                let clampedDeltaY = min(max(rawDeltaY, -maxPredictionLead), maxPredictionLead)
                let predictedFrame = CGRect(
                    x: liveFrame.origin.x + clampedDeltaX,
                    y: liveFrame.origin.y + clampedDeltaY,
                    width: liveFrame.width,
                    height: liveFrame.height
                )
                if predictedFrame != session.lastPresentedAXFrame {
                    session.lastPresentedAXFrame = predictedFrame
                    session.lastPredictionTimestamp = now
                    groupCoordinator.updatePanelForPredictedDragFrame(
                        windowID: session.windowID,
                        axFrame: predictedFrame,
                        displays: session.cachedDisplays
                    )
                }
            } else if !isPureMove {
                session.dragCursorOffset = nil
            }
        }

        activeDragSession = session

        if session.isMovingWindow {
            evaluateDropTarget(for: session, displays: session.cachedDisplays, now: now)
        }
    }

    private func isPureMoveFrame(_ currentFrame: CGRect, initialFrame: CGRect) -> Bool {
        abs(currentFrame.width - initialFrame.width) <= 0.5
            && abs(currentFrame.height - initialFrame.height) <= 0.5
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
            if let finalFrame = windowCatalog.liveWindowServerAXFrame(for: session.windowID)
                ?? windowCatalog.axWindow(for: session.windowID)?.axFrame {
                groupCoordinator.handleFastDragFrameUpdate(
                    windowID: session.windowID,
                    axFrame: finalFrame,
                    displays: session.cachedDisplays
                )
            }
            groupCoordinator.flushDeferredSync(for: group.id)
        }
    }

    private func cancelActiveDragSession() {
        dragDisplayLink.stop()
        dwellTimerTask?.cancel()
        dwellTimerTask = nil
        activeDragSession = nil
        dragEngine.reset()
        dropZonePresenter.hide()
    }

    private func isPointInsideOwnInteractiveWindow(_ appKitPoint: CGPoint) -> Bool {
        NSApp?.windows.contains { window in
            window.isVisible
                && !window.ignoresMouseEvents
                && window.alphaValue > 0.01
                && window.frame.contains(appKitPoint)
        } ?? false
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
            let frame = windowCatalog.liveWindowServerAXFrame(for: snapshot.windowID)
                ?? windowCatalog.axWindow(for: snapshot.windowID)?.axFrame
                ?? snapshot.axFrame
            return frame.contains(axPoint)
        }
    }

    // MARK: - AXObserver Event Handling

    private func handle(event: AXWindowEvent) {
        recentEventCount += 1

        switch event {
        case let .windowMoved(pid, windowID, elementRef):
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            guard let id = windowID ?? axWindow.windowID else { return }
            if let session = activeDragSession, session.windowID == id {
                // Avoid expensive synchronous multi-attribute AX scans on `@MainActor` mid-drag;
                // rely on WindowServer's sub-millisecond compositor bounds instead.
                if let liveFrame = windowCatalog.liveWindowServerAXFrame(for: id) {
                    groupCoordinator.handleFastDragFrameUpdate(
                        windowID: id,
                        axFrame: liveFrame,
                        displays: session.cachedDisplays
                    )
                }
            } else {
                windowCatalog.updateWindow(from: elementRef.element, pid: pid)
                if let axFrame = windowCatalog.liveWindowServerAXFrame(for: id) ?? axWindow.axFrame {
                    groupCoordinator.handleWindowMovedOrResized(windowID: id, axFrame: axFrame)
                }
            }

        case let .windowResized(pid, windowID, elementRef):
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            guard let id = windowID ?? axWindow.windowID else { return }
            if let session = activeDragSession, session.windowID == id {
                if let liveFrame = windowCatalog.liveWindowServerAXFrame(for: id) {
                    groupCoordinator.handleFastDragFrameUpdate(
                        windowID: id,
                        axFrame: liveFrame,
                        displays: session.cachedDisplays
                    )
                }
            } else {
                windowCatalog.updateWindow(from: elementRef.element, pid: pid)
                if axWindow.isFullScreen {
                    groupCoordinator.handleWindowFullScreenChanged(windowID: id, isFullScreen: true)
                } else if let axFrame = windowCatalog.liveWindowServerAXFrame(for: id) ?? axWindow.axFrame {
                    groupCoordinator.handleWindowMovedOrResized(windowID: id, axFrame: axFrame)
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
            groupCoordinator.handleWindowCreated(pid: pid)

        case let .windowDestroyed(_, windowID, _):
            if let windowID {
                // `kAXUIElementDestroyedNotification` also fires for child elements (popovers,
                // tooltips, sheets) whose `_AXUIElementGetWindow` resolves to their parent window,
                // and for Chromium windows slightly before WindowServer finishes tearing them down.
                let existingIDs = windowCatalog.allExistingWindowIDs()
                if !existingIDs.isEmpty && existingIDs.contains(windowID) {
                    if groupCoordinator.group(containing: windowID) != nil {
                        scheduleDeferredPrune()
                    }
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
            if !groupCoordinator.groups.isEmpty {
                pruneClosedGroupedWindows()
            }
            let axWindow = AXWindow(element: elementRef.element, pid: pid)
            if let id = windowID ?? axWindow.windowID {
                groupCoordinator.handleWindowFocused(windowID: id)
            } else {
                groupCoordinator.refreshAllPanels()
            }

        case let .applicationUnhidden(pid):
            deferredActivationSyncTask?.cancel()
            deferredActivationSyncTask = nil
            if !groupCoordinator.handleApplicationExternallyUnhiddenOrActivated(pid: pid) {
                windowCatalog.refreshAllWindows()
                groupCoordinator.refreshAllPanels()
                if groupCoordinator.hasInactiveTab(for: pid) {
                    scheduleDeferredActivationSync(for: pid)
                }
            }

        case let .applicationActivated(pid):
            deferredActivationSyncTask?.cancel()
            deferredActivationSyncTask = nil
            if !groupCoordinator.handleApplicationExternallyUnhiddenOrActivated(pid: pid) {
                windowCatalog.refreshAllWindows()
                groupCoordinator.refreshAllPanels()
                if groupCoordinator.hasInactiveTab(for: pid) {
                    scheduleDeferredActivationSync(for: pid)
                }
            }

        case .applicationLaunched:
            windowCatalog.refreshAllWindows()
            groupCoordinator.refreshAllPanels()

        case .activeSpaceChanged:
            windowCatalog.refreshAllWindows()
            // Avoid adopting mid-swipe bounds or yanking outgoing-Space panels onto the new Space
            // before the macOS Spaces transition animation settles; `scheduleSpaceChangeRefresh()`
            // completes the settled sync immediately afterwards.
            groupCoordinator.handleActiveSpaceOrDisplayChanged(
                reconcileFrames: false,
                allowCrossSpaceMove: false
            )
            scheduleSpaceChangeRefresh()
        }
    }
}
