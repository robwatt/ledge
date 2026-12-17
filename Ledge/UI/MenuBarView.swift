import AppKit
import SwiftUI

struct MenuBarView: View {
    let coordinator: AppCoordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var selectedWindowIDs: Set<CGWindowID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            Divider()

            if !coordinator.permissions.isAccessibilityGranted {
                permissionRequiredSection
            } else {
                if coordinator.permissions.isLimitedToSelectedApps {
                    limitedAccessNotice
                }
                if !coordinator.groupCoordinator.groups.isEmpty {
                    activeGroupsSection
                    Divider()
                }
                if !coordinator.settings.savedProfiles.isEmpty {
                    savedProfilesSection
                    Divider()
                }
                discoveredWindowsSection
            }

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 390)
        .onAppear {
            coordinator.refreshNow()
            pruneSelection()
        }
        .onChange(of: coordinator.permissions.isAccessibilityGranted) { _, granted in
            if granted {
                coordinator.refreshNow()
                pruneSelection()
            }
        }
        .task {
            for await _ in NotificationCenter.default.notifications(
                named: NSWindow.didBecomeKeyNotification
            ) {
                coordinator.refreshNow()
                pruneSelection()
            }
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image("LedgeIcon")
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Ledge")
                        .font(.headline)
                    #if DEBUG
                    Text("DEV")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(.orange.opacity(0.16), in: Capsule())
                    #endif
                }
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            statusBadge

            Button {
                coordinator.refreshNow()
                pruneSelection()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh open windows")
        }
    }

    private var statusSubtitle: String {
        if !coordinator.permissions.isAccessibilityGranted {
            return coordinator.permissions.usesSystemProtectionOverrideFlow
                ? "Window control permission required"
                : "Accessibility permission required"
        }
        if coordinator.settings.isPaused {
            return "Window tracking paused"
        }
        let groupCount = coordinator.groupCoordinator.groups.count
        let windowCount = coordinator.windowCatalog.windows.count
        if groupCount > 0 {
            let groupLabel = groupCount == 1 ? "1 group" : "\(groupCount) groups"
            return "\(groupLabel) • \(windowCount) open windows"
        }
        let appCount = coordinator.observedApplicationCount
        return "\(windowCount) windows tracked across \(appCount) apps"
    }

    private var statusBadge: some View {
        let (label, color): (String, Color) = if !coordinator.permissions.isAccessibilityGranted {
            ("Setup", .orange)
        } else if coordinator.settings.isPaused {
            ("Paused", .secondary)
        } else {
            ("Active", .green)
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }

    private var permissionRequiredSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                coordinator.permissions.usesSystemProtectionOverrideFlow
                    ? "Allow Window Control Access"
                    : "Enable Accessibility Access"
            )
            .font(.subheadline.weight(.semibold))

            Text(
                coordinator.permissions.usesSystemProtectionOverrideFlow
                    ? "Open \(coordinator.permissions.settingsPathDescription), click +, and add Ledge. If you just updated Ledge, remove (−) the older entry first."
                    : "Ledge uses macOS Accessibility APIs to track window positions, watch moves and resizes, and switch grouped tabs."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(
                    coordinator.permissions.usesSystemProtectionOverrideFlow
                        ? "Open System Settings"
                        : "Grant Permission"
                ) {
                    coordinator.permissions.requestAccessibilityPermission()
                }
                .buttonStyle(.borderedProminent)

                Button("Setup Guide") {
                    NSApp.activate()
                    openWindow(id: LedgeWindowID.onboarding)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var limitedAccessNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.orange)
                .font(.subheadline)

            VStack(alignment: .leading, spacing: 1) {
                Text("Limited to selected apps")
                    .font(.caption.weight(.semibold))
                Text("Only apps allowed in \(coordinator.permissions.settingsPaneName) appear below.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button("Settings") {
                coordinator.permissions.openAccessibilitySettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var activeGroupsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Active Groups")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if coordinator.groupCoordinator.groups.count > 1 {
                    Button("Ungroup All") {
                        coordinator.groupCoordinator.dissolveAllGroups()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 6) {
                ForEach(coordinator.groupCoordinator.groups) { group in
                    ActiveGroupCardView(
                        group: group,
                        onSelectTab: { windowID in
                            coordinator.groupCoordinator.switchTab(in: group.id, to: windowID)
                        },
                        onSaveProfile: {
                            coordinator.saveGroupProfile(for: group.id)
                        },
                        onUngroup: {
                            coordinator.groupCoordinator.ungroupAll(in: group.id)
                        }
                    )
                }
            }
        }
    }

    private var savedProfilesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved Group Profiles")
                .font(.subheadline.weight(.semibold))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(coordinator.settings.savedProfiles) { profile in
                        Button {
                            Task {
                                await coordinator.launchAndGroup(profile: profile)
                            }
                        } label: {
                            Label(profile.name, systemImage: "play.rectangle.on.rectangle")
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(coordinator.isLaunchingProfile || !coordinator.isEngineActive)
                    }
                }
            }
        }
    }

    private var discoveredWindowsSection: some View {
        let ungrouped = coordinator.groupCoordinator.ungroupedWindows()
        let eligibleForQuickGroup = ungrouped.filter { !$0.isMinimized && !$0.isFullScreen }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Open Windows")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                if selectedWindowIDs.count >= 2 {
                    Button("Group Selected (\(selectedWindowIDs.count))") {
                        groupSelectedWindows()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else if eligibleForQuickGroup.count >= 2 {
                    Button("Group Top 2") {
                        coordinator.groupTopTwoWindows()
                        selectedWindowIDs.removeAll()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if coordinator.windowCatalog.windows.isEmpty {
                ContentUnavailableView(
                    "No Standard Windows",
                    systemImage: "macwindow",
                    description: Text("Open two or more application windows to group them.")
                )
                .frame(height: 140)
            } else if coordinator.windowCatalog.windows.count <= 4 {
                windowRowsList
            } else {
                ScrollView {
                    windowRowsList
                }
                .frame(height: 220)
            }
        }
    }

    private var windowRowsList: some View {
        VStack(spacing: 4) {
            ForEach(coordinator.windowCatalog.windows) { window in
                let isGrouped = coordinator.groupCoordinator.isWindowGrouped(window.windowID)
                WindowRowView(
                    window: window,
                    isGrouped: isGrouped,
                    isSelected: selectedWindowIDs.contains(window.windowID),
                    onToggleSelection: {
                        toggleSelection(for: window.windowID)
                    },
                    onFocus: {
                        coordinator.focusWindow(id: window.windowID)
                    }
                )
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button {
                coordinator.setPaused(!coordinator.settings.isPaused)
            } label: {
                Label(
                    coordinator.settings.isPaused ? "Resume" : "Pause",
                    systemImage: coordinator.settings.isPaused ? "play.fill" : "pause.fill"
                )
            }
            .buttonStyle(.bordered)
            .disabled(!coordinator.permissions.isAccessibilityGranted)

            Spacer()

            Button {
                openSettingsWindow()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .buttonStyle(.borderless)

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    private func openSettingsWindow() {
        let openSettingsAction = openSettings
        NSApp.activate()
        openSettingsAction()

        // On first launch of an LSUIElement MenuBarExtra app, NSApp activation is asynchronous
        // and SwiftUI can drop or bury the initial Settings scene open while the popover dismisses.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            NSApp.activate()
            if let settingsWindow = Self.existingSettingsWindow() {
                if !settingsWindow.isVisible {
                    openSettingsAction()
                }
                settingsWindow.makeKeyAndOrderFront(nil)
                settingsWindow.orderFrontRegardless()
            } else {
                openSettingsAction()
                try? await Task.sleep(for: .milliseconds(50))
                NSApp.activate()
                if let settingsWindow = Self.existingSettingsWindow() {
                    settingsWindow.makeKeyAndOrderFront(nil)
                    settingsWindow.orderFrontRegardless()
                }
            }
        }
    }

    private static func existingSettingsWindow() -> NSWindow? {
        NSApp.windows.first { window in
            guard !(window is NSPanel) else { return false }
            if let id = window.identifier?.rawValue,
               id.localizedCaseInsensitiveContains("settings") {
                return true
            }
            return false
        }
    }

    // MARK: - Selection Helpers

    private func toggleSelection(for windowID: CGWindowID) {
        if selectedWindowIDs.contains(windowID) {
            selectedWindowIDs.remove(windowID)
        } else {
            selectedWindowIDs.insert(windowID)
        }
    }

    private func groupSelectedWindows() {
        let orderedSelection = coordinator.windowCatalog.windows
            .map(\.windowID)
            .filter { selectedWindowIDs.contains($0) }
        coordinator.groupWindows(orderedSelection)
        selectedWindowIDs.removeAll()
    }

    private func pruneSelection() {
        let validIDs = Set(coordinator.windowCatalog.windows.map(\.windowID))
        selectedWindowIDs.formIntersection(validIDs)
    }
}

private struct ActiveGroupCardView: View {
    let group: TabGroup
    let onSelectTab: (CGWindowID) -> Void
    let onSaveProfile: () -> Void
    let onUngroup: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("\(group.tabs.count) Tabs", systemImage: "square.stack.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onSaveProfile) {
                    Image(systemName: "bookmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Save group as reusable profile")

                Button("Ungroup", action: onUngroup)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(group.tabs) { tab in
                        let isActive = tab.windowID == group.activeWindowID
                        Button {
                            onSelectTab(tab.windowID)
                        } label: {
                            HStack(spacing: 5) {
                                appIcon(for: tab.pid)
                                    .resizable()
                                    .frame(width: 13, height: 13)
                                Text(tab.displayTitle)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isActive ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
    }

    private func appIcon(for pid: pid_t) -> Image {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            return Image(nsImage: icon)
        }
        return Image(systemName: "macwindow")
    }
}

private struct WindowRowView: View {
    let window: WindowSnapshot
    let isGrouped: Bool
    let isSelected: Bool
    let onToggleSelection: () -> Void
    let onFocus: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleSelection) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .font(.body)
            }
            .buttonStyle(.plain)
            .help("Select window to group")

            Button(action: onFocus) {
                HStack(spacing: 8) {
                    appIcon
                        .resizable()
                        .frame(width: 20, height: 20)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(window.displayTitle)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 6) {
                            Text(window.appName)
                            Text("•")
                            Text("\(Int(window.axFrame.width))×\(Int(window.axFrame.height))")
                            if isGrouped {
                                Text("• Grouped")
                                    .foregroundStyle(.tint)
                            } else if window.isMinimized {
                                Text("• Minimized")
                            } else if window.isFullScreen {
                                Text("• Full Screen")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isSelected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private var appIcon: Image {
        if let icon = NSRunningApplication(processIdentifier: window.pid)?.icon {
            return Image(nsImage: icon)
        }
        return Image(systemName: "app.fill")
    }
}
