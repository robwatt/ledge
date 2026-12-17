import AppKit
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

    @Test("Tab bar floats above window with vertical air gap and horizontal inset when space below menu bar is available")
    func tabBarPlacementWithClearance() {
        let windowAXFrame = CGRect(x: 200, y: 180, width: 900, height: 600)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: windowAXFrame,
            tabBarHeight: 30,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        #expect(placement?.adjustedWindowAXFrame == nil)
        // Inset by 6pt on each side (x: 206, width: 888) and separated by 5pt vertical air gap (y: 180 - 30 - 5 = 145).
        #expect(placement?.panelAXFrame == CGRect(x: 206, y: 145, width: 888, height: 30))
        // AppKit y = 982 - 145 - 30 = 807
        #expect(placement?.panelAppKitFrame == CGRect(x: 206, y: 807, width: 888, height: 30))
    }

    @Test("Tab bar clamps below menu bar and nudges flush window downward preserving air gap")
    func tabBarPlacementClampsAtMenuBar() {
        // Window is flush against the bottom of the 37pt menu bar.
        let flushWindowAXFrame = CGRect(x: 100, y: 37, width: 800, height: 500)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: flushWindowAXFrame,
            tabBarHeight: 30,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        #expect(placement?.panelAXFrame == CGRect(x: 106, y: 37, width: 788, height: 30))
        // Required window top = 37 + 30 (tabBarHeight) + 5 (verticalGap) = 72
        #expect(placement?.adjustedWindowAXFrame == CGRect(x: 100, y: 72, width: 800, height: 500))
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
        #expect(placement?.panelAXFrame == CGRect(x: 6, y: 37, width: 1500, height: 30))
        // Adjusted top = 72, remaining visible height = 982 - 72 = 910
        #expect(placement?.adjustedWindowAXFrame == CGRect(x: 0, y: 72, width: 1512, height: 910))
    }

    @Test("Narrow windows clamp horizontal inset so floating shelf preserves minimum usable width")
    func tabBarPlacementClampsInsetForNarrowWindow() {
        let narrowWindow = CGRect(x: 100, y: 200, width: 184, height: 400)
        let placement = CoordinateConverter.tabBarPlacement(
            forWindowAXFrame: narrowWindow,
            tabBarHeight: 32,
            displays: [primaryDisplay]
        )

        #expect(placement != nil)
        // Only 2pt per side can be inset before hitting the 180pt minimum width floor.
        #expect(placement?.panelAXFrame == CGRect(x: 102, y: 163, width: 180, height: 32))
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
        #expect(settings.tabBarHeight == 32.0)
        #expect(settings.shelfBackgroundOpacity == 0.85)
        #expect(settings.shelfAppearance == .system)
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
        settings.shelfBackgroundOpacity = 0.45
        settings.shelfAppearance = .dark
        settings.isPaused = true

        let reloaded = LedgeSettings(defaults: defaults)
        #expect(reloaded.dragToGroupMode == .optionOnly)
        #expect(reloaded.hoverDwellDuration == 0.6)
        #expect(reloaded.tabBarHeight == 36)
        #expect(reloaded.shelfBackgroundOpacity == 0.45)
        #expect(reloaded.shelfAppearance == .dark)
        #expect(reloaded.isPaused == true)

        reloaded.shelfAppearance = .light
        #expect(LedgeSettings(defaults: defaults).shelfAppearance == .light)

        // Clamps out-of-range opacity values safely.
        reloaded.shelfBackgroundOpacity = 1.8
        #expect(reloaded.shelfBackgroundOpacity == 1.0)
        reloaded.shelfBackgroundOpacity = -0.3
        #expect(reloaded.shelfBackgroundOpacity == 0.0)

        reloaded.resetToDefaults()
        #expect(reloaded.dragToGroupMode == .automaticAndOption)
        #expect(reloaded.hoverDwellDuration == 0.35)
        #expect(reloaded.tabBarHeight == 32.0)
        #expect(reloaded.shelfBackgroundOpacity == 0.85)
        #expect(reloaded.shelfAppearance == .system)
        #expect(reloaded.isPaused == false)
    }

    @Test("ShelfAppearance maps cleanly to AppKit NSAppearance overrides")
    func shelfAppearanceMapping() {
        #expect(ShelfAppearance.system.nsAppearance == nil)
        #expect(ShelfAppearance.light.nsAppearance?.name == .aqua)
        #expect(ShelfAppearance.dark.nsAppearance?.name == .darkAqua)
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
        let allowCrossSpaceMove: Bool
    }

    struct FastFrameUpdate {
        let groupID: UUID
        let appKitFrame: CGRect
    }

    var syncRecords: [SyncRecord] = []
    var fastFrameUpdates: [FastFrameUpdate] = []
    var removedGroupIDs: [UUID] = []
    var didRemoveAllPanels = false

    func syncPanel(
        for group: TabGroup,
        placement: TabBarPlacement?,
        shouldShow: Bool,
        allowCrossSpaceMove: Bool,
        actions: TabBarActions
    ) {
        syncRecords.append(
            SyncRecord(
                groupID: group.id,
                activeWindowID: group.activeWindowID,
                placement: placement,
                shouldShow: shouldShow,
                allowCrossSpaceMove: allowCrossSpaceMove
            )
        )
    }

    func updatePanelFrame(for groupID: UUID, appKitFrame: CGRect) {
        fastFrameUpdates.append(FastFrameUpdate(groupID: groupID, appKitFrame: appKitFrame))
    }

    func removePanel(for groupID: UUID) {
        removedGroupIDs.append(groupID)
    }

    func removeAllPanels() {
        didRemoveAllPanels = true
    }
}

@MainActor
private final class SpyAppVisibilityController: AppVisibilityControlling {
    var hiddenPIDs: Set<pid_t> = []
    var hideCalls: [pid_t] = []
    var unhideCalls: [pid_t] = []

    @discardableResult
    func hideApplication(pid: pid_t) -> Bool {
        hideCalls.append(pid)
        hiddenPIDs.insert(pid)
        return true
    }

    @discardableResult
    func unhideApplication(pid: pid_t) -> Bool {
        unhideCalls.append(pid)
        hiddenPIDs.remove(pid)
        return true
    }

    func isApplicationRunning(pid: pid_t) -> Bool {
        true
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
        // Clamped downward by 32pt tabBarHeight + 5pt air gap so the floating shelf fits cleanly under the menu bar.
        #expect(group.canonicalAXFrame == CGRect(x: 100, y: 74, width: 900, height: 600))
        #expect(fixture.presenter.syncRecords.last?.shouldShow == true)
        #expect(fixture.presenter.syncRecords.last?.placement?.panelAXFrame == CGRect(x: 106, y: 37, width: 888, height: 32))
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
        // Window top = 150; floating shelf height = 32, air gap = 5, inset = 6 -> (106, 113, 788, 32).
        #expect(candidatesFor503[0].tabBarAXFrame == CGRect(x: 106, y: 113, width: 788, height: 32))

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

        // User drags Chrome up flush against the menu bar (display visibleTopY = 37, tabBarHeight = 32, airGap = 5 -> min top = 74).
        fixture.coordinator.handleLiveDragFrameUpdate(
            windowID: 511,
            axFrame: CGRect(x: 120, y: 40, width: 900, height: 600)
        )
        // On mouse-up, flushDeferredSync clamps the window down to y = 74 so the tab shelf floats cleanly above it.
        fixture.coordinator.flushDeferredSync(for: group.id)
        #expect(group.canonicalAXFrame.origin.y == 74)
        #expect(fixture.presenter.syncRecords.last?.placement?.panelAXFrame == CGRect(x: 126, y: 37, width: 888, height: 32))

        // Direct drag from the floating tab shelf moves the group downward smoothly...
        fixture.coordinator.beginShelfDrag(for: group.id)
        #expect(fixture.coordinator.isShelfDragActive)
        fixture.coordinator.updateShelfDrag(for: group.id, deltaAX: CGSize(width: 80, height: 100))
        #expect(group.canonicalAXFrame == CGRect(x: 200, y: 174, width: 900, height: 600))

        // ...and attempting to drag upward into the menu bar clamps at y = 74 so the shelf never overlaps the window.
        fixture.coordinator.updateShelfDrag(for: group.id, deltaAX: CGSize(width: 80, height: -200))
        #expect(group.canonicalAXFrame.origin.y == 74)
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
            // Floating preview shelf is inset 6pt on each side and separated by 5pt vertical air gap.
            #expect(match.previewPlacement.panelAXFrame == CGRect(x: 206, y: 125, width: 888, height: 30))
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

    @Test("Fast drag tracking updates panel frame without full sync rebuilds and hides inactive cross-app tabs")
    func fastDragTrackingAndHybridAppHiding() throws {
        let suiteName = "com.raw.Ledge.dragHide.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let visibility = SpyAppVisibilityController()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )
        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            visibilityController: visibility,
            displayMetricsProvider: { [display] }
        )

        let chrome = WindowSnapshot(
            windowID: 901,
            pid: 3001,
            bundleIdentifier: "com.google.Chrome",
            appName: "Chrome",
            title: "Docs",
            axFrame: CGRect(x: 100, y: 150, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let appStore = WindowSnapshot(
            windowID: 902,
            pid: 3002,
            bundleIdentifier: "com.apple.AppStore",
            appName: "App Store",
            title: "App Store",
            axFrame: CGRect(x: 140, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let finderGrouped = WindowSnapshot(
            windowID: 903,
            pid: 3003,
            bundleIdentifier: "com.apple.finder",
            appName: "Finder",
            title: "Downloads",
            axFrame: CGRect(x: 180, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        let finderUngrouped = WindowSnapshot(
            windowID: 904,
            pid: 3003,
            bundleIdentifier: "com.apple.finder",
            appName: "Finder",
            title: "Desktop",
            axFrame: CGRect(x: 500, y: 200, width: 700, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 3
        )
        catalog.seedForTesting(
            windows: [chrome, appStore, finderGrouped, finderUngrouped],
            onScreenWindowIDs: [901, 902, 903, 904]
        )

        // Grouping Chrome (active) + App Store (no other windows) + Finder (has ungrouped window 904):
        // App Store (3002) is hidden; Chrome (active, 3001) and Finder (has ungrouped 904, 3003) remain visible.
        let group = try #require(coordinator.createGroup(from: [901, 902, 903]))
        #expect(visibility.hiddenPIDs == [3002])
        #expect(coordinator.hiddenByLedgePIDs == [3002])

        // Fast drag frame update uses `updatePanelFrame` without triggering a full `syncPanel`.
        let syncCountBeforeDrag = presenter.syncRecords.count
        coordinator.handleFastDragFrameUpdate(
            windowID: 901,
            axFrame: CGRect(x: 320, y: 240, width: 900, height: 600),
            displays: [display]
        )
        #expect(presenter.syncRecords.count == syncCountBeforeDrag)
        #expect(presenter.fastFrameUpdates.count == 1)
        #expect(presenter.fastFrameUpdates.last?.groupID == group.id)
        // Window AX top = 240, height = 32, air gap = 5, inset = 6 -> AX (326, 203, 888, 32)
        // AppKit y = 982 - 203 - 32 = 747
        #expect(presenter.fastFrameUpdates.last?.appKitFrame == CGRect(x: 326, y: 747, width: 888, height: 32))

        // Predicted drag update repositions only the panel without altering canonicalAXFrame.
        let canonicalBeforePrediction = group.canonicalAXFrame
        coordinator.updatePanelForPredictedDragFrame(
            windowID: 901,
            axFrame: CGRect(x: 340, y: 240, width: 900, height: 600),
            displays: [display]
        )
        #expect(group.canonicalAXFrame == canonicalBeforePrediction)
        #expect(presenter.fastFrameUpdates.last?.appKitFrame == CGRect(x: 346, y: 747, width: 888, height: 32))

        // External unhide/activate (e.g. Cmd+Tab or Dock click on hidden App Store 3002) switches to tab 902
        // and hides Chrome (3001) instead.
        let handled = coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 3002)
        #expect(handled == true)
        #expect(group.activeWindowID == 902)
        #expect(visibility.hiddenPIDs == [3001])

        // Pausing (hideAllPanels) unhides all hidden apps so nothing is stranded invisible.
        coordinator.hideAllPanels()
        #expect(visibility.hiddenPIDs.isEmpty)
        #expect(coordinator.hiddenByLedgePIDs.isEmpty)
    }

    @Test("Never hides an app that owns another ungrouped window on any Space and unhides when a new ungrouped window opens")
    func multiWindowAppNeverHidesOtherWindows() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let visibility = SpyAppVisibilityController()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            visibilityController: visibility,
            displayMetricsProvider: { [display] }
        )

        // Chrome (pid 4001) has window 1001 on the current Space and window 1002 on another Space
        // (so `catalog.windows` only contains 1001, while live WindowServer reports {1001, 1002}).
        let finder = WindowSnapshot(
            windowID: 1000,
            pid: 4000,
            bundleIdentifier: "com.apple.finder",
            appName: "Finder",
            title: "Desktop",
            axFrame: CGRect(x: 200, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let chromeGrouped = WindowSnapshot(
            windowID: 1001,
            pid: 4001,
            bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Docs",
            axFrame: CGRect(x: 220, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let notesSingle = WindowSnapshot(
            windowID: 1003,
            pid: 4002,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "Scratchpad",
            axFrame: CGRect(x: 240, y: 220, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )

        catalog.seedForTesting(
            windows: [finder, chromeGrouped, notesSingle],
            onScreenWindowIDs: [1000, 1001, 1003],
            liveWindowIDsByPID: [
                4000: [1000],
                4001: [1001, 1002], // Second Chrome window lives on another Space / ungrouped
                4002: [1003],
            ]
        )

        // Finder is active; Notes (single window) can be safely hidden, while Chrome MUST NOT be hidden.
        let group = try #require(coordinator.createGroup(from: [1000, 1001, 1003]))
        #expect(visibility.hiddenPIDs == [4002])
        #expect(!visibility.hiddenPIDs.contains(4001))
        #expect(!coordinator.hiddenByLedgePIDs.contains(4001))

        // If Notes (currently hidden because it had 1 window) opens a brand-new ungrouped window 1004,
        // Ledge immediately unhides Notes and does NOT hijack the active Finder tab on activation.
        catalog.seedForTesting(
            windows: [finder, chromeGrouped, notesSingle],
            onScreenWindowIDs: [1000, 1001, 1003, 1004],
            liveWindowIDsByPID: [
                4000: [1000],
                4001: [1001, 1002],
                4002: [1003, 1004],
            ]
        )
        let hijacked = coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 4002)
        #expect(hijacked == false)
        #expect(group.activeWindowID == 1000)
        #expect(visibility.hiddenPIDs.isEmpty)
        #expect(coordinator.hiddenByLedgePIDs.isEmpty)

        // Re-verify `handleWindowCreated` also immediately unhides if an app opens a second window.
        catalog.seedForTesting(
            windows: [finder, chromeGrouped, notesSingle],
            onScreenWindowIDs: [1000, 1001, 1003],
            liveWindowIDsByPID: [
                4000: [1000],
                4001: [1001, 1002],
                4002: [1003],
            ]
        )
        coordinator.switchTab(in: group.id, to: 1001)
        coordinator.switchTab(in: group.id, to: 1000)
        #expect(visibility.hiddenPIDs == [4002])

        catalog.seedForTesting(
            windows: [finder, chromeGrouped, notesSingle],
            onScreenWindowIDs: [1000, 1001, 1003, 1005],
            liveWindowIDsByPID: [
                4000: [1000],
                4001: [1001, 1002],
                4002: [1003, 1005],
            ]
        )
        coordinator.handleWindowCreated(pid: 4002)
        #expect(visibility.hiddenPIDs.isEmpty)
        #expect(coordinator.hiddenByLedgePIDs.isEmpty)
    }

    @Test("Detaching a tab clears stale shelf drag state and preserves remaining multi-tab group while unhiding")
    func detachClearsShelfDragAndKeepsRemainingGroupVisible() throws {
        let suiteName = "com.raw.Ledge.detachSafety.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let visibility = SpyAppVisibilityController()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            visibilityController: visibility,
            displayMetricsProvider: { [display] }
        )

        let w1 = WindowSnapshot(
            windowID: 1101,
            pid: 5001,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Docs",
            axFrame: CGRect(x: 200, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let w2 = WindowSnapshot(
            windowID: 1102,
            pid: 5002,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            title: "Notes",
            axFrame: CGRect(x: 220, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let w3 = WindowSnapshot(
            windowID: 1103,
            pid: 5003,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            title: "zsh",
            axFrame: CGRect(x: 240, y: 220, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )

        // Seed only active w1 as currently on-screen while w2 & w3 are hidden inactive tabs.
        catalog.seedForTesting(
            windows: [w1, w2, w3],
            onScreenWindowIDs: [1101],
            liveWindowIDsByPID: [
                5001: [1101],
                5002: [1102],
                5003: [1103],
            ]
        )

        let group = try #require(coordinator.createGroup(from: [1101, 1102, 1103]))
        #expect(visibility.hiddenPIDs == [5002, 5003])

        // Detaching active w1 leaves [w2, w3]: w2 is unhidden, protected during async unhide,
        // and the pill stays visible (`shouldShow == true`) even before WindowServer lists w2 on-screen.
        coordinator.detachWindow(1101)
        #expect(group.tabs.map(\.windowID) == [1102, 1103])
        #expect(group.activeWindowID == 1102)
        #expect(!visibility.hiddenPIDs.contains(5002))
        #expect(coordinator.isPIDProtectedFromPruning(5002) == true)
        #expect(presenter.syncRecords.last?.shouldShow == true)

        // If a shelf drag is active when a group dissolves via detach, `isShelfDragActive` clears cleanly
        // so Drag-to-Group is never permanently disabled.
        coordinator.beginShelfDrag(for: group.id)
        #expect(coordinator.isShelfDragActive == true)
        coordinator.detachWindow(1102)
        #expect(coordinator.groups.isEmpty)
        #expect(coordinator.isShelfDragActive == false)
        #expect(presenter.removedGroupIDs.contains(group.id))

        // Closing a tab in a 2-window group removes the window from WindowCatalog and dissolves the pill immediately.
        catalog.seedForTesting(
            windows: [w1, w2],
            onScreenWindowIDs: [1101, 1102],
            liveWindowIDsByPID: [
                5001: [1101],
                5002: [1102],
            ]
        )
        let twoTabGroup = try #require(coordinator.createGroup(from: [1101, 1102]))
        coordinator.closeTab(1102)
        #expect(coordinator.groups.isEmpty)
        #expect(presenter.removedGroupIDs.contains(twoTabGroup.id))
        #expect(!catalog.windows.contains(where: { $0.windowID == 1102 }))
    }

    @Test("Dock click or external app activation selects the foregrounded grouped pill even when the app was not hidden")
    func dockClickActivationSelectsInactiveGroupedTab() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let visibility = SpyAppVisibilityController()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            visibilityController: visibility,
            displayMetricsProvider: { [display] }
        )

        let terminal = WindowSnapshot(
            windowID: 1201,
            pid: 6001,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            title: "zsh",
            axFrame: CGRect(x: 200, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let chromeGrouped = WindowSnapshot(
            windowID: 1202,
            pid: 6002,
            bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome",
            title: "GitHub",
            axFrame: CGRect(x: 220, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let chromeUngrouped = WindowSnapshot(
            windowID: 1203,
            pid: 6002,
            bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Docs",
            axFrame: CGRect(x: 40, y: 120, width: 600, height: 500),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )

        catalog.seedForTesting(
            windows: [terminal, chromeGrouped, chromeUngrouped],
            onScreenWindowIDs: [1201, 1202, 1203],
            liveWindowIDsByPID: [
                6001: [1201],
                6002: [1202, 1203],
            ]
        )

        // Terminal is active; Chrome is NOT hidden because it also owns ungrouped window 1203.
        let group = try #require(coordinator.createGroup(from: [1201, 1202]))
        #expect(group.activeWindowID == 1201)
        #expect(!coordinator.hiddenByLedgePIDs.contains(6002))
        #expect(coordinator.hasInactiveTab(for: 6002) == true)

        // 1. Clicking Chrome's ungrouped window 1203 directly leaves 1202 behind Terminal 1201 -> do NOT switch pill.
        catalog.seedForTesting(
            windows: [terminal, chromeGrouped, chromeUngrouped],
            onScreenWindowIDs: [1203, 1201, 1202],
            liveWindowIDsByPID: [
                6001: [1201],
                6002: [1202, 1203],
            ],
            focusedWindowIDByPID: [6002: 1203]
        )
        #expect(coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 6002) == false)
        #expect(group.activeWindowID == 1201)

        // 2. Clicking Chrome's Dock icon brings Chrome's focused grouped window 1202 to the foreground -> select pill 1202.
        catalog.seedForTesting(
            windows: [terminal, chromeGrouped, chromeUngrouped],
            onScreenWindowIDs: [1202, 1203, 1201],
            liveWindowIDsByPID: [
                6001: [1201],
                6002: [1202, 1203],
            ],
            focusedWindowIDByPID: [6002: 1202]
        )
        #expect(coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 6002) == true)
        #expect(group.activeWindowID == 1202)
        #expect(visibility.hiddenPIDs == [6001])

        // 3. Switch back to Terminal 1201, then simulate a Dock click on Chrome where ungrouped 1203 is focused
        //    AND macOS `activateAllWindows` raises grouped 1202 in front of Terminal 1201 -> select pill 1202.
        coordinator.switchTab(in: group.id, to: 1201)
        #expect(group.activeWindowID == 1201)
        catalog.seedForTesting(
            windows: [terminal, chromeGrouped, chromeUngrouped],
            onScreenWindowIDs: [1203, 1202, 1201],
            liveWindowIDsByPID: [
                6001: [1201],
                6002: [1202, 1203],
            ],
            focusedWindowIDByPID: [6002: 1203]
        )
        #expect(coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 6002) == true)
        #expect(group.activeWindowID == 1202)

        // 4. Same-app group: activating the app when its already-active tab is focused/frontmost keeps it selected.
        coordinator.ungroupAll(in: group.id)
        let safari1 = WindowSnapshot(
            windowID: 1301,
            pid: 6003,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Tab A",
            axFrame: CGRect(x: 200, y: 180, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let safari2 = WindowSnapshot(
            windowID: 1302,
            pid: 6003,
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            title: "Tab B",
            axFrame: CGRect(x: 220, y: 200, width: 900, height: 600),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        catalog.seedForTesting(
            windows: [safari1, safari2],
            onScreenWindowIDs: [1301, 1302],
            liveWindowIDsByPID: [6003: [1301, 1302]],
            focusedWindowIDByPID: [6003: 1301]
        )
        let sameAppGroup = try #require(coordinator.createGroup(from: [1301, 1302]))
        #expect(sameAppGroup.activeWindowID == 1301)
        #expect(coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 6003) == false)
        #expect(sameAppGroup.activeWindowID == 1301)

        // When 1302 becomes Safari's focused window, activation selects 1302.
        catalog.seedForTesting(
            windows: [safari1, safari2],
            onScreenWindowIDs: [1302, 1301],
            liveWindowIDsByPID: [6003: [1301, 1302]],
            focusedWindowIDByPID: [6003: 1302]
        )
        #expect(coordinator.handleApplicationExternallyUnhiddenOrActivated(pid: 6003) == true)
        #expect(sameAppGroup.activeWindowID == 1302)
    }

    @Test("Space switch and focus reconcile drifted multi-group shelves while ignoring mid-swipe off-screen frames")
    func multiGroupSpaceSwitchReconcilesLiveWindowBounds() throws {
        let suiteName = "com.raw.Ledge.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LedgeSettings(defaults: defaults)
        let catalog = WindowCatalog()
        let presenter = SpyTabBarPresenter()
        let visibility = SpyAppVisibilityController()
        let display = DisplayMetrics(
            axFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            axVisibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            primaryScreenHeight: 982
        )

        let coordinator = GroupCoordinator(
            windowCatalog: catalog,
            settings: settings,
            presenter: presenter,
            visibilityController: visibility,
            displayMetricsProvider: { [display] }
        )

        // Two groups initially centered/overlapping on the same desktop.
        let leftA = WindowSnapshot(
            windowID: 1401,
            pid: 7001,
            bundleIdentifier: "notion.id",
            appName: "Notion",
            title: "Projects",
            axFrame: CGRect(x: 140, y: 120, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let leftB = WindowSnapshot(
            windowID: 1402,
            pid: 7002,
            bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Docs",
            axFrame: CGRect(x: 140, y: 120, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        let rightA = WindowSnapshot(
            windowID: 1403,
            pid: 7003,
            bundleIdentifier: "com.antigravity.ide",
            appName: "Antigravity IDE",
            title: "New Conversation",
            axFrame: CGRect(x: 180, y: 120, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 2
        )
        let rightB = WindowSnapshot(
            windowID: 1404,
            pid: 7004,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            title: "zsh",
            axFrame: CGRect(x: 180, y: 120, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 3
        )

        catalog.seedForTesting(
            windows: [leftA, leftB, rightA, rightB],
            onScreenWindowIDs: [1401, 1402, 1403, 1404],
            liveWindowIDsByPID: [
                7001: [1401],
                7002: [1402],
                7003: [1403],
                7004: [1404],
            ]
        )

        let leftGroup = try #require(coordinator.createGroup(from: [1401, 1402]))
        let rightGroup = try #require(coordinator.createGroup(from: [1403, 1404]))

        // Clear initial create-group programmatic suppression by simulating an elapsed window via direct move rejection test.
        // 1. A completely off-screen mid-Space-swipe move MUST be ignored so canonicalAXFrame isn't corrupted.
        coordinator.handleWindowMovedOrResized(
            windowID: 1401,
            axFrame: CGRect(x: -1600, y: 120, width: 740, height: 700)
        )
        #expect(leftGroup.canonicalAXFrame == CGRect(x: 140, y: 120, width: 740, height: 700))

        // 2. Immediate Space-change pass disables cross-Space panel moves and skips adopting transient mid-swipe bounds.
        let midSwipeLeftA = WindowSnapshot(
            windowID: 1401,
            pid: 7001,
            bundleIdentifier: "notion.id",
            appName: "Notion",
            title: "Projects",
            axFrame: CGRect(x: -500, y: 120, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        catalog.seedForTesting(
            windows: [midSwipeLeftA, leftB, rightA, rightB],
            onScreenWindowIDs: [1401, 1403],
            liveWindowIDsByPID: [
                7001: [1401],
                7002: [1402],
                7003: [1403],
                7004: [1404],
            ]
        )
        presenter.syncRecords.removeAll()
        coordinator.handleActiveSpaceOrDisplayChanged(
            reconcileFrames: false,
            allowCrossSpaceMove: false
        )
        #expect(leftGroup.canonicalAXFrame == CGRect(x: 140, y: 120, width: 740, height: 700))
        #expect(presenter.syncRecords.allSatisfy { $0.allowCrossSpaceMove == false })

        // Even with `reconcileFrames: true`, a window >50% off-display mid-swipe is NOT adopted.
        coordinator.handleActiveSpaceOrDisplayChanged(reconcileFrames: true, allowCrossSpaceMove: true)
        #expect(leftGroup.canonicalAXFrame == CGRect(x: 140, y: 120, width: 740, height: 700))

        // 3. Once settled side-by-side (left tiled at x=0, right tiled at x=760), settled Space reconciliation
        //    re-aligns BOTH groups' canonical frames and floating tab shelf panels to their real WindowServer frames.
        let settledLeftA = WindowSnapshot(
            windowID: 1401,
            pid: 7001,
            bundleIdentifier: "notion.id",
            appName: "Notion",
            title: "Projects",
            axFrame: CGRect(x: 0, y: 100, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 0
        )
        let settledRightA = WindowSnapshot(
            windowID: 1403,
            pid: 7003,
            bundleIdentifier: "com.antigravity.ide",
            appName: "Antigravity IDE",
            title: "New Conversation",
            axFrame: CGRect(x: 760, y: 100, width: 740, height: 700),
            isMinimized: false,
            isFullScreen: false,
            zOrderIndex: 1
        )
        catalog.seedForTesting(
            windows: [settledLeftA, leftB, settledRightA, rightB],
            onScreenWindowIDs: [1401, 1403],
            liveWindowIDsByPID: [
                7001: [1401],
                7002: [1402],
                7003: [1403],
                7004: [1404],
            ]
        )
        presenter.syncRecords.removeAll()
        coordinator.handleActiveSpaceOrDisplayChanged(reconcileFrames: true, allowCrossSpaceMove: true)

        #expect(leftGroup.canonicalAXFrame == CGRect(x: 0, y: 100, width: 740, height: 700))
        #expect(rightGroup.canonicalAXFrame == CGRect(x: 760, y: 100, width: 740, height: 700))

        let leftRecord = try #require(presenter.syncRecords.last { $0.groupID == leftGroup.id })
        let rightRecord = try #require(presenter.syncRecords.last { $0.groupID == rightGroup.id })
        #expect(leftRecord.placement?.panelAXFrame.origin.x == 6)
        #expect(rightRecord.placement?.panelAXFrame.origin.x == 766)
        #expect(leftRecord.allowCrossSpaceMove == true)
        #expect(rightRecord.allowCrossSpaceMove == true)
    }
}

@Suite("PermissionsManager")
@MainActor
struct PermissionsManagerTests {
    @Test("Maps macOS versions to the correct Privacy & Security pane names and flow mode")
    func osVersionMapping() {
        let tahoe = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)
        #expect(PermissionsManager.isSystemProtectionOverrideVersion(tahoe) == false)
        #expect(PermissionsManager.settingsPaneName(for: tahoe) == "Accessibility")

        let goldenGateEarly = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)
        #expect(PermissionsManager.isSystemProtectionOverrideVersion(goldenGateEarly) == false)
        #expect(PermissionsManager.settingsPaneName(for: goldenGateEarly) == "Device Control and Data Access")

        let goldenGate273 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        #expect(PermissionsManager.isSystemProtectionOverrideVersion(goldenGate273) == true)
        #expect(PermissionsManager.settingsPaneName(for: goldenGate273) == "System & App Protection Override")

        let futureMacOS = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)
        #expect(PermissionsManager.isSystemProtectionOverrideVersion(futureMacOS) == true)
        #expect(PermissionsManager.settingsPaneName(for: futureMacOS) == "System & App Protection Override")
    }

    @Test("On macOS 27.3+, requesting permission registers with TCC and opens System Settings directly")
    func requestPermissionOpensSettingsOnMacOS273() {
        var promptCalls: [Bool] = []
        var openedURLs: [URL] = []

        let manager = PermissionsManager(
            osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
            trustChecker: { prompt in
                promptCalls.append(prompt)
                return .notGranted
            },
            urlOpener: { url in
                openedURLs.append(url)
                return true
            }
        )
        defer { manager.stopPolling() }

        #expect(promptCalls == [false])
        #expect(openedURLs.isEmpty)

        manager.requestAccessibilityPermission()

        // Registers the request once (for Recently Requested) and immediately opens System Settings.
        #expect(promptCalls == [false, true])
        #expect(openedURLs == [PermissionsManager.settingsURLCandidates[0]])
        #expect(manager.usesSystemProtectionOverrideFlow == true)
    }

    @Test("On macOS < 27.3, requesting permission relies on the native prompt without duplicating Settings open")
    func requestPermissionPre273DoesNotOpenSettings() {
        var promptCalls: [Bool] = []
        var openedURLs: [URL] = []

        let manager = PermissionsManager(
            osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0),
            trustChecker: { prompt in
                promptCalls.append(prompt)
                return .notGranted
            },
            urlOpener: { url in
                openedURLs.append(url)
                return true
            }
        )
        defer { manager.stopPolling() }

        manager.requestAccessibilityPermission()

        #expect(promptCalls == [false, true])
        #expect(openedURLs.isEmpty)
        #expect(manager.usesSystemProtectionOverrideFlow == false)
    }

    @Test("openAccessibilitySettings falls back across URL candidates until one succeeds")
    func openSettingsFallsBackAcrossCandidates() {
        var promptCalls: [Bool] = []
        var attemptedURLs: [URL] = []

        let manager = PermissionsManager(
            osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
            trustChecker: { prompt in
                promptCalls.append(prompt)
                return .notGranted
            },
            urlOpener: { url in
                attemptedURLs.append(url)
                return attemptedURLs.count == 2
            }
        )
        defer { manager.stopPolling() }

        manager.openAccessibilitySettings()

        #expect(promptCalls == [false, true])
        #expect(attemptedURLs == Array(PermissionsManager.settingsURLCandidates.prefix(2)))
    }

    @Test("Tracks partial selected-apps access vs full access and fires change callbacks appropriately")
    func accessLevelTransitions() {
        var currentLevel: AccessibilityAccessLevel = .notGranted
        var statusChanges: [Bool] = []
        var levelChanges: [AccessibilityAccessLevel] = []

        let manager = PermissionsManager(
            osVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
            trustChecker: { _ in currentLevel },
            urlOpener: { _ in true }
        )
        manager.onStatusChanged = { granted in
            statusChanges.append(granted)
        }
        manager.onAccessLevelChanged = { level in
            levelChanges.append(level)
        }

        #expect(manager.isAccessibilityGranted == false)
        #expect(manager.isLimitedToSelectedApps == false)

        // Granting "Choose Apps" enables Ledge while flagging partial access.
        currentLevel = .selectedApps
        #expect(manager.refreshStatus() == true)
        #expect(manager.isAccessibilityGranted == true)
        #expect(manager.isLimitedToSelectedApps == true)
        #expect(statusChanges == [true])
        #expect(levelChanges == [.selectedApps])

        // Upgrading to "Override System Protections" notifies access-level observers without re-toggling granted bool.
        currentLevel = .fullAccess
        #expect(manager.refreshStatus() == true)
        #expect(manager.isAccessibilityGranted == true)
        #expect(manager.isLimitedToSelectedApps == false)
        #expect(statusChanges == [true])
        #expect(levelChanges == [.selectedApps, .fullAccess])

        // Revoking access transitions back to notGranted.
        currentLevel = .notGranted
        #expect(manager.refreshStatus() == false)
        #expect(manager.isAccessibilityGranted == false)
        #expect(statusChanges == [true, false])
        #expect(levelChanges == [.selectedApps, .fullAccess, .notGranted])
    }
}



