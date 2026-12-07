import AppKit

/// Borderless, non-activating floating panel that perches above a grouped window's top edge
/// without stealing keyboard focus or floating above unrelated applications.
final class TabBarPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Stay at normal window level and rely on relative z-ordering above the active window
        // so unrelated apps are never covered by a grouped tab shelf.
        level = .normal
        isFloatingPanel = false
        // Critical: NSPanel defaults hidesOnDeactivate to true, which would hide the shelf
        // the moment the user focuses the underlying grouped application.
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        // Allow ordering into whichever Space holds the active window while excluding from Cmd+`.
        collectionBehavior = [.moveToActiveSpace, .ignoresCycle]
    }

    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Coordinates are already clamped against the target display's visible frame by
        // `CoordinateConverter.tabBarPlacement`; prevent AppKit from silently shifting
        // the panel across virtual Spaces or multi-monitor boundaries.
        frameRect
    }
}

extension ShelfAppearance {
    /// Explicit `NSAppearance` override for floating Ledge panels, or `nil` to follow macOS System appearance.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system:
            nil
        case .light:
            NSAppearance(named: .aqua)
        case .dark:
            NSAppearance(named: .darkAqua)
        }
    }
}
