import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// High-level window and workspace events emitted by `AXObserverManager`.
enum AXWindowEvent: Sendable {
    case windowMoved(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowResized(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowTitleChanged(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case focusedWindowChanged(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case mainWindowChanged(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowCreated(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowDestroyed(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowMinimized(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case windowDeminiaturized(pid: pid_t, windowID: CGWindowID?, element: AXElementRef)
    case applicationLaunched(pid: pid_t)
    case applicationTerminated(pid: pid_t)
    case applicationActivated(pid: pid_t)
    case applicationUnhidden(pid: pid_t)
    case activeSpaceChanged
}

/// Immutable, Sendable context passed via `refcon` into C-level `AXObserver` callbacks.
private nonisolated final class AXObserverCallbackContext: Sendable {
    let pid: pid_t
    let continuation: AsyncStream<AXWindowEvent>.Continuation

    init(pid: pid_t, continuation: AsyncStream<AXWindowEvent>.Continuation) {
        self.pid = pid
        self.continuation = continuation
    }
}

/// C-compatible callback invoked on the main RunLoop whenever an observed app emits an AX notification.
private nonisolated func ledgeAXObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let context = Unmanaged<AXObserverCallbackContext>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    let axWindow = AXWindow(element: element, pid: context.pid)
    let windowID = axWindow.windowID
    let elementRef = AXElementRef(element)

    let event: AXWindowEvent? = switch name {
    case kAXMovedNotification:
        .windowMoved(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXResizedNotification:
        .windowResized(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXTitleChangedNotification:
        .windowTitleChanged(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXFocusedWindowChangedNotification:
        .focusedWindowChanged(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXMainWindowChangedNotification:
        .mainWindowChanged(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXWindowCreatedNotification:
        .windowCreated(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXUIElementDestroyedNotification:
        .windowDestroyed(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXWindowMiniaturizedNotification:
        .windowMinimized(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXWindowDeminiaturizedNotification:
        .windowDeminiaturized(pid: context.pid, windowID: windowID, element: elementRef)
    case kAXApplicationActivatedNotification:
        .applicationActivated(pid: context.pid)
    default:
        nil
    }

    if let event {
        context.continuation.yield(event)
    }
}

/// Manages per-PID `AXObserver` registrations and `NSWorkspace` lifecycle notifications,
/// exposing a single unified `AsyncStream<AXWindowEvent>`.
@MainActor
final class AXObserverManager {
    private struct ObserverEntry {
        let observer: AXObserver
        let appElement: AXUIElement
        let runLoopSource: CFRunLoopSource
        let context: AXObserverCallbackContext
        let registeredNotifications: [String]
    }

    private static let axMessagingTimeoutSeconds: Float = 0.25

    private static let observedNotifications: [String] = [
        kAXMovedNotification,
        kAXResizedNotification,
        kAXTitleChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXApplicationActivatedNotification,
    ]

    private var entriesByPID: [pid_t: ObserverEntry] = [:]
    private var continuation: AsyncStream<AXWindowEvent>.Continuation?
    private var workspaceTasks: [Task<Void, Never>] = []
    private(set) var isRunning = false

    private let currentProcessPID = ProcessInfo.processInfo.processIdentifier

    /// Starts observing all currently running regular applications and future workspace changes.
    func start() -> AsyncStream<AXWindowEvent> {
        stop()

        let (stream, continuation) = AsyncStream<AXWindowEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        self.continuation = continuation
        self.isRunning = true

        attachToRunningApplications()
        startWorkspaceMonitoring(continuation: continuation)

        return stream
    }

    /// Detaches all AX observers, removes their RunLoop sources, and stops workspace monitoring.
    func stop() {
        for task in workspaceTasks {
            task.cancel()
        }
        workspaceTasks.removeAll()

        for pid in Array(entriesByPID.keys) {
            detachObserver(for: pid)
        }

        continuation?.finish()
        continuation = nil
        isRunning = false
    }

    /// Number of applications currently attached to an `AXObserver`.
    var observedApplicationCount: Int {
        entriesByPID.count
    }

    /// Validates existing observer registrations and attaches observers to any newly authorized
    /// running applications (for example, after macOS 27.3 per-app grants, revocations, or upgrades).
    /// Pass `rebuildExisting: true` after a permission-level transition to recreate observers cleanly.
    func refreshObservers(rebuildExisting: Bool = false) {
        guard isRunning else { return }

        if rebuildExisting {
            for pid in Array(entriesByPID.keys) {
                detachObserver(for: pid)
            }
        } else {
            for pid in Array(entriesByPID.keys) {
                pruneObserverIfInvalidated(for: pid)
            }
        }

        attachToRunningApplications()
    }

    // MARK: - Observer Attachment

    private func attachToRunningApplications() {
        for app in NSWorkspace.shared.runningApplications {
            guard shouldObserve(application: app) else { continue }
            attachObserver(for: app.processIdentifier)
        }
    }

    private func ensureObserver(for pid: pid_t) {
        pruneObserverIfInvalidated(for: pid)
        attachObserver(for: pid)
    }

    /// Verifies that an existing `AXObserver` registration is still live on the target process.
    /// Preserves healthy registrations (`.notificationAlreadyRegistered`) and transient busy-app
    /// failures (`.cannotComplete`), while pruning definitively invalidated or dropped entries so
    /// `attachObserver(for:)` can rebuild them cleanly when authorized.
    private func pruneObserverIfInvalidated(for pid: pid_t) {
        guard let entry = entriesByPID[pid] else { return }
        guard let probeNotification = entry.registeredNotifications.first else {
            detachObserver(for: pid)
            return
        }
        let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
        let status = AXObserverAddNotification(
            entry.observer,
            entry.appElement,
            probeNotification as CFString,
            refcon
        )
        switch status {
        case .notificationAlreadyRegistered, .cannotComplete:
            return
        default:
            detachObserver(for: pid)
        }
    }

    private func shouldObserve(application: NSRunningApplication) -> Bool {
        guard application.processIdentifier != currentProcessPID,
              !application.isTerminated else {
            return false
        }
        // Only regular apps present standard user-manageable windows.
        return application.activationPolicy == .regular
    }

    private func attachObserver(for pid: pid_t) {
        guard entriesByPID[pid] == nil, let continuation else { return }

        var rawObserver: AXObserver?
        let createStatus = AXObserverCreate(pid, ledgeAXObserverCallback, &rawObserver)
        guard createStatus == .success, let observer = rawObserver else {
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeoutSeconds)
        let context = AXObserverCallbackContext(pid: pid, continuation: continuation)
        let refcon = Unmanaged.passUnretained(context).toOpaque()

        var registeredNotifications: [String] = []
        for notification in Self.observedNotifications {
            let status = AXObserverAddNotification(
                observer,
                appElement,
                notification as CFString,
                refcon
            )
            if status == .success || status == .notificationAlreadyRegistered {
                registeredNotifications.append(notification)
            } else if status == .cannotComplete || status == .apiDisabled {
                // Stop immediately if the target app is unresponsive or unauthorized so we never
                // stall the main actor across all 10 registration calls.
                break
            }
        }

        guard !registeredNotifications.isEmpty else { return }

        let runLoopSource = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        entriesByPID[pid] = ObserverEntry(
            observer: observer,
            appElement: appElement,
            runLoopSource: runLoopSource,
            context: context,
            registeredNotifications: registeredNotifications
        )
    }

    private func detachObserver(for pid: pid_t) {
        guard let entry = entriesByPID.removeValue(forKey: pid) else { return }

        for notification in Self.observedNotifications {
            AXObserverRemoveNotification(entry.observer, entry.appElement, notification as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.runLoopSource, .defaultMode)
    }

    // MARK: - NSWorkspace Monitoring (Swift Concurrency)

    private func startWorkspaceMonitoring(continuation: AsyncStream<AXWindowEvent>.Continuation) {
        let center = NSWorkspace.shared.notificationCenter

        let launchTask = Task { [weak self] in
            for await notification in center.notifications(named: NSWorkspace.didLaunchApplicationNotification) {
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      self.shouldObserve(application: app) else {
                    continue
                }
                self.attachObserver(for: app.processIdentifier)
                continuation.yield(.applicationLaunched(pid: app.processIdentifier))
            }
        }

        let terminateTask = Task { [weak self] in
            for await notification in center.notifications(named: NSWorkspace.didTerminateApplicationNotification) {
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    continue
                }
                self.detachObserver(for: app.processIdentifier)
                continuation.yield(.applicationTerminated(pid: app.processIdentifier))
            }
        }

        let activateTask = Task { [weak self] in
            for await notification in center.notifications(named: NSWorkspace.didActivateApplicationNotification) {
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    continue
                }
                continuation.yield(.applicationActivated(pid: app.processIdentifier))
                if self.shouldObserve(application: app) {
                    self.ensureObserver(for: app.processIdentifier)
                }
            }
        }

        let unhideTask = Task { [weak self] in
            for await notification in center.notifications(named: NSWorkspace.didUnhideApplicationNotification) {
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    continue
                }
                continuation.yield(.applicationUnhidden(pid: app.processIdentifier))
                if self.shouldObserve(application: app) {
                    self.ensureObserver(for: app.processIdentifier)
                }
            }
        }

        let spaceTask = Task {
            for await _ in center.notifications(named: NSWorkspace.activeSpaceDidChangeNotification) {
                continuation.yield(.activeSpaceChanged)
            }
        }

        workspaceTasks = [launchTask, terminateTask, activateTask, unhideTask, spaceTask]
    }
}
