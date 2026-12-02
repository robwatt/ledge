import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Abstraction over floating tab shelf presentation so `GroupCoordinator` can be tested
/// independently of live AppKit `NSPanel` windows.
@MainActor
protocol TabBarPresenting: AnyObject {
    func syncPanel(
        for group: TabGroup,
        placement: TabBarPlacement?,
        shouldShow: Bool,
        actions: TabBarActions
    )
    /// Fast-path geometry update used during active window drags — moves or resizes the panel
    /// directly without rebuilding SwiftUI views, scanning WindowServer z-order, or re-ordering.
    func updatePanelFrame(for groupID: UUID, appKitFrame: CGRect)
    func removePanel(for groupID: UUID)
    func removeAllPanels()
}

/// Manages one `TabBarPanel` and SwiftUI `NSHostingView` per active `TabGroup`,
/// synchronizing AppKit frame geometry and relative WindowServer z-order.
@MainActor
final class TabBarPanelController: TabBarPresenting {
    private struct PanelEntry {
        let panel: TabBarPanel
        let hostingView: NSHostingView<TabBarView>
    }

    private let settings: LedgeSettings
    private var entriesByGroupID: [UUID: PanelEntry] = [:]

    init(settings: LedgeSettings) {
        self.settings = settings
    }

    func syncPanel(
        for group: TabGroup,
        placement: TabBarPlacement?,
        shouldShow: Bool,
        actions: TabBarActions
    ) {
        guard let placement else {
            entriesByGroupID[group.id]?.panel.orderOut(nil)
            return
        }

        let entry = panelEntry(for: group, initialFrame: placement.panelAppKitFrame, actions: actions)
        applyAppearance(to: entry.panel)
        applyFrame(placement.panelAppKitFrame, to: entry.panel)

        if shouldShow, group.activeWindowID != 0 {
            // Order directly above the active grouped window in normal window level so the
            // shelf stays pinned to its window without bleeding over unrelated apps.
            entry.panel.order(.above, relativeTo: Int(group.activeWindowID))
        } else {
            entry.panel.orderOut(nil)
        }
    }

    func updatePanelFrame(for groupID: UUID, appKitFrame: CGRect) {
        guard let entry = entriesByGroupID[groupID], entry.panel.isVisible else { return }
        applyFrame(appKitFrame, to: entry.panel)
    }

    func removePanel(for groupID: UUID) {
        guard let entry = entriesByGroupID.removeValue(forKey: groupID) else { return }
        entry.panel.ignoresMouseEvents = true
        entry.panel.alphaValue = 0
        entry.panel.orderOut(nil)
        NSCursor.arrow.set()

        // Defer tearing down the NSHostingView and closing the NSPanel to the next runloop turn
        // so removing a panel from inside its own SwiftUI button/menu click never interrupts
        // AppKit's active mouse event dispatch or Liquid Glass compositor cleanup.
        let panel = entry.panel
        DispatchQueue.main.async {
            panel.contentView = nil
            panel.close()
        }
    }

    func removeAllPanels() {
        for groupID in Array(entriesByGroupID.keys) {
            removePanel(for: groupID)
        }
    }

    // MARK: - Private Helpers

    private func applyAppearance(to panel: NSPanel) {
        let targetAppearance = settings.shelfAppearance.nsAppearance
        if panel.appearance?.name != targetAppearance?.name {
            panel.appearance = targetAppearance
            panel.contentView?.needsDisplay = true
        }
    }

    private func applyFrame(_ targetFrame: CGRect, to panel: NSPanel) {
        let current = panel.frame
        let sameOrigin = abs(current.origin.x - targetFrame.origin.x) < 0.25
            && abs(current.origin.y - targetFrame.origin.y) < 0.25
        let sameSize = abs(current.size.width - targetFrame.size.width) < 0.25
            && abs(current.size.height - targetFrame.size.height) < 0.25

        if sameOrigin && sameSize {
            return
        }

        if sameSize {
            panel.setFrameOrigin(targetFrame.origin)
        } else {
            panel.setFrame(targetFrame, display: false, animate: false)
        }
    }

    private func panelEntry(
        for group: TabGroup,
        initialFrame: CGRect,
        actions: TabBarActions
    ) -> PanelEntry {
        if let existing = entriesByGroupID[group.id] {
            return existing
        }

        let panel = TabBarPanel(contentRect: initialFrame)
        applyAppearance(to: panel)
        let hostingView = NSHostingView(
            rootView: TabBarView(group: group, settings: settings, actions: actions)
        )
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        let entry = PanelEntry(panel: panel, hostingView: hostingView)
        entriesByGroupID[group.id] = entry
        return entry
    }
}
