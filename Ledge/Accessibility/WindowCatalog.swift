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
    private var testingLiveWindowIDsByPID: [pid_t: Set<CGWindowID>]?
    private var testingFocusedWindowIDByPID: [pid_t: CGWindowID]?
    private let currentProcessPID = ProcessInfo.processInfo.processIdentifier

    /// Seeds synthetic snapshots, on-screen z-order, cross-Space existing window IDs,
    /// per-PID live WindowServer IDs, and per-PID focused window IDs for unit testing.
    func seedForTesting(
        windows: [WindowSnapshot],
        onScreenWindowIDs: [CGWindowID]? = nil,
        existingWindowIDs: Set<CGWindowID>? = nil,
        liveWindowIDsByPID: [pid_t: Set<CGWindowID>]? = nil,
        focusedWindowIDByPID: [pid_t: CGWindowID]? = nil
    ) {
        self.windows = windows
        self.axWindowsByID = [:]
        self.testingExistingWindowIDs = existingWindowIDs
        self.testingLiveWindowIDsByPID = liveWindowIDsByPID
        self.testingFocusedWindowIDByPID = focusedWindowIDByPID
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
        let hiddenRunningPIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { !$0.isTerminated && $0.isHidden }
                .map(\.processIdentifier)
        )
        var mergedHandles = discoveredHandles
        for (windowID, existingHandle) in axWindowsByID
            where mergedHandles[windowID] == nil
            && (liveWindowServerIDs.contains(windowID) || hiddenRunningPIDs.contains(existingHandle.pid)) {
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

    /// Returns the `CGWindowID` of the focused (or fallback main) Accessibility window for `pid`.
    func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        if let testingFocusedWindowIDByPID {
            return testingFocusedWindowIDByPID[pid]
        }
        if testingOnScreenZOrder != nil || testingExistingWindowIDs != nil || testingLiveWindowIDsByPID != nil {
            return nil
        }
        guard AXIsProcessTrusted() else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeoutSeconds)

        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var rawWindow: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(appElement, attribute as CFString, &rawWindow)
            if status == .success,
               let rawWindow,
               CFGetTypeID(rawWindow) == AXUIElementGetTypeID() {
                let element = unsafeBitCast(rawWindow, to: AXUIElement.self)
                if let windowID = AXWindow(element: element, pid: pid).windowID {
                    return windowID
                }
            }
        }
        return nil
    }

    /// Queries WindowServer's live compositor bounds for a single `CGWindowID` in AX coordinates
    /// (top-left origin). Much faster than Accessibility IPC (~0.1 ms) and never requires
    /// Screen Recording permission because `kCGWindowName` is not accessed.
    func liveWindowServerAXFrame(for windowID: CGWindowID) -> CGRect? {
        if testingOnScreenZOrder != nil {
            return windows.first(where: { $0.windowID == windowID })?.axFrame
        }
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        var rect = CGRect.zero
        guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect),
              rect.width > 0,
              rect.height > 0 else {
            return nil
        }
        return rect
    }

    /// Returns all normal-layer WindowServer `CGWindowID`s owned by `pid` across **all** Spaces
    /// (including other virtual desktops, full-screen Spaces, and windows not yet in `windows`),
    /// filtering out tiny helper windows and zero-alpha sentinel windows.
    /// Returns `nil` if WindowServer cannot be queried so callers can fail safe.
    func liveWindowIDs(for pid: pid_t) -> Set<CGWindowID>? {
        if let testingLiveWindowIDsByPID {
            return testingLiveWindowIDsByPID[pid] ?? []
        }
        if testingOnScreenZOrder != nil || testingExistingWindowIDs != nil {
            return Set(windows.filter { $0.pid == pid }.map(\.windowID))
        }

        let options: CGWindowListOption = [.excludeDesktopElements]
        guard let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var ids = Set<CGWindowID>()
        for info in windowInfoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? NSNumber,
                  pid_t(ownerPID.int32Value) == pid,
                  let layerNumber = info[kCGWindowLayer as String] as? NSNumber,
                  layerNumber.intValue == 0,
                  let windowNumber = info[kCGWindowNumber as String] as? NSNumber else {
                continue
            }

            if let alphaNumber = info[kCGWindowAlpha as String] as? NSNumber,
               alphaNumber.doubleValue <= 0.01 {
                continue
            }

            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary {
                var rect = CGRect.zero
                if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect),
                   rect.width < Self.minimumManageableDimension
                    || rect.height < Self.minimumManageableDimension {
                    continue
                }
            }

            ids.insert(CGWindowID(windowNumber.uint32Value))
        }
        return ids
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
