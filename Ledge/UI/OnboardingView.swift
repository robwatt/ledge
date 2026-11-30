import SwiftUI

struct OnboardingView: View {
    let coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss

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
                Label("Accessibility Permission Required", systemImage: "hand.raised.fill")
                    .font(.headline)

                Text(
                    "macOS requires Accessibility access so Ledge can read window positions and titles, follow live moves and resizes, and bring grouped tabs forward. Ledge never requires Screen Recording permission."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            statusCard

            HStack {
                if !coordinator.permissions.isAccessibilityGranted {
                    Button("Prompt for Permission") {
                        coordinator.permissions.requestAccessibilityPermission()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Open System Settings") {
                        coordinator.permissions.openAccessibilitySettings()
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Button(coordinator.permissions.isAccessibilityGranted ? "Done" : "Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear {
            coordinator.permissions.refreshStatus()
            if !coordinator.permissions.isAccessibilityGranted {
                coordinator.permissions.startPollingUntilGranted()
            }
        }
    }

    private var statusCard: some View {
        HStack(spacing: 10) {
            Image(
                systemName: coordinator.permissions.isAccessibilityGranted
                    ? "checkmark.circle.fill"
                    : "clock.badge.exclamationmark"
            )
            .font(.title3)
            .foregroundStyle(coordinator.permissions.isAccessibilityGranted ? .green : .orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    coordinator.permissions.isAccessibilityGranted
                        ? "Accessibility access granted"
                        : "Waiting for Accessibility access…"
                )
                .font(.subheadline.weight(.semibold))

                Text(
                    coordinator.permissions.isAccessibilityGranted
                        ? "Ledge is ready to track windows from the menu bar."
                        : "Enable Ledge in System Settings → Privacy & Security → Accessibility."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
