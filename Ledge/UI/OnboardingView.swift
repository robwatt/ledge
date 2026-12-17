import AppKit
import SwiftUI

struct OnboardingView: View {
    let coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    private var permissions: PermissionsManager {
        coordinator.permissions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image("LedgeIcon")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Ledge")
                        .font(.title2.bold())
                    Text("Group any macOS windows under a shared floating tab shelf.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Label(
                    permissions.usesSystemProtectionOverrideFlow
                        ? "Window Control Permission Required"
                        : "Accessibility Permission Required",
                    systemImage: "hand.raised.fill"
                )
                .font(.headline)

                Text(
                    "macOS requires window control access so Ledge can read window positions and titles, follow live moves and resizes, and bring grouped tabs forward. Ledge never requires Screen Recording permission."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if permissions.usesSystemProtectionOverrideFlow && !permissions.isAccessibilityGranted {
                    VStack(alignment: .leading, spacing: 6) {
                        stepRow(1, "Click Open System Settings below to open Privacy & Security → System & App Protection Override.")
                        stepRow(2, "If an older Ledge entry appears after an update, select it and click − first.")
                        stepRow(3, "Click + and select Ledge (under Recently Requested or Applications).")
                        stepRow(4, "Choose Override System Protections to group all apps, or Choose Apps for specific apps only.")
                    }
                    .padding(.top, 2)
                }
            }

            statusCard

            HStack {
                if !permissions.isAccessibilityGranted {
                    if permissions.usesSystemProtectionOverrideFlow {
                        Button("Open System Settings") {
                            permissions.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Prompt for Permission") {
                            permissions.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Open System Settings") {
                            permissions.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                    }
                } else if permissions.isLimitedToSelectedApps {
                    Button("Open System Settings") {
                        permissions.openAccessibilitySettings()
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Button(permissions.isAccessibilityGranted ? "Done" : "Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear {
            permissions.refreshStatus()
            if !permissions.isAccessibilityGranted {
                permissions.startPollingUntilGranted()
            }
        }
        .task {
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification
            ) {
                permissions.refreshStatus()
            }
        }
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number).")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, alignment: .trailing)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusCard: some View {
        let (iconName, iconColor, title, detail): (String, Color, String, String) = switch permissions.accessLevel {
        case .fullAccess:
            (
                "checkmark.circle.fill",
                .green,
                permissions.usesSystemProtectionOverrideFlow
                    ? "Window control access granted"
                    : "Accessibility access granted",
                "Ledge is ready to track windows from the menu bar."
            )
        case .selectedApps:
            (
                "checkmark.shield.fill",
                .orange,
                "Access granted for selected apps",
                "Ledge can group windows for the apps you allowed. Choose Override System Protections in \(permissions.settingsPaneName) to group all apps."
            )
        case .notGranted:
            (
                "clock.badge.exclamationmark",
                .orange,
                permissions.usesSystemProtectionOverrideFlow
                    ? "Waiting for window control access…"
                    : "Waiting for Accessibility access…",
                permissions.usesSystemProtectionOverrideFlow
                    ? "Add Ledge in \(permissions.settingsPathDescription)."
                    : "Enable Ledge in \(permissions.settingsPathDescription)."
            )
        }

        return HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(iconColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))

                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
