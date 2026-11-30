import CoreGraphics
import Foundation

/// A visible, on-screen window (or existing group) eligible to receive a dropped window.
nonisolated struct DragDropCandidate: Equatable, Sendable {
    let targetWindowID: CGWindowID
    let targetGroupID: UUID?
    let targetTabCount: Int
    /// Target window bounds in AX coordinates (top-left origin).
    let windowAXFrame: CGRect
    /// Floating shelf bounds in AX coordinates if the target already belongs to a group.
    let tabBarAXFrame: CGRect?
    let appName: String
    let title: String

    var displayLabel: String {
        if let _ = targetGroupID, targetTabCount > 1 {
            return "Add to group (\(targetTabCount) tabs)"
        }
        let name = title.isEmpty ? appName : appName
        return "Group with \(name)"
    }
}

/// Active drop-target match produced once hover dwell or Option-key conditions are satisfied.
nonisolated struct DragTargetMatch: Equatable, Sendable {
    let targetWindowID: CGWindowID
    let targetGroupID: UUID?
    let previewPlacement: TabBarPlacement
    let label: String
}

/// Result of evaluating a drag frame / cursor update against `DragToGroupEngine`.
nonisolated enum DragEvaluationResult: Equatable, Sendable {
    /// No drop target is currently hovered.
    case none
    /// Cursor is hovering over a valid target in automatic mode and waiting for dwell to elapse.
    case hoveringPendingDwell(targetWindowID: CGWindowID, remainingSeconds: TimeInterval)
    /// Target is armed and ready to merge on mouse-up.
    case armed(DragTargetMatch)
}

/// Pure, testable state machine for classifying window drags and resolving Drag-to-Group targets.
nonisolated struct DragToGroupEngine: Sendable {
    /// Vertical strip from a target window's top edge treated as its title-bar drop zone.
    static let titleBarHitHeight: CGFloat = 46
    /// Vertical padding around an existing floating tab shelf for forgiving drop targeting.
    static let tabBarHitVerticalPadding: CGFloat = 8
    /// Minimum translation distance before a mouse drag counts as moving a window.
    static let minimumMoveDistance: CGFloat = 6
    /// Maximum size delta allowed for a frame change to be classified as a move rather than a resize.
    static let resizeSizeTolerance: CGFloat = 2

    private(set) var hoveredTargetWindowID: CGWindowID?
    private(set) var hoverStartTime: TimeInterval?
    private(set) var armedMatch: DragTargetMatch?

    /// Returns `true` when the dragged window's origin shifted without changing size,
    /// distinguishing title-bar window drags from window edge resizes or in-app content drags.
    static func isWindowMoveDrag(initialAXFrame: CGRect, currentAXFrame: CGRect) -> Bool {
        let widthDelta = abs(currentAXFrame.width - initialAXFrame.width)
        let heightDelta = abs(currentAXFrame.height - initialAXFrame.height)
        guard widthDelta <= resizeSizeTolerance, heightDelta <= resizeSizeTolerance else {
            return false
        }

        let dx = currentAXFrame.origin.x - initialAXFrame.origin.x
        let dy = currentAXFrame.origin.y - initialAXFrame.origin.y
        return hypot(dx, dy) >= minimumMoveDistance
    }

    /// Finds the frontmost candidate whose floating tab shelf or title-bar strip contains `cursorAXPoint`.
    static func hitTestCandidate(
        at cursorAXPoint: CGPoint,
        candidates: [DragDropCandidate]
    ) -> DragDropCandidate? {
        for candidate in candidates {
            if let tabBarAXFrame = candidate.tabBarAXFrame {
                let expandedShelf = tabBarAXFrame.insetBy(dx: 0, dy: -tabBarHitVerticalPadding)
                if expandedShelf.contains(cursorAXPoint) {
                    return candidate
                }
            }

            let titleBarRect = CGRect(
                x: candidate.windowAXFrame.minX,
                y: candidate.windowAXFrame.minY,
                width: candidate.windowAXFrame.width,
                height: min(titleBarHitHeight, candidate.windowAXFrame.height)
            )
            if titleBarRect.contains(cursorAXPoint) {
                return candidate
            }
        }
        return nil
    }

    /// Evaluates cursor position, Option modifier, and hover dwell timing against available targets.
    mutating func evaluate(
        cursorAXPoint: CGPoint,
        isOptionPressed: Bool,
        mode: DragToGroupMode,
        hoverDwellDuration: TimeInterval,
        tabBarHeight: CGFloat,
        candidates: [DragDropCandidate],
        displays: [DisplayMetrics],
        now: TimeInterval
    ) -> DragEvaluationResult {
        guard mode != .disabled else {
            reset()
            return .none
        }

        guard let candidate = Self.hitTestCandidate(at: cursorAXPoint, candidates: candidates) else {
            reset()
            return .none
        }

        // Compute the preview shelf frame positioned above the hovered target window.
        let previewPlacement: TabBarPlacement?
        if let existingShelfAX = candidate.tabBarAXFrame,
           let display = CoordinateConverter.bestDisplay(forAXRect: candidate.windowAXFrame, in: displays) {
            let appKitFrame = CoordinateConverter.axRectToAppKit(
                existingShelfAX,
                primaryScreenHeight: display.primaryScreenHeight
            )
            previewPlacement = TabBarPlacement(
                panelAppKitFrame: appKitFrame,
                panelAXFrame: existingShelfAX,
                adjustedWindowAXFrame: nil
            )
        } else {
            previewPlacement = CoordinateConverter.tabBarPlacement(
                forWindowAXFrame: candidate.windowAXFrame,
                tabBarHeight: tabBarHeight,
                displays: displays
            )
        }

        guard let previewPlacement else {
            reset()
            return .none
        }

        let match = DragTargetMatch(
            targetWindowID: candidate.targetWindowID,
            targetGroupID: candidate.targetGroupID,
            previewPlacement: previewPlacement,
            label: candidate.displayLabel
        )

        switch mode {
        case .disabled:
            reset()
            return .none

        case .optionOnly:
            guard isOptionPressed else {
                reset()
                return .none
            }
            hoveredTargetWindowID = candidate.targetWindowID
            hoverStartTime = now
            armedMatch = match
            return .armed(match)

        case .automaticAndOption:
            if isOptionPressed {
                // Holding Option snaps immediately without waiting for hover dwell.
                hoveredTargetWindowID = candidate.targetWindowID
                if hoverStartTime == nil {
                    hoverStartTime = now
                }
                armedMatch = match
                return .armed(match)
            }

            if hoveredTargetWindowID != candidate.targetWindowID {
                hoveredTargetWindowID = candidate.targetWindowID
                hoverStartTime = now
                armedMatch = nil
            }

            let start = hoverStartTime ?? now
            let elapsed = now - start
            let requiredDwell = max(0, hoverDwellDuration)

            if elapsed >= requiredDwell {
                armedMatch = match
                return .armed(match)
            } else {
                armedMatch = nil
                return .hoveringPendingDwell(
                    targetWindowID: candidate.targetWindowID,
                    remainingSeconds: requiredDwell - elapsed
                )
            }
        }
    }

    mutating func reset() {
        hoveredTargetWindowID = nil
        hoverStartTime = nil
        armedMatch = nil
    }
}
