import AppKit
import ApplicationServices
import Foundation
import Observation

/// Granularity of macOS Accessibility / System & App Protection Override authorization.
nonisolated enum AccessibilityAccessLevel: Equatable, Sendable {
    /// No authorization has been granted yet.
    case notGranted
    /// macOS 27.3+ per-app authorization ("Choose Apps"): Ledge can control only selected apps.
    case selectedApps
    /// Full authorization across all apps (pre-27.3 Accessibility or 27.3+ "Override System Protections").
    case fullAccess

    var isGranted: Bool {
        self != .notGranted
    }
}

/// Tracks macOS Accessibility / System & App Protection Override trust status
/// and guides the user through enabling it.
@Observable
@MainActor
final class PermissionsManager {
    private static let promptOptionKey = "AXTrustedCheckOptionPrompt"
    /// macOS 27.3+ `kAXTrustedCheckOptionTargetBundleIdentifier` option key (resolved by string
    /// so Ledge compiles cleanly against earlier SDKs while using the 27.3 runtime API).
    private static let targetBundleIdentifierOptionKey = "AXTrustedCheckOptionTargetBundleIdentifier"
    /// macOS 27.3+ `kAXTrustedCheckTargetAllApplications` sentinel (`*`) for full all-apps trust.
    private static let allApplicationsTarget = "*"

    /// Ordered System Settings URL candidates from most specific to broadest fallback.
    static let settingsURLCandidates: [URL] = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        "x-apple.systempreferences:",
    ].compactMap(URL.init(string:))

    private(set) var accessLevel: AccessibilityAccessLevel
    let osVersion: OperatingSystemVersion

    /// Invoked immediately on the main actor whenever overall granted status flips.
    var onStatusChanged: (@MainActor (Bool) -> Void)?
    /// Invoked immediately on the main actor whenever access granularity changes
    /// (including upgrading from `.selectedApps` to `.fullAccess`).
    var onAccessLevelChanged: (@MainActor (AccessibilityAccessLevel) -> Void)?

    private let trustChecker: @MainActor (_ prompt: Bool) -> AccessibilityAccessLevel
    private let urlOpener: @MainActor (URL) -> Bool
    private var pollingTask: Task<Void, Never>?

    var isAccessibilityGranted: Bool {
        accessLevel.isGranted
    }

    var isLimitedToSelectedApps: Bool {
        accessLevel == .selectedApps
    }

    /// `true` on macOS 27.3+, where Apple split Accessibility into assistive-only Accessibility
    /// and System & App Protection Override and removed automatic system prompts for general apps.
    var usesSystemProtectionOverrideFlow: Bool {
        Self.isSystemProtectionOverrideVersion(osVersion)
    }

    var settingsPaneName: String {
        Self.settingsPaneName(for: osVersion)
    }

    var settingsPathDescription: String {
        "System Settings → Privacy & Security → \(settingsPaneName)"
    }

    init(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        trustChecker: (@MainActor (_ prompt: Bool) -> AccessibilityAccessLevel)? = nil,
        urlOpener: (@MainActor (URL) -> Bool)? = nil
    ) {
        self.osVersion = osVersion
        let resolvedTrustChecker = trustChecker ?? { prompt in
            Self.querySystemAccessLevel(prompt: prompt, osVersion: osVersion)
        }
        self.trustChecker = resolvedTrustChecker
        self.urlOpener = urlOpener ?? { url in
            NSWorkspace.shared.open(url)
        }
        self.accessLevel = resolvedTrustChecker(false)
    }

    static func isSystemProtectionOverrideVersion(_ version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }

    static func settingsPaneName(for version: OperatingSystemVersion) -> String {
        if isSystemProtectionOverrideVersion(version) {
            return "System & App Protection Override"
        }
        if version.majorVersion >= 27 {
            return "Device Control and Data Access"
        }
        return "Accessibility"
    }

    static func querySystemAccessLevel(
        prompt: Bool,
        osVersion: OperatingSystemVersion
    ) -> AccessibilityAccessLevel {
        let hasAnyAccess: Bool
        if prompt {
            let options = [promptOptionKey: true] as CFDictionary
            hasAnyAccess = AXIsProcessTrustedWithOptions(options)
        } else {
            hasAnyAccess = AXIsProcessTrusted()
        }

        // On macOS 27.3+, untargeted `AXIsProcessTrusted()` returns `true` whenever at least one
        // target app is authorized (including scoped "Choose Apps" grants). Querying with
        // `kAXTrustedCheckTargetAllApplications` ("*") distinguishes full override from partial access.
        guard hasAnyAccess else {
            return .notGranted
        }

        if isSystemProtectionOverrideVersion(osVersion) {
            let allAppsOptions = [
                targetBundleIdentifierOptionKey: allApplicationsTarget,
            ] as CFDictionary
            let hasAllAppsAccess = AXIsProcessTrustedWithOptions(allAppsOptions)
            return hasAllAppsAccess ? .fullAccess : .selectedApps
        }

        return .fullAccess
    }

    /// Re-checks whether Ledge is currently trusted for window control.
    @discardableResult
    func refreshStatus() -> Bool {
        applyAccessLevel(trustChecker(false))
        return isAccessibilityGranted
    }

    /// Triggers the macOS permission prompt on macOS < 27.3, or registers the request
    /// under "Recently Requested" and opens System Settings directly on macOS 27.3+.
    func requestAccessibilityPermission() {
        applyAccessLevel(trustChecker(true))
        if !isAccessibilityGranted {
            if usesSystemProtectionOverrideFlow {
                openAccessibilitySettings(registerRequest: false)
            } else {
                startPollingUntilGranted()
            }
        }
    }

    /// Opens System Settings directly to the Accessibility / System & App Protection Override pane.
    func openAccessibilitySettings() {
        openAccessibilitySettings(registerRequest: true)
    }

    private func openAccessibilitySettings(registerRequest: Bool) {
        // On macOS 27.3+, silently issuing a prompt check records Ledge under
        // System & App Protection Override → "+" → "Recently Requested".
        if registerRequest && usesSystemProtectionOverrideFlow && !isAccessibilityGranted {
            applyAccessLevel(trustChecker(true))
        }

        for url in Self.settingsURLCandidates {
            if urlOpener(url) {
                break
            }
        }

        if !isAccessibilityGranted {
            startPollingUntilGranted()
        }
    }

    /// Polls permission status periodically while waiting for the user to enable access.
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

    private func applyAccessLevel(_ newLevel: AccessibilityAccessLevel) {
        let previousLevel = accessLevel
        guard newLevel != previousLevel else { return }

        accessLevel = newLevel
        if newLevel.isGranted != previousLevel.isGranted {
            onStatusChanged?(newLevel.isGranted)
        }
        onAccessLevelChanged?(newLevel)
    }
}
