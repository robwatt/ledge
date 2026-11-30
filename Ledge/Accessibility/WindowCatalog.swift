import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Observation
import OSLog

/// Discovers and tracks manageable standard macOS windows across running applications,
/// combining Accessibility attributes with WindowServer z-order metadata.
@Observable
@MainActor
final class WindowCatalog {
    /// Minimum dimensions required for a window to be considered a manageable standard window.
    private static let minimumManageableDimension: CGFloat = 100
    /// Per-app AX IPC timeout so a hung process never stalls window discovery.
    private static let axMessagingTimeoutSeconds: Float = 0.25
    private static let logger = Logger(subsystem: "com.raw.Ledge", category: "WindowCatalog")

    private(set) var windows: [WindowSnapshot] = []
    private(set) var lastRefreshDate: Date?
    /// Optional predicate provided by `AppCoordinator` to filter out user-excluded apps.
    var isBundleExcluded: @MainActor (String?) -> Bool = { _ in false }

    private var axWindowsByID: [CGWindowID: AXWindow] = [:]
    private var testingOnScreenZOrder: [CGWindowID: Int]?
    private var testingExistingWindowIDs: Set<CGWindowID>?
    private let currentProcessPID = ProcessInfo.processInfo.processIdentifier

    /// Seeds synthetic snapshots, on-screen z-order, and cross-Space existing window IDs for unit testing.
    func seedForTesting(
        windows: [WindowSnapshot],
        onScreenWindowIDs: [CGWindowID]? = nil,
        existingWindowIDs: Set<CGWindowID>? = nil
    ) {
        self.windows = windows
        self.axWindowsByID = [:]
        self.testingExistingWindowIDs = existingWindowIDs
        if let onScreenWindowIDs {
            var map: [CGWindowID: Int] = [:]
            for (index, id) in onScreenWindowIDs.enumerated() {
                map[id] = index
            }
            self.testingOnScreenZOrder = map
        } else {
            self.testingOnScreenZOrder = nil
        }
    }

    /// Performs a full scan of open standard windows across all regular running applications.
    func refreshAllWindows() {
        guard AXIsProcessTrusted() else {
            windows = []
            axWindowsByID = [:]
            return
        }

        let zOrderByWindowID = currentOnScreenZOrder()
        var discoveredSnapshots: [WindowSnapshot] = []
        var discoveredHandles: [CGWindowID: AXWindow] = [:]

        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier != currentProcessPID,
                  !app.isTerminated,
                  app.activationPolicy == .regular,
                  !isBundleExcluded(app.bundleIdentifier) else {
                continue
            }

            let appSnapshots = scanWindows(for: app, zOrderByWindowID: zOrderByWindowID)
            for (snapshot, axWindow) in appSnapshots {
                discoveredSnapshots.append(snapshot)
                discoveredHandles[snapshot.windowID] = axWindow
            }
        }

        // Order visible windows front-to-back by WindowServer z-order, followed by off-screen/minimized windows.
        discoveredSnapshots.sort { lhs, rhs in
            switch (lhs.zOrderIndex, rhs.zOrderIndex) {
            case let (left?, right?):
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
            }
        }

        let liveWindowServerIDs = allExistingWindowIDs()
        var mergedHandles = discoveredHandles
        for (windowID, existingHandle) in axWindowsByID
            where mergedHandles[windowID] == nil && liveWindowServerIDs.contains(windowID) {
            mergedHandles[windowID] = existingHandle
        }

        windows = discoveredSnapshots
        axWindowsByID = mergedHandles
        lastRefreshDate = Date()
        Self.logger.debug("Refreshed window catalog: \(discoveredSnapshots.count) standard windows discovered")
    }

    /// Returns the live `AXWindow` handle for a tracked `CGWindowID`, if still known.
    func axWindow(for windowID: CGWindowID) -> AXWindow? {
        axWindowsByID[windowID]
    }

    /// Returns all normal-layer `CGWindowID`s currently alive in WindowServer across **all** Spaces
    /// (including inactive virtual desktops and minimized windows).
    /// Unlike `kAXWindowsAttribute`, this never drops windows on other Spaces, and because it only
    /// reads window numbers and layers it never requires Screen Recording permission.
    func allExistingWindowIDs() -> Set<CGWindowID> {
        if let testingExistingWindowIDs {
            return testingExistingWindowIDs
        }
        if testingOnScreenZOrder != nil {
            return Set(windows.map(\.windowID))
        }

        let options: CGWindowListOption = [.excludeDesktopElements]
        guard let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return Set(windows.map(\.windowID))
        }

        var ids = Set<CGWindowID>()
        for info in windowInfoList {
            guard let layerNumber = info[kCGWindowLayer as String] as? NSNumber,
                  layerNumber.intValue == 0,
                  let windowNumber = info[kCGWindowNumber as String] as? NSNumber else {
                continue
            }
            ids.insert(CGWindowID(windowNumber.uint32Value))
        }
        return ids
    }

    /// Returns the front-to-back WindowServer z-order index for all currently on-screen normal-layer windows.
    /// Does not read `kCGWindowName`, so Screen Recording permission is never required.
    func currentOnScreenZOrder() -> [CGWindowID: Int] {
        if let testingOnScreenZOrder {
            return testingOnScreenZOrder
        }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var zOrder: [CGWindowID: Int] = [:]
        var index = 0

        for info in windowInfoList {
            guard let layerNumber = info[kCGWindowLayer as String] as? NSNumber,
                  layerNumber.intValue == 0,
                  let windowNumber = info[kCGWindowNumber as String] as? NSNumber else {
                continue
            }
            let windowID = CGWindowID(windowNumber.uint32Value)
            zOrder[windowID] = index
            index += 1
        }

        return zOrder
    }

    /// Removes all windows belonging to a terminated process.
    func removeWindows(for pid: pid_t) {
        let removedIDs = windows.filter { $0.pid == pid }.map(\.windowID)
        for windowID in removedIDs {
            axWindowsByID.removeValue(forKey: windowID)
        }
        windows.removeAll { $0.pid == pid }
    }

    /// Updates a single window's cached snapshot in place when an `AXObserver` event arrives.
    func updateWindow(from element: AXUIElement, pid: pid_t) {
        let axWindow = AXWindow(element: element, pid: pid)
        guard let windowID = axWindow.windowID else {
            return
        }

        guard axWindow.isStandardWindow,
              let axFrame = axWindow.axFrame,
              axFrame.width >= Self.minimumManageableDimension,
              axFrame.height >= Self.minimumManageableDimension else {
            return
        }

        let app = NSRunningApplication(processIdentifier: pid)
        if isBundleExcluded(app?.bundleIdentifier) {
            removeWindow(windowID: windowID)
            return
        }
        let existingIndex = windows.firstIndex { $0.windowID == windowID }
        let existingZOrder = existingIndex.flatMap { windows[$0].zOrderIndex }

        let snapshot = WindowSnapshot(
            windowID: windowID,
            pid: pid,
            bundleIdentifier: app?.bundleIdentifier,
            appName: app?.localizedName ?? "Unknown App",
            title: axWindow.title,
            axFrame: axFrame,
            isMinimized: axWindow.isMinimized,
            isFullScreen: axWindow.isFullScreen,
            zOrderIndex: existingZOrder
        )

        axWindowsByID[windowID] = axWindow
        if let existingIndex {
            windows[existingIndex] = snapshot
        } else {
            windows.append(snapshot)
        }
    }

    /// Removes a specific window when an `AXUIElementDestroyed` notification fires.
    func removeWindow(windowID: CGWindowID) {
        axWindowsByID.removeValue(forKey: windowID)
        windows.removeAll { $0.windowID == windowID }
    }

    // MARK: - Private Scanning

    private func scanWindows(
        for app: NSRunningApplication,
        zOrderByWindowID: [CGWindowID: Int]
    ) -> [(WindowSnapshot, AXWindow)] {
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeoutSeconds)

        var rawWindows: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXWindowsAttribute as CFString,
            &rawWindows
        )
        guard status == .success, let elements = rawWindows as? [AXUIElement] else {
            return []
        }

        var results: [(WindowSnapshot, AXWindow)] = []
        let appName = app.localizedName ?? "Unknown App"
        let bundleID = app.bundleIdentifier

        for element in elements {
            let axWindow = AXWindow(element: element, pid: pid)
            guard axWindow.isStandardWindow,
                  let windowID = axWindow.windowID,
                  let axFrame = axWindow.axFrame,
                  axFrame.width >= Self.minimumManageableDimension,
                  axFrame.height >= Self.minimumManageableDimension else {
                continue
            }

            let snapshot = WindowSnapshot(
                windowID: windowID,
                pid: pid,
                bundleIdentifier: bundleID,
                appName: appName,
                title: axWindow.title,
                axFrame: axFrame,
                isMinimized: axWindow.isMinimized,
                isFullScreen: axWindow.isFullScreen,
                zOrderIndex: zOrderByWindowID[windowID]
            )
            results.append((snapshot, axWindow))
        }

        return results
    }
}
