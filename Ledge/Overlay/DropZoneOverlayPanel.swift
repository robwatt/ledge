import AppKit
import CoreGraphics
import SwiftUI

/// Abstraction over drop-zone highlight presentation for unit testability.
@MainActor
protocol DropZonePresenting: AnyObject {
    func show(match: DragTargetMatch)
    func hide()
}

/// Click-through floating Liquid Glass preview banner displayed while hovering a dragged window
/// over a valid Drag-to-Group target.
@MainActor
final class DropZoneOverlayController: DropZonePresenting {
    private let settings: LedgeSettings
    private var panel: NSPanel?
    private var hostingView: NSHostingView<DropZoneBannerView>?
    private var currentMatch: DragTargetMatch?

    init(settings: LedgeSettings? = nil) {
        self.settings = settings ?? LedgeSettings()
    }

    func show(match: DragTargetMatch) {
        let previewFrame = match.previewPlacement.panelAppKitFrame

        if currentMatch == match, let panel, panel.isVisible {
            applyAppearance(to: panel)
            return
        }
        currentMatch = match

        let overlayPanel: NSPanel
        if let existingPanel = panel, let existingHost = hostingView {
            overlayPanel = existingPanel
            existingHost.rootView = DropZoneBannerView(label: match.label)
        } else {
            let newPanel = NSPanel(
                contentRect: previewFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            // Shown transiently only while dragging over an armed target so it stays clearly
            // visible above both the target and the dragged window.
            newPanel.level = .floating
            newPanel.hidesOnDeactivate = false
            newPanel.ignoresMouseEvents = true
            newPanel.isReleasedWhenClosed = false
            newPanel.collectionBehavior = [.moveToActiveSpace, .ignoresCycle]

            let host = NSHostingView(rootView: DropZoneBannerView(label: match.label))
            host.autoresizingMask = [.width, .height]
            newPanel.contentView = host

            self.panel = newPanel
            self.hostingView = host
            overlayPanel = newPanel
        }

        applyAppearance(to: overlayPanel)
        if overlayPanel.frame != previewFrame {
            overlayPanel.setFrame(previewFrame, display: true, animate: false)
        }
        overlayPanel.orderFrontRegardless()
    }

    func hide() {
        currentMatch = nil
        panel?.orderOut(nil)
    }

    private func applyAppearance(to panel: NSPanel) {
        let targetAppearance = settings.shelfAppearance.nsAppearance
        if panel.appearance?.name != targetAppearance?.name {
            panel.appearance = targetAppearance
            panel.contentView?.needsDisplay = true
        }
    }
}

private struct DropZoneBannerView: View {
    let label: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tint)

            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular.tint(.accentColor.opacity(0.32)), in: .rect(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.5)
        )
        .padding(.horizontal, 2)
    }
}
