import AppKit
import ApplicationServices
import Foundation
import Observation

/// Tracks macOS Accessibility trust status and guides the user through enabling it.
@Observable
@MainActor
final class PermissionsManager {
    private(set) var isAccessibilityGranted: Bool
    /// Invoked immediately on the main actor whenever Accessibility trust changes.
    var onStatusChanged: (@MainActor (Bool) -> Void)?
    private var pollingTask: Task<Void, Never>?

    init() {
        self.isAccessibilityGranted = AXIsProcessTrusted()
    }

    /// Re-checks whether Ledge is currently trusted for Accessibility control.
    @discardableResult
    func refreshStatus() -> Bool {
        let trusted = AXIsProcessTrusted()
        if trusted != isAccessibilityGranted {
            isAccessibilityGranted = trusted
            onStatusChanged?(trusted)
        }
        return trusted
    }

    /// Triggers the macOS Accessibility permission prompt if not yet granted.
    func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if trusted != isAccessibilityGranted {
            isAccessibilityGranted = trusted
            onStatusChanged?(trusted)
        }
        if !trusted {
            startPollingUntilGranted()
        }
    }

    /// Opens System Settings directly to Privacy & Security -> Accessibility.
    func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
        startPollingUntilGranted()
    }

    /// Polls Accessibility status periodically while waiting for the user to toggle permission.
    func startPollingUntilGranted(interval: Duration = .seconds(1)) {
        guard pollingTask == nil else { return }

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                if self.refreshStatus() {
                    self.pollingTask = nil
                    return
                }
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }
}
