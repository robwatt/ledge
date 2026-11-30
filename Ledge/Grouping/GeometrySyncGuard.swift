import CoreGraphics
import Foundation

/// Prevents Accessibility observer feedback loops by suppressing incoming move/resize
/// notifications for windows that Ledge just repositioned programmatically.
nonisolated struct GeometrySyncGuard: Sendable {
    private var suppressionDeadlines: [CGWindowID: TimeInterval] = [:]

    /// Records a programmatic geometry write for `windowID` that should suppress echoing
    /// AX callbacks until `now + duration`.
    mutating func markProgrammaticWrite(
        for windowID: CGWindowID,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        duration: TimeInterval = 0.25
    ) {
        let newDeadline = now + max(0, duration)
        if let existing = suppressionDeadlines[windowID], existing > newDeadline {
            return
        }
        suppressionDeadlines[windowID] = newDeadline
    }

    /// Returns `true` if `windowID` is currently within a programmatic write suppression window.
    func isSuppressed(
        windowID: CGWindowID,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard let deadline = suppressionDeadlines[windowID] else {
            return false
        }
        return now < deadline
    }

    /// Removes expired suppression entries to keep the table bounded.
    mutating func purgeExpired(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        suppressionDeadlines = suppressionDeadlines.filter { $0.value > now }
    }

    /// Clears suppression state for a single window (for example when closed or detached).
    mutating func clear(windowID: CGWindowID) {
        suppressionDeadlines.removeValue(forKey: windowID)
    }

    mutating func clearAll() {
        suppressionDeadlines.removeAll()
    }
}
