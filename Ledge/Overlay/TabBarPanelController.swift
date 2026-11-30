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

    private var entriesByGroupID: [UUID: PanelEntry] = [:]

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
        entry.hostingView.rootView = TabBarView(group: group, actions: actions)

        if entry.panel.frame != placement.panelAppKitFrame {
            entry.panel.setFrame(placement.panelAppKitFrame, display: true, animate: false)
        }

        if shouldShow, group.activeWindowID != 0 {
            // Order directly above the active grouped window in normal window level so the
            // shelf stays pinned to its window without bleeding over unrelated apps.
            entry.panel.order(.above, relativeTo: Int(group.activeWindowID))
        } else {
            entry.panel.orderOut(nil)
        }
    }

    func removePanel(for groupID: UUID) {
        guard let entry = entriesByGroupID.removeValue(forKey: groupID) else { return }
        entry.panel.orderOut(nil)
        entry.panel.close()
    }

    func removeAllPanels() {
        for groupID in Array(entriesByGroupID.keys) {
            removePanel(for: groupID)
        }
    }

    // MARK: - Private Helpers

    private func panelEntry(
        for group: TabGroup,
        initialFrame: CGRect,
        actions: TabBarActions
    ) -> PanelEntry {
        if let existing = entriesByGroupID[group.id] {
            return existing
        }

        let panel = TabBarPanel(contentRect: initialFrame)
        let hostingView = NSHostingView(rootView: TabBarView(group: group, actions: actions))
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        let entry = PanelEntry(panel: panel, hostingView: hostingView)
        entriesByGroupID[group.id] = entry
        return entry
    }
}
