import AppKit
import CoreGraphics
import Foundation

/// Global mouse and modifier events observed during cross-application window drags.
nonisolated struct GlobalMouseEvent: Sendable {
    enum Kind: Sendable {
        case leftMouseDown
        case leftMouseDragged
        case leftMouseUp
        case flagsChanged
    }

    let kind: Kind
    /// Cursor location in AppKit global screen coordinates (bottom-left origin).
    let appKitLocation: CGPoint
    let isOptionPressed: Bool
    let timestamp: TimeInterval
}

/// Monitors global mouse drags and Option modifier changes without intercepting or blocking
/// system input events, yielding updates over a Swift Concurrency `AsyncStream`.
@MainActor
final class DragMonitor {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var continuation: AsyncStream<GlobalMouseEvent>.Continuation?
    private(set) var isRunning = false

    func start() -> AsyncStream<GlobalMouseEvent> {
        stop()

        let (stream, continuation) = AsyncStream<GlobalMouseEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(128)
        )
        self.continuation = continuation
        self.isRunning = true

        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .flagsChanged,
        ]

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            guard let mapped = Self.mapEvent(event) else { return }
            continuation.yield(mapped)
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            if let mapped = Self.mapEvent(event) {
                continuation.yield(mapped)
            }
            return event
        }

        return stream
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        continuation?.finish()
        continuation = nil
        isRunning = false
    }

    private nonisolated static func mapEvent(_ event: NSEvent) -> GlobalMouseEvent? {
        let kind: GlobalMouseEvent.Kind? = switch event.type {
        case .leftMouseDown:
            .leftMouseDown
        case .leftMouseDragged:
            .leftMouseDragged
        case .leftMouseUp:
            .leftMouseUp
        case .flagsChanged:
            .flagsChanged
        default:
            nil
        }

        guard let kind else { return nil }
        return GlobalMouseEvent(
            kind: kind,
            appKitLocation: NSEvent.mouseLocation,
            isOptionPressed: event.modifierFlags.contains(.option),
            timestamp: ProcessInfo.processInfo.systemUptime
        )
    }
}
