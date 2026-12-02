import AppKit
import CoreGraphics
import Foundation

/// Pure description of a display's geometry in both AppKit and Accessibility coordinate spaces.
///
/// - AppKit/Cocoa uses a bottom-left origin anchored at the primary screen's bottom-left corner
///   (y increases upward).
/// - Accessibility (`AXUIElement`) and CoreGraphics (`CGWindowList`) use a top-left origin
///   anchored at the primary screen's top-left corner (y increases downward).
nonisolated struct DisplayMetrics: Equatable, Sendable {
    /// Full display frame in AX/CG coordinates (top-left origin).
    let axFrame: CGRect
    /// Visible display frame in AX/CG coordinates (excluding the macOS menu bar and Dock).
    let axVisibleFrame: CGRect

    /// Height of the primary display used for converting between AX and AppKit vertical axes.
    let primaryScreenHeight: CGFloat

    init(axFrame: CGRect, axVisibleFrame: CGRect, primaryScreenHeight: CGFloat) {
        self.axFrame = axFrame
        self.axVisibleFrame = axVisibleFrame
        self.primaryScreenHeight = primaryScreenHeight
    }

    /// Builds display metrics from live `NSScreen` objects.
    @MainActor
    static func currentScreens() -> [DisplayMetrics] {
        guard let primaryScreen = NSScreen.screens.first else {
            return []
        }
        let primaryHeight = primaryScreen.frame.height
        return NSScreen.screens.map { screen in
            DisplayMetrics(
                axFrame: CoordinateConverter.appKitRectToAX(
                    screen.frame,
                    primaryScreenHeight: primaryHeight
                ),
                axVisibleFrame: CoordinateConverter.appKitRectToAX(
                    screen.visibleFrame,
                    primaryScreenHeight: primaryHeight
                ),
                primaryScreenHeight: primaryHeight
            )
        }
    }
}

/// Computed layout for positioning a floating Ledge tab shelf above a target window.
nonisolated struct TabBarPlacement: Equatable, Sendable {
    /// Frame for the floating `NSPanel` in AppKit coordinates (bottom-left origin).
    let panelAppKitFrame: CGRect
    /// Frame for the floating `NSPanel` in AX coordinates (top-left origin).
    let panelAXFrame: CGRect
    /// If the window sits too close to the menu bar, the adjusted AX frame needed to make room
    /// for the tab shelf above it; `nil` when no window adjustment is required.
    let adjustedWindowAXFrame: CGRect?
}

/// Pure, multi-monitor-aware coordinate conversions between AX/CG and AppKit coordinate spaces.
nonisolated enum CoordinateConverter {
    /// Converts a rectangle from AX/CG coordinates (top-left origin) to AppKit coordinates (bottom-left origin).
    static func axRectToAppKit(_ axRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let appKitY = primaryScreenHeight - axRect.origin.y - axRect.size.height
        return CGRect(
            x: axRect.origin.x,
            y: appKitY,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }

    /// Converts a rectangle from AppKit coordinates (bottom-left origin) to AX/CG coordinates (top-left origin).
    static func appKitRectToAX(_ appKitRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let axY = primaryScreenHeight - appKitRect.origin.y - appKitRect.size.height
        return CGRect(
            x: appKitRect.origin.x,
            y: axY,
            width: appKitRect.size.width,
            height: appKitRect.size.height
        )
    }

    /// Converts a point from AX/CG coordinates (top-left origin) to AppKit coordinates (bottom-left origin).
    static func axPointToAppKit(_ axPoint: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: axPoint.x, y: primaryScreenHeight - axPoint.y)
    }

    /// Converts a point from AppKit coordinates (bottom-left origin) to AX/CG coordinates (top-left origin).
    static func appKitPointToAX(_ appKitPoint: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryScreenHeight - appKitPoint.y)
    }

    /// Selects the display that contains the largest overlapping area with `axRect`,
    /// falling back to the display containing the rect's center or the primary display.
    static func bestDisplay(forAXRect axRect: CGRect, in displays: [DisplayMetrics]) -> DisplayMetrics? {
        guard !displays.isEmpty else { return nil }

        let center = CGPoint(x: axRect.midX, y: axRect.midY)
        var bestMatch: DisplayMetrics?
        var largestArea: CGFloat = 0

        for display in displays {
            let intersection = display.axFrame.intersection(axRect)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > largestArea {
                    largestArea = area
                    bestMatch = display
                }
            }
        }

        if let bestMatch {
            return bestMatch
        }

        return displays.first { $0.axFrame.contains(center) } ?? displays.first
    }

    /// Default vertical air gap between the floating pill shelf and the grouped window's top edge.
    static let defaultShelfVerticalGap: CGFloat = 5
    /// Default horizontal inset on each side so the floating pill aligns with rounded window corners.
    static let defaultShelfHorizontalInset: CGFloat = 6

    /// Computes where the floating tab shelf should sit above `windowAXFrame`, clamping below
    /// the display's top visible edge (menu bar) and suggesting a nudged window frame if needed.
    static func tabBarPlacement(
        forWindowAXFrame windowAXFrame: CGRect,
        tabBarHeight: CGFloat,
        displays: [DisplayMetrics],
        verticalGap: CGFloat = defaultShelfVerticalGap,
        horizontalInset: CGFloat = defaultShelfHorizontalInset,
        minimumWindowHeight: CGFloat = 120
    ) -> TabBarPlacement? {
        guard let display = bestDisplay(forAXRect: windowAXFrame, in: displays),
              windowAXFrame.width > 0,
              tabBarHeight > 0 else {
            return nil
        }

        let resolvedGap = max(0, verticalGap)
        let resolvedInset = min(max(0, horizontalInset), max(0, (windowAXFrame.width - 180) * 0.5))
        let panelX = windowAXFrame.origin.x + resolvedInset
        let panelWidth = windowAXFrame.width - resolvedInset * 2

        let visibleTopY = display.axVisibleFrame.minY
        let idealPanelTopY = windowAXFrame.minY - tabBarHeight - resolvedGap

        let adjustedWindowAXFrame: CGRect?
        let panelAXFrame: CGRect

        if idealPanelTopY < visibleTopY {
            // The window sits flush against (or too close to) the menu bar.
            // Place the floating shelf below the menu bar and nudge/shrink the window beneath it
            // while preserving the floating separation gap.
            let requiredWindowTopY = visibleTopY + tabBarHeight + resolvedGap
            let deltaY = requiredWindowTopY - windowAXFrame.minY
            let visibleBottomY = display.axVisibleFrame.maxY
            let availableHeight = max(minimumWindowHeight, visibleBottomY - requiredWindowTopY)
            let newHeight = min(windowAXFrame.height, availableHeight)

            // If shrinking slightly keeps the window inside the visible frame, prefer preserving
            // its bottom edge when it already extended near the bottom; otherwise shift downward.
            let bottomPreservingHeight = max(minimumWindowHeight, windowAXFrame.height - deltaY)
            let finalHeight: CGFloat
            if windowAXFrame.maxY + deltaY <= visibleBottomY {
                finalHeight = windowAXFrame.height
            } else {
                finalHeight = min(bottomPreservingHeight, newHeight)
            }

            let nudgedWindow = CGRect(
                x: windowAXFrame.origin.x,
                y: requiredWindowTopY,
                width: windowAXFrame.width,
                height: finalHeight
            )
            adjustedWindowAXFrame = nudgedWindow
            panelAXFrame = CGRect(
                x: panelX,
                y: visibleTopY,
                width: panelWidth,
                height: tabBarHeight
            )
        } else {
            adjustedWindowAXFrame = nil
            panelAXFrame = CGRect(
                x: panelX,
                y: idealPanelTopY,
                width: panelWidth,
                height: tabBarHeight
            )
        }

        let panelAppKitFrame = axRectToAppKit(
            panelAXFrame,
            primaryScreenHeight: display.primaryScreenHeight
        )

        return TabBarPlacement(
            panelAppKitFrame: panelAppKitFrame,
            panelAXFrame: panelAXFrame,
            adjustedWindowAXFrame: adjustedWindowAXFrame
        )
    }
}
