import CoreGraphics
import Foundation
import Testing
@testable import Ledge

@Suite("CoordinateConverter")
struct CoordinateConverterTests {
    private let primaryDisplay = DisplayMetrics(
        axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
        primaryScreenHeight: 982
    )

    @Test("AX and AppKit rect conversions round-trip on primary display")
    func roundTripPrimaryDisplay() {
        let axRect = CGRect(x: 120, y: 200, width: 800, height: 600)
        let appKitRect = CoordinateConverter.axRectToAppKit(
            axRect,
            primaryScreenHeight: primaryDisplay.primaryScreenHeight
        )

        // In AppKit: y = 982 - 200 - 600 = 182
        #expect(appKitRect == CGRect(x: 120, y: 182, width: 800, height: 600))

        let roundTripped = CoordinateConverter.appKitRectToAX(
            appKitRect,
            primaryScreenHeight: primaryDisplay.primaryScreenHeight
        )
        #expect(roundTripped == axRect)
    }

    @Test("AX and AppKit conversion works for vertically stacked display above primary")
    func stackedSecondaryDisplayAbovePrimary() {
        // Secondary display sits directly above primary: AX y spans -1080...0, AppKit y spans 982...2062.
        let axWindowOnUpperDisplay = CGRect(x: 100, y: -900, width: 1000, height: 700)
        let appKitRect = CoordinateConverter.axRectToAppKit(
            axWindowOnUpperDisplay,
            primaryScreenHeight: primaryDisplay.primaryScreenHeight
        )

        // y = 982 - (-900) - 700 = 1182
        #expect(appKitRect == CGRect(x: 100, y: 1182, width: 1000, height: 700))

        let roundTripped = CoordinateConverter.appKitRectToAX(
            appKitRect,
            primaryScreenHeight: primaryDisplay.primaryScreenHeight
        )
        #expect(roundTripped == axWindowOnUpperDisplay)
    }

    @Test("Tab bar sits directly above window when space below menu bar is available")
    func tabBarPlacementWithClearance() {
        let windowAXFrame = CGRect(x: 200, y: 180, width: 900, height: 600)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: windowAXFrame,
            tabBarHeight: 30,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        #expect(placement?.adjustedWindowAXFrame == nil)
        #expect(placement?.panelAXFrame == CGRect(x: 200, y: 150, width: 900, height: 30))
        // AppKit y = 982 - 150 - 30 = 802
        #expect(placement?.panelAppKitFrame == CGRect(x: 200, y: 802, width: 900, height: 30))
    }

    @Test("Tab bar clamps below menu bar and nudges flush window downward")
    func tabBarPlacementClampsAtMenuBar() {
        // Window is flush against the bottom of the 37pt menu bar.
        let flushWindowAXFrame = CGRect(x: 100, y: 37, width: 800, height: 500)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: flushWindowAXFrame,
            tabBarHeight: 30,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        #expect(placement?.panelAXFrame == CGRect(x: 100, y: 37, width: 800, height: 30))
        #expect(placement?.adjustedWindowAXFrame == CGRect(x: 100, y: 67, width: 800, height: 500))
    }

    @Test("Tab bar shrinks full-height window when nudging would overflow display bottom")
    func tabBarPlacementShrinksFullHeightWindow() {
        // Window occupies the entire visible height (y: 37, height: 945, maxY: 982).
        let fullHeightWindow = CGRect(x: 0, y: 37, width: 1512, height: 945)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: fullHeightWindow,
            tabBarHeight: 30,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        #expect(placement?.panelAXFrame == CGRect(x: 0, y: 37, width: 1512, height: 30))
        #expect(placement?.adjustedWindowAXFrame == CGRect(x: 0, y: 67, width: 1512, height: 915))
    }

    @Test("Selects display with largest intersection area for multi-monitor windows")
    func bestDisplayByOverlapArea() {
        let rightDisplay = DisplayMetrics(
            axFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            axVisibleFrame: CGRect(x: 1512, y: 25, width: 2560, height: 1415),
            primaryScreenHeight: 982
        )

        // Window spans both displays, with 700pt on the right display and 100pt on the primary.
        let spanningWindow = CGRect(x: 1412, y: 200, width: 800, height: 600)
        let selected = CoordinateConverter.bestDisplay(
            forAXRect: spanningWindow,
            in: [primaryDisplay, rightDisplay]
        )

        #expect(selected == rightDisplay)
    }
}

@Suite("LedgeSettings")
@MainActor
struct LedgeSettingsTests {
    @Test("Defaults to automatic hover plus Option key drag-to-group mode")
    func defaultSettings() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)

        #expect(settings.dragToGroupMode == .automaticAndOption)
        #expect(settings.hoverDwellDuration == 0.35)
        #expect(settings.tabBarHeight == 30.0)
        #expect(settings.isPaused == false)
    }

    @Test("Persists changes and restores defaults cleanly")
    func persistenceAndReset() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        settings.dragToGroupMode = .optionOnly
        settings.hoverDwellDuration = 0.6
        settings.tabBarHeight = 36
        settings.isPaused = true

        let reloaded = LedgeSettings(defaults: defaults)
        #expect(reloaded.dragToGroupMode == .optionOnly)
        #expect(reloaded.hoverDwellDuration == 0.6)
        #expect(reloaded.tabBarHeight == 36)
        #expect(reloaded.isPaused == true)

        reloaded.resetToDefaults()
        #expect(reloaded.dragToGroupMode == .automaticAndOption)
        #expect(reloaded.hoverDwellDuration == 0.35)
        #expect(reloaded.tabBarHeight == 30.0)
        #expect(reloaded.isPaused == false)
    }
}

@Suite("TabGroup")
@MainActor
struct TabGroupTests {
    private let sampleFrame = CGRect(x: 100, y: 120, width: 900, height: 600)

    @Test("Cycles active tab forward and backward with wrap-around")
    func cyclingTabsWrapsAround() {
        let group = TabGroup(
            tabs: [
                TabItem(windowID: 1, pid: 10, appName: "Safari", title: "Docs"),
                TabItem(windowID: 2, pid: 11, appName: "Notes", title: "Scratchpad"),
                TabItem(windowID: 3, pid: 12, appName: "Terminal", title: "zsh"),
            ],
            activeWindowID: 1,
            canonicalAXFrame: sampleFrame
        )

        #expect(group.cycleActiveTab(.next) == 2)
        #expect(group.cycleActiveTab(.next) == 3)
        #expect(group.cycleActiveTab(.next) == 1)
        #expect(group.cycleActiveTab(.previous) == 3)
    }

    @Test("Removing the active tab selects an adjacent tab and flags dissolve below two tabs")
    func removeActiveTabFallbackAndDissolve() {
        let group = TabGroup(
            tabs: [
                TabItem(windowID: 1, pid: 10, appName: "Safari", title: "One"),
                TabItem(windowID: 2, pid: 11, appName: "Notes", title: "Two"),
                TabItem(windowID: 3, pid: 12, appName: "Mail", title: "Three"),
            ],
            activeWindowID: 2,
            canonicalAXFrame: sampleFrame
        )

        group.removeTab(windowID: 2)
        #expect(group.activeWindowID == 3)
        #expect(group.shouldDissolve == false)

        group.removeTab(windowID: 3)
        #expect(group.activeWindowID == 1)
        #expect(group.shouldDissolve == true)
    }

    @Test("Reordering moves tabs cleanly while preserving identity")
    func reorderTabs() {
        let group = TabGroup(
            tabs: [
                TabItem(windowID: 10, pid: 1, appName: "A", title: "A"),
                TabItem(windowID: 20, pid: 2, appName: "B", title: "B"),
                TabItem(windowID: 30, pid: 3, appName: "C", title: "C"),
            ],
            activeWindowID: 10,
            canonicalAXFrame: sampleFrame
        )

        #expect(group.moveTab(windowID: 30, toIndex: 0) == true)
        #expect(group.tabs.map(\.windowID) == [30, 10, 20])
        #expect(group.activeWindowID == 10)
    }
}

@Suite("GeometrySyncGuard")
struct GeometrySyncGuardTests {
    @Test("Suppresses echoing notifications until deadline expires")
    func suppressionWindowLifecycle() {
        var guardState = GeometrySyncGuard()

        guardState.markProgrammaticWrite(for: 42, now: 100.0, duration: 0.25)
        #expect(guardState.isSuppressed(windowID: 42, now: 100.10) == true)
        #expect(guardState.isSuppressed(windowID: 42, now: 100.25) == false)
        #expect(guardState.isSuppressed(windowID: 99, now: 100.10) == false)

        // Shorter follow-up duration never shortens a longer active suppression window.
        guardState.markProgrammaticWrite(for: 42, now: 200.0, duration: 0.50)
        guardState.markProgrammaticWrite(for: 42, now: 200.1, duration: 0.10)
        #expect(guardState.isSuppressed(windowID: 42, now: 200.40) == true)

        guardState.purgeExpired(now: 201.0)
        #expect(guardState.isSuppressed(windowID: 42, now: 201.0) == false)
    }
}

@MainActor
private final class SpyTabBarPresenter: TabBarPresenting {
    struct SyncRecord {
        let groupID: UUID
        let activeWindowID: CGWindowID
        let placement: TabBarPlacement?
        let shouldShow: Bool
    }

    var syncRecords: [SyncRecord] = []
    var removedGroupIDs: [UUID] = []
    var didRemoveAllPanels = false

    func syncPanel(
        for group: TabGroup,
        placement: TabBarPlacement?,
        shouldShow: Bool,
        actions: TabBarActions
    ) {
        syncRecords.append(
            SyncRecord(
                groupID: group.id,
                activeWindowID: group.activeWindowID,
                placement: placement,
                shouldShow: shouldShow
            )
        )
    }

    func removePanel(for groupID: UUID) {
        removedGroupIDs.append(groupID)
    }

    func removeAllPanels() {
        didRemoveAllPanels = true
    }
}

@Suite("GroupCoordinator")
@MainActor
struct GroupCoordinatorTests {
    private let display = DisplayMetrics(
        axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
        primaryScreenHeight: 982
    )

    private func makeFixture() throws -> (
        coordinator: GroupCoordinator,
        catalog: WindowCatalog,
        presenter: SpyTabBarPresenter,
        cleanup: () -> Void
    ) {
        let suiteName = "com.raw.Ledge.groupTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let testDisplay = display

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            displayMetricsProvider: { [testDisplay] }
        )

        return (coordinator, catalog, presenter, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test("Creating a group clamps a menu-bar-flush window and presents the shelf")
    func createGroupClampsAndPresents() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let flushWindow = WindowSnapshot(
            windowID: 101,
            pid: 500,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Docs",
            axFrame: CGRect(x: 100, y: 37, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let secondWindow = WindowSnapshot(
            windowID: 102,
            pid: 501,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "Ideas",
            axFrame: CGRect(x: 300, y: 200, width: 700, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        fixture.catalog.seedForTesting(windows: [flushWindow, secondWindow], onScreenWindowIDs: [101, 102])

        let group = try #require(fixture.coordinator.createGroup(from: [101, 102]))
        #expect(group.tabs.map(\.windowID) == [101, 102])
        #expect(group.activeWindowID == 101)
        // Clamped downward by 30pt tabBarHeight so the shelf fits cleanly under the menu bar.
        #expect(group.canonicalAXFrame == CGRect(x: 100, y: 67, width: 900, height: 600))
        #expect(fixture.presenter.syncRecords.last?.shouldShow == true)
        #expect(fixture.presenter.syncRecords.last?.placement?.panelAXFrame == CGRect(x: 100, y: 37, width: 900, height: 30))
    }

    @Test("Switching tabs, hiding off-screen Spaces, and dissolving on close work cleanly")
    func switchHideAndDissolve() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let w1 = WindowSnapshot(
            windowID: 201,
            pid: 600,
            bundleIdentifier: nil,
            appName: "Finder",
            title: "Projects",
            axFrame: CGRect(x: 120, y: 150, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 202,
            pid: 601,
            bundleIdentifier: nil,
            appName: "Terminal",
            title: "Ledge",
            axFrame: CGRect(x: 220, y: 180, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        fixture.catalog.seedForTesting(windows: [w1, w2], onScreenWindowIDs: [201, 202])

        let group = try #require(fixture.coordinator.createGroup(from: [201, 202]))
        fixture.coordinator.switchTab(in: group.id, to: 202)
        #expect(group.activeWindowID == 202)
        #expect(fixture.presenter.syncRecords.last?.activeWindowID == 202)
        #expect(fixture.presenter.syncRecords.last?.shouldShow == true)

        // Simulate switching to another Space where neither window is on-screen.
        fixture.catalog.seedForTesting(windows: [w1, w2], onScreenWindowIDs: [])
        fixture.coordinator.handleActiveSpaceOrDisplayChanged()
        #expect(fixture.presenter.syncRecords.last?.shouldShow == false)

        // Closing one window in a 2-tab group dissolves the group and removes its floating shelf.
        fixture.coordinator.handleWindowDestroyed(windowID: 201)
        #expect(fixture.coordinator.groups.isEmpty)
        #expect(fixture.presenter.removedGroupIDs.contains(group.id))
    }

    @Test("Terminating an owning application removes its tabs and dissolves empty groups")
    func applicationTerminationCleanup() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let w1 = WindowSnapshot(
            windowID: 301,
            pid: 700,
            bundleIdentifier: nil,
            appName: "AppA",
            title: "A1",
            axFrame: CGRect(x: 100, y: 160, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 302,
            pid: 700,
            bundleIdentifier: nil,
            appName: "AppA",
            title: "A2",
            axFrame: CGRect(x: 100, y: 160, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let w3 = WindowSnapshot(
            windowID: 303,
            pid: 701,
            bundleIdentifier: nil,
            appName: "AppB",
            title: "B1",
            axFrame: CGRect(x: 100, y: 160, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        fixture.catalog.seedForTesting(windows: [w1, w2, w3], onScreenWindowIDs: [301, 302, 303])

        let group = try #require(fixture.coordinator.createGroup(from: [301, 302, 303]))
        fixture.coordinator.handleApplicationTerminated(pid: 700)

        // Only 1 tab (303) remains, so the group dissolves cleanly.
        #expect(fixture.coordinator.groups.isEmpty)
        #expect(fixture.presenter.removedGroupIDs.contains(group.id))
    }

    @Test("Merging windows via Drag-to-Group anchors at target frame and supports group-to-group merge")
    func dragToGroupMergeVariants() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let targetFrame = CGRect(x: 400, y: 200, width: 850, height: 550)
        let w1 = WindowSnapshot(
            windowID: 401,
            pid: 800,
            bundleIdentifier: nil,
            appName: "Safari",
            title: "Target",
            axFrame: targetFrame,
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 402,
            pid: 801,
            bundleIdentifier: nil,
            appName: "Notes",
            title: "Dragged",
            axFrame: CGRect(x: 50, y: 100, width: 600, height: 400),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let w3 = WindowSnapshot(
            windowID: 403,
            pid: 802,
            bundleIdentifier: nil,
            appName: "Terminal",
            title: "Shell A",
            axFrame: CGRect(x: 80, y: 120, width: 700, height: 420),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        let w4 = WindowSnapshot(
            windowID: 404,
            pid: 803,
            bundleIdentifier: nil,
            appName: "Finder",
            title: "Shell B",
            axFrame: CGRect(x: 80, y: 120, width: 700, height: 420),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 3
        )
        fixture.catalog.seedForTesting(windows: [w1, w2, w3, w4], onScreenWindowIDs: [401, 402, 403, 404])

        // 1) Ungrouped dragged (402) onto ungrouped target (401) -> anchors at 401's frame, activates 402.
        let groupA = try #require(
            fixture.coordinator.mergeWindowOrGroup(402, ontoTargetWindow: 401, targetGroupID: nil)
        )
        #expect(groupA.canonicalAXFrame == targetFrame)
        #expect(groupA.tabs.map(\.windowID) == [401, 402])
        #expect(groupA.activeWindowID == 402)

        // 2) Create a second group [403, 404] and drag it onto groupA.
        let groupB = try #require(fixture.coordinator.createGroup(from: [403, 404]))
        let merged = try #require(
            fixture.coordinator.mergeWindowOrGroup(403, ontoTargetWindow: 402, targetGroupID: groupA.id)
        )
        #expect(merged.id == groupA.id)
        #expect(merged.tabs.map(\.windowID) == [401, 402, 403, 404])
        #expect(merged.activeWindowID == 403)
        #expect(fixture.coordinator.groups.count == 1)
        #expect(fixture.presenter.removedGroupIDs.contains(groupB.id))

        // 3) Drag-out-to-detach removes 403 cleanly while leaving 3 remaining tabs.
        fixture.coordinator.detachWindow(403, toAXDropPoint: CGPoint(x: 900, y: 500))
        #expect(merged.tabs.map(\.windowID) == [401, 402, 404])
        #expect(fixture.coordinator.isWindowGrouped(403) == false)
    }

    @Test("Drag-drop candidates exclude dragged group members and expose active tab shelves")
    func dragDropCandidatesFiltering() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let w1 = WindowSnapshot(
            windowID: 501,
            pid: 900,
            bundleIdentifier: nil,
            appName: "Safari",
            title: "A",
            axFrame: CGRect(x: 100, y: 150, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 502,
            pid: 901,
            bundleIdentifier: nil,
            appName: "Notes",
            title: "B",
            axFrame: CGRect(x: 100, y: 150, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let w3 = WindowSnapshot(
            windowID: 503,
            pid: 902,
            bundleIdentifier: nil,
            appName: "Terminal",
            title: "C",
            axFrame: CGRect(x: 600, y: 200, width: 700, height: 450),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        fixture.catalog.seedForTesting(windows: [w1, w2, w3], onScreenWindowIDs: [501, 502, 503])

        let group = try #require(fixture.coordinator.createGroup(from: [501, 502]))

        // When dragging ungrouped window 503, only active tab 501 represents the group (with shelf rect).
        let candidatesFor503 = fixture.coordinator.dragDropCandidates(excluding: 503)
        #expect(candidatesFor503.count == 1)
        #expect(candidatesFor503[0].targetWindowID == 501)
        #expect(candidatesFor503[0].targetGroupID == group.id)
        #expect(candidatesFor503[0].tabBarAXFrame == CGRect(x: 100, y: 120, width: 800, height: 30))

        // When dragging 501 (in group), 502 is excluded because it's in the same group; only 503 remains.
        let candidatesFor501 = fixture.coordinator.dragDropCandidates(excluding: 501)
        #expect(candidatesFor501.map(\.targetWindowID) == [503])
    }

    @Test("Moving a grouped window near the menu bar clamps it below the shelf and shelf-dragging translates cleanly")
    func moveNearMenuBarClampsAndShelfDragMovesGroup() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let w1 = WindowSnapshot(
            windowID: 511,
            pid: 910,
            bundleIdentifier: "com.google.Chrome",
            appName: "Chrome",
            title: "Tab A",
            axFrame: CGRect(x: 120, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 512,
            pid: 910,
            bundleIdentifier: "com.google.Chrome",
            appName: "Chrome",
            title: "Tab B",
            axFrame: CGRect(x: 160, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        fixture.catalog.seedForTesting(windows: [w1, w2], onScreenWindowIDs: [511, 512])

        let group = try #require(fixture.coordinator.createGroup(from: [511, 512]))
        #expect(group.canonicalAXFrame == CGRect(x: 120, y: 180, width: 900, height: 600))

        // User drags Chrome up flush against the menu bar (display visibleTopY = 37, tabBarHeight = 30 -> min top = 67).
        fixture.coordinator.handleLiveDragFrameUpdate(
            windowID: 511,
            axFrame: CGRect(x: 120, y: 40, width: 900, height: 600)
        )
        // On mouse-up, flushDeferredSync clamps the window down to y = 67 so the tab shelf sits cleanly above it.
        fixture.coordinator.flushDeferredSync(for: group.id)
        #expect(group.canonicalAXFrame.origin.y == 67)
        #expect(fixture.presenter.syncRecords.last?.placement?.panelAXFrame == CGRect(x: 120, y: 37, width: 900, height: 30))

        // Direct drag from the floating tab shelf moves the group downward smoothly...
        fixture.coordinator.beginShelfDrag(for: group.id)
        #expect(fixture.coordinator.isShelfDragActive)
        fixture.coordinator.updateShelfDrag(for: group.id, deltaAX: CGSize(width: 80, height: 100))
        #expect(group.canonicalAXFrame == CGRect(x: 200, y: 167, width: 900, height: 600))

        // ...and attempting to drag upward into the menu bar clamps at y = 67 so the shelf never overlaps the window.
        fixture.coordinator.updateShelfDrag(for: group.id, deltaAX: CGSize(width: 80, height: -200))
        #expect(group.canonicalAXFrame.origin.y == 67)
        #expect(group.canonicalAXFrame.origin.x == 200)

        fixture.coordinator.endShelfDrag(for: group.id)
        #expect(!fixture.coordinator.isShelfDragActive)
    }
}

@Suite("DragToGroupEngine")
struct DragToGroupEngineTests {
    private let display = DisplayMetrics(
        axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
        primaryScreenHeight: 982
    )

    @Test("Distinguishes window title-bar moves from window resizes and minor jitter")
    func classifiesMoveVsResize() {
        let initial = CGRect(x: 100, y: 150, width: 800, height: 600)

        // Small jitter (< 6pt) is not yet a move drag.
        #expect(
            DragToGroupEngine.isWindowMoveDrag(
                initialAXFrame: initial,
                currentAXFrame: CGRect(x: 103, y: 152, width: 800, height: 600)
            ) == false
        )

        // Clear translation with constant size is a move drag.
        #expect(
            DragToGroupEngine.isWindowMoveDrag(
                initialAXFrame: initial,
                currentAXFrame: CGRect(x: 140, y: 180, width: 800, height: 600)
            ) == true
        )

        // Edge resize changes size and must not trigger Drag-to-Group.
        #expect(
            DragToGroupEngine.isWindowMoveDrag(
                initialAXFrame: initial,
                currentAXFrame: CGRect(x: 90, y: 150, width: 810, height: 600)
            ) == false
        )
    }

    @Test("Automatic + Option mode dwells without Option and snaps immediately with Option")
    func automaticAndOptionActivation() {
        var engine = DragToGroupEngine()
        let target = DragDropCandidate(
            targetWindowID: 77,
            targetGroupID: nil,
            targetTabCount: 1,
            windowAXFrame: CGRect(x: 200, y: 160, width: 900, height: 600),
            tabBarAXFrame: nil,
            appName: "Safari",
            title: "Docs"
        )
        let titleBarPoint = CGPoint(x: 450, y: 175)

        // Initial hover without Option waits for dwell duration.
        let first = engine.evaluate(
            cursorAXPoint: titleBarPoint,
            isOptionPressed: false,
            mode: .automaticAndOption,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 10.0
        )
        if case let .hoveringPendingDwell(targetID, remaining) = first {
            #expect(targetID == 77)
            #expect(abs(remaining - 0.35) < 0.001)
        } else {
            Issue.record("Expected hoveringPendingDwell, got \(first)")
        }

        // After dwell duration elapses, target arms cleanly.
        let afterDwell = engine.evaluate(
            cursorAXPoint: titleBarPoint,
            isOptionPressed: false,
            mode: .automaticAndOption,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 10.40
        )
        if case let .armed(match) = afterDwell {
            #expect(match.targetWindowID == 77)
            #expect(match.previewPlacement.panelAXFrame == CGRect(x: 200, y: 130, width: 900, height: 30))
        } else {
            Issue.record("Expected armed match after dwell, got \(afterDwell)")
        }

        // Reset and verify holding Option arms immediately with 0s dwell.
        engine.reset()
        let withOption = engine.evaluate(
            cursorAXPoint: titleBarPoint,
            isOptionPressed: true,
            mode: .automaticAndOption,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 20.0
        )
        if case let .armed(match) = withOption {
            #expect(match.targetWindowID == 77)
        } else {
            Issue.record("Expected immediate armed match with Option held, got \(withOption)")
        }
    }

    @Test("Option-only and disabled modes respect user configuration")
    func optionOnlyAndDisabledModes() {
        var engine = DragToGroupEngine()
        let target = DragDropCandidate(
            targetWindowID: 88,
            targetGroupID: UUID(),
            targetTabCount: 3,
            windowAXFrame: CGRect(x: 300, y: 200, width: 800, height: 500),
            tabBarAXFrame: CGRect(x: 300, y: 170, width: 800, height: 30),
            appName: "Notes",
            title: "Work"
        )
        // Point inside the existing group's floating tab shelf.
        let shelfPoint = CGPoint(x: 500, y: 185)

        // Option-only without Option stays unarmed.
        let noOption = engine.evaluate(
            cursorAXPoint: shelfPoint,
            isOptionPressed: false,
            mode: .optionOnly,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 1.0
        )
        #expect(noOption == .none)

        // Option-only with Option arms immediately on the existing shelf.
        let withOption = engine.evaluate(
            cursorAXPoint: shelfPoint,
            isOptionPressed: true,
            mode: .optionOnly,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 1.1
        )
        if case let .armed(match) = withOption {
            #expect(match.targetGroupID == target.targetGroupID)
            #expect(match.label == "Add to group (3 tabs)")
        } else {
            Issue.record("Expected armed match in optionOnly mode, got \(withOption)")
        }

        // Disabled mode never arms even with Option held.
        let disabled = engine.evaluate(
            cursorAXPoint: shelfPoint,
            isOptionPressed: true,
            mode: .disabled,
            hoverDwellDuration: 0.35,
            tabBarHeight: 30,
            candidates: [target],
            displays: [display],
            now: 1.2
        )
        #expect(disabled == .none)
    }
}

@Suite("Phase 5: Exclusions, Profiles & Synchronized Minimize")
@MainActor
struct Phase5FeaturesTests {
    private let display = DisplayMetrics(
        axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
        primaryScreenHeight: 982
    )

    @Test("Exclusions and saved group profiles persist across reloads")
    func exclusionsAndProfilesPersistence() throws {
        let suiteName = "com.raw.Ledge.phase5.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        #expect(settings.globalShortcutsEnabled == true)
        #expect(settings.syncMinimizeForGroup == true)

        settings.addExcludedBundleIdentifier("com.apple.Calculator")
        settings.addExcludedBundleIdentifier("COM.APPLE.CALCULATOR")
        #expect(settings.excludedBundleIdentifiers == ["com.apple.Calculator"])
        #expect(settings.isBundleExcluded("com.apple.calculator") == true)

        let profile = SavedGroupProfile(
            name: "Dev Stack",
            appEntries: [
                SavedAppEntry(bundleIdentifier: "com.apple.dt.Xcode", appName: "Xcode"),
                SavedAppEntry(bundleIdentifier: "com.apple.Terminal", appName: "Terminal"),
            ],
            savedAXFrame: CGRect(x: 80, y: 90, width: 1200, height: 800)
        )
        settings.addProfile(profile)
        settings.renameProfile(id: profile.id, to: "Coding Workspace")

        let reloaded = LedgeSettings(defaults: defaults)
        #expect(reloaded.isBundleExcluded("com.apple.Calculator") == true)
        #expect(reloaded.savedProfiles.count == 1)
        #expect(reloaded.savedProfiles[0].name == "Coding Workspace")
        #expect(reloaded.savedProfiles[0].savedAXFrame == CGRect(x: 80, y: 90, width: 1200, height: 800))

        reloaded.removeExcludedBundleIdentifier("com.apple.calculator")
        reloaded.removeProfile(id: profile.id)
        #expect(reloaded.excludedBundleIdentifiers.isEmpty)
        #expect(reloaded.savedProfiles.isEmpty)
    }

    @Test("Synchronized minimize hides sibling tabs and restores them together")
    func synchronizedGroupMinimizeAndRestore() throws {
        let suiteName = "com.raw.Ledge.phase5.min.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let testDisplay = display

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            displayMetricsProvider: { [testDisplay] }
        )

        let w1 = WindowSnapshot(
            windowID: 601,
            pid: 910,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Docs",
            axFrame: CGRect(x: 120, y: 150, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 602,
            pid: 911,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "Scratch",
            axFrame: CGRect(x: 120, y: 150, width: 800, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        catalog.seedForTesting(windows: [w1, w2], onScreenWindowIDs: [601, 602])

        let group = try #require(coordinator.createGroup(from: [601, 602]))
        #expect(presenter.syncRecords.last?.shouldShow == true)

        // Minimizing the active tab (601) minimizes sibling (602) and hides the shelf.
        coordinator.handleWindowMinimized(windowID: 601, isMinimized: true)
        #expect(group.tabs.allSatisfy { $0.isMinimized })
        #expect(presenter.syncRecords.last?.shouldShow == false)

        // Restoring tab 602 restores both tabs, activates 602, and brings the shelf back.
        coordinator.handleWindowMinimized(windowID: 602, isMinimized: false)
        #expect(group.tabs.allSatisfy { !$0.isMinimized })
        #expect(group.activeWindowID == 602)
        #expect(presenter.syncRecords.last?.shouldShow == true)
    }

    @Test("Saving a group profile, finding focused group by z-order, and matching windows")
    func profileSavingFocusedGroupAndWindowMatching() throws {
        let suiteName = "com.raw.Ledge.phase5.prof.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let testDisplay = display

        let groupCoordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            displayMetricsProvider: { [testDisplay] }
        )
        let appCoordinator = AppCoordinator(
            settings: settings,
            windowCatalog: catalog,
            groupCoordinator: groupCoordinator
        )

        let s1 = WindowSnapshot(
            windowID: 701,
            pid: 1001,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Window 1",
            axFrame: CGRect(x: 100, y: 140, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        let s2 = WindowSnapshot(
            windowID: 702,
            pid: 1002,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            title: "Shell",
            axFrame: CGRect(x: 100, y: 140, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 3
        )
        let s3 = WindowSnapshot(
            windowID: 703,
            pid: 1003,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "N1",
            axFrame: CGRect(x: 300, y: 180, width: 700, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let s4 = WindowSnapshot(
            windowID: 704,
            pid: 1004,
            bundleIdentifier: "com.apple.Mail",
            appName: "Mail",
            title: "Inbox",
            axFrame: CGRect(x: 300, y: 180, width: 700, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        catalog.seedForTesting(windows: [s3, s4, s1, s2], onScreenWindowIDs: [703, 704, 701, 702])

        let backGroup = try #require(groupCoordinator.createGroup(from: [701, 702]))
        let frontGroup = try #require(groupCoordinator.createGroup(from: [703, 704]))

        // Group with lowest z-order index (703) is selected as the active focused group.
        #expect(groupCoordinator.activeFocusedGroup()?.id == frontGroup.id)

        // Saving a group creates a profile with bundle identifiers and auto-generated name.
        let saved = try #require(groupCoordinator.saveGroupProfile(for: backGroup.id))
        #expect(saved.name == "Safari + Terminal")
        #expect(saved.appEntries.map(\.bundleIdentifier) == ["com.apple.Safari", "com.apple.Terminal"])

        // Matching resolves open windows in profile order.
        let matched = appCoordinator.matchWindows(for: saved.appEntries, in: [s3, s4, s1, s2])
        #expect(matched == [701, 702])

        // Excluding Safari removes 701 from backGroup and dissolves backGroup.
        groupCoordinator.removeWindows(matchingBundleIdentifier: "com.apple.Safari")
        #expect(groupCoordinator.group(id: backGroup.id) == nil)
        #expect(groupCoordinator.group(id: frontGroup.id) != nil)
    }

    @Test("Groups on another virtual desktop survive pruning while off-Space and dissolve only when closed")
    func groupsSurviveSwitchingSpacesAndPruneOnlyWhenActuallyClosed() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )
        let groupCoordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            displayMetricsProvider: { [display] }
        )
        let appCoordinator = AppCoordinator(
            settings: settings,
            windowCatalog: catalog,
            groupCoordinator: groupCoordinator
        )

        let space1WindowA = WindowSnapshot(
            windowID: 801,
            pid: 2001,
            bundleIdentifier: "com.google.Chrome",
            appName: "Chrome",
            title: "Docs",
            axFrame: CGRect(x: 100, y: 120, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let space1WindowB = WindowSnapshot(
            windowID: 802,
            pid: 2002,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            title: "Shell",
            axFrame: CGRect(x: 120, y: 140, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let space2Window = WindowSnapshot(
            windowID: 803,
            pid: 2003,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "Scratchpad",
            axFrame: CGRect(x: 200, y: 160, width: 700, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )

        // Start on Space 1 and group 801 + 802.
        catalog.seedForTesting(
            windows: [space1WindowA, space1WindowB],
            onScreenWindowIDs: [801, 802],
            existingWindowIDs: [801, 802, 803]
        )
        let group = try #require(groupCoordinator.createGroup(from: [801, 802]))
        #expect(presenter.syncRecords.last?.shouldShow == true)

        // Switch to Space 2: kAXWindowsAttribute only returns Space 2's window (803),
        // while WindowServer still reports 801 & 802 alive across Spaces.
        catalog.seedForTesting(
            windows: [space2Window],
            onScreenWindowIDs: [803],
            existingWindowIDs: [801, 802, 803]
        )
        appCoordinator.pruneClosedGroupedWindows()
        groupCoordinator.handleActiveSpaceOrDisplayChanged()

        // Group MUST stay intact while its floating shelf hides on Space 2.
        #expect(groupCoordinator.group(id: group.id) != nil)
        #expect(groupCoordinator.group(id: group.id)?.tabs.map { $0.windowID } == [801, 802])
        #expect(presenter.syncRecords.last?.shouldShow == false)

        // Switch back to Space 1: the group's floating shelf reappears immediately.
        catalog.seedForTesting(
            windows: [space1WindowA, space1WindowB],
            onScreenWindowIDs: [801, 802],
            existingWindowIDs: [801, 802, 803]
        )
        groupCoordinator.handleActiveSpaceOrDisplayChanged()
        #expect(presenter.syncRecords.last?.shouldShow == true)

        // Now actually close window 802 (it disappears from WindowServer across all Spaces).
        catalog.seedForTesting(
            windows: [space1WindowA],
            onScreenWindowIDs: [801],
            existingWindowIDs: [801, 803]
        )
        appCoordinator.pruneClosedGroupedWindows()
        #expect(groupCoordinator.group(id: group.id) == nil)
    }
}


