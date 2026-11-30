import CoreGraphics
import Foundation
import Observation

/// Lightweight value model for a single window tab inside a `TabGroup`.
nonisolated struct TabItem: Identifiable, Hashable, Sendable {
    let windowID: CGWindowID
    let pid: pid_t
    let bundleIdentifier: String?
    let appName: String
    var title: String
    var isMinimized: Bool
    var isFullScreen: Bool

    var id: CGWindowID { windowID }

    var displayTitle: String {
        title.isEmpty ? appName : title
    }

    init(
        windowID: CGWindowID,
        pid: pid_t,
        bundleIdentifier: String? = nil,
        appName: String,
        title: String,
        isMinimized: Bool = false,
        isFullScreen: Bool = false
    ) {
        self.windowID = windowID
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.title = title
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
    }

    init(snapshot: WindowSnapshot) {
        self.windowID = snapshot.windowID
        self.pid = snapshot.pid
        self.bundleIdentifier = snapshot.bundleIdentifier
        self.appName = snapshot.appName
        self.title = snapshot.title
        self.isMinimized = snapshot.isMinimized
        self.isFullScreen = snapshot.isFullScreen
    }
}

/// Direction for cycling through tabs in a `TabGroup`.
nonisolated enum TabCycleDirection: Sendable {
    case next
    case previous
}

/// Observable state model for a single group of windows sharing a floating Ledge tab shelf.
@Observable
@MainActor
final class TabGroup: Identifiable {
    let id: UUID
    private(set) var tabs: [TabItem]
    private(set) var activeWindowID: CGWindowID
    /// Canonical shared bounding box for the group in Accessibility coordinates (top-left origin).
    var canonicalAXFrame: CGRect

    init(
        id: UUID = UUID(),
        tabs: [TabItem],
        activeWindowID: CGWindowID? = nil,
        canonicalAXFrame: CGRect
    ) {
        self.id = id
        self.tabs = tabs
        if let activeWindowID, tabs.contains(where: { $0.windowID == activeWindowID }) {
            self.activeWindowID = activeWindowID
        } else {
            self.activeWindowID = tabs.first?.windowID ?? 0
        }
        self.canonicalAXFrame = canonicalAXFrame
    }

    var activeTab: TabItem? {
        tabs.first { $0.windowID == activeWindowID }
    }

    var shouldDissolve: Bool {
        tabs.count < 2
    }

    func contains(windowID: CGWindowID) -> Bool {
        tabs.contains { $0.windowID == windowID }
    }

    /// Adds a tab if it is not already present, optionally inserting at a specific index.
    @discardableResult
    func addTab(_ tab: TabItem, at index: Int? = nil, activate: Bool = false) -> Bool {
        guard !contains(windowID: tab.windowID) else {
            if activate {
                activeWindowID = tab.windowID
            }
            return false
        }

        if let index {
            let clampedIndex = max(0, min(index, tabs.count))
            tabs.insert(tab, at: clampedIndex)
        } else {
            tabs.append(tab)
        }

        if activate || activeWindowID == 0 {
            activeWindowID = tab.windowID
        }
        return true
    }

    /// Removes the tab for `windowID` and selects an adjacent tab if the removed tab was active.
    /// Returns the removed `TabItem` if it existed in this group.
    @discardableResult
    func removeTab(windowID: CGWindowID) -> TabItem? {
        guard let removedIndex = tabs.firstIndex(where: { $0.windowID == windowID }) else {
            return nil
        }

        let removed = tabs.remove(at: removedIndex)

        if activeWindowID == windowID {
            if tabs.isEmpty {
                activeWindowID = 0
            } else {
                let fallbackIndex = min(removedIndex, tabs.count - 1)
                activeWindowID = tabs[fallbackIndex].windowID
            }
        }

        return removed
    }

    /// Selects the specified tab as active if it belongs to this group.
    @discardableResult
    func selectTab(windowID: CGWindowID) -> Bool {
        guard contains(windowID: windowID) else { return false }
        activeWindowID = windowID
        return true
    }

    /// Cycles the active tab forward or backward with wrap-around, returning the new active ID.
    @discardableResult
    func cycleActiveTab(_ direction: TabCycleDirection) -> CGWindowID? {
        guard tabs.count > 1,
              let currentIndex = tabs.firstIndex(where: { $0.windowID == activeWindowID }) else {
            return activeTab?.windowID
        }

        let nextIndex: Int = switch direction {
        case .next:
            (currentIndex + 1) % tabs.count
        case .previous:
            (currentIndex - 1 + tabs.count) % tabs.count
        }

        let targetID = tabs[nextIndex].windowID
        activeWindowID = targetID
        return targetID
    }

    /// Reorders a tab to a target index within the shelf.
    @discardableResult
    func moveTab(windowID: CGWindowID, toIndex destinationIndex: Int) -> Bool {
        guard let sourceIndex = tabs.firstIndex(where: { $0.windowID == windowID }) else {
            return false
        }

        let clampedDestination = max(0, min(destinationIndex, tabs.count - 1))
        guard sourceIndex != clampedDestination else { return false }

        let tab = tabs.remove(at: sourceIndex)
        tabs.insert(tab, at: clampedDestination)
        return true
    }

    /// Updates cached title or window state metadata for a member tab.
    @discardableResult
    func updateTab(
        windowID: CGWindowID,
        title: String? = nil,
        isMinimized: Bool? = nil,
        isFullScreen: Bool? = nil
    ) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.windowID == windowID }) else {
            return false
        }

        var updated = tabs[index]
        if let title { updated.title = title }
        if let isMinimized { updated.isMinimized = isMinimized }
        if let isFullScreen { updated.isFullScreen = isFullScreen }

        guard updated != tabs[index] else { return false }
        tabs[index] = updated
        return true
    }
}
