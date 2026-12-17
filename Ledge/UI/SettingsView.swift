import AppKit
import SwiftUI

struct SettingsView: View {
    let coordinator: AppCoordinator

    var body: some View {
        TabView {
            GeneralSettingsTab(
                settings: coordinator.settings,
                permissions: coordinator.permissions,
                onLayoutPreferenceChanged: {
                    coordinator.groupCoordinator.refreshAllPanels()
                }
            )
            .tabItem {
                Label("General", systemImage: "gearshape")
            }

            ShortcutsSettingsTab(
                settings: coordinator.settings,
                onToggleShortcuts: {
                    coordinator.syncHotKeys()
                }
            )
            .tabItem {
                Label("Shortcuts", systemImage: "keyboard")
            }

            ExcludedAppsSettingsTab(coordinator: coordinator)
                .tabItem {
                    Label("Excluded Apps", systemImage: "hand.raised")
                }

            SavedProfilesSettingsTab(coordinator: coordinator)
                .tabItem {
                    Label("Saved Groups", systemImage: "bookmark")
                }
        }
        .frame(width: 520, height: 460)
        .onAppear {
            coordinator.permissions.refreshStatus()
        }
        .task {
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification
            ) {
                coordinator.permissions.refreshStatus()
            }
        }
    }
}

// MARK: - General Tab

private struct GeneralSettingsTab: View {
    @Bindable var settings: LedgeSettings
    let permissions: PermissionsManager
    let onLayoutPreferenceChanged: () -> Void

    var body: some View {
        Form {
            Section("Drag-to-Group") {
                Picker("Activation Mode", selection: $settings.dragToGroupMode) {
                    ForEach(DragToGroupMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(settings.dragToGroupMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if settings.dragToGroupMode == .automaticAndOption {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Hover Dwell Delay")
                            Spacer()
                            Text("\(settings.hoverDwellDuration, specifier: "%.2f") s")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.hoverDwellDuration, in: 0.15...1.0, step: 0.05)
                        Text("Holding Option snaps immediately without waiting for the hover delay.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Tab Shelf & Window Behavior") {
                Picker("Appearance", selection: $settings.shelfAppearance) {
                    ForEach(ShelfAppearance.allCases) { appearance in
                        Text(appearance.displayName).tag(appearance)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Tab Shelf Height")
                        Spacer()
                        Text("\(Int(settings.tabBarHeight)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.tabBarHeight, in: 28...42, step: 1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Shelf Background Opacity")
                        Spacer()
                        Text("\(Int((settings.shelfBackgroundOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.shelfBackgroundOpacity, in: 0.0...1.0, step: 0.05)
                    Text("Controls the translucency of the floating shelf pill. Drag the empty space on the shelf to move the whole group.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle(
                    "Minimize & Restore Grouped Windows Together",
                    isOn: $settings.syncMinimizeForGroup
                )
            }

            Section("Permissions") {
                HStack {
                    Label(
                        permissionsStatusTitle,
                        systemImage: permissionsStatusIcon
                    )
                    .foregroundStyle(permissionsStatusColor)

                    Spacer()

                    Button("Open System Settings") {
                        permissions.openAccessibilitySettings()
                    }
                }

                if permissions.usesSystemProtectionOverrideFlow {
                    Text(permissionsGuidanceFooter)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Reset General Settings") {
                        settings.resetToDefaults()
                        onLayoutPreferenceChanged()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.tabBarHeight) { _, _ in
            onLayoutPreferenceChanged()
        }
        .onChange(of: settings.shelfAppearance) { _, _ in
            onLayoutPreferenceChanged()
        }
    }

    private var permissionsStatusTitle: String {
        switch permissions.accessLevel {
        case .fullAccess:
            permissions.usesSystemProtectionOverrideFlow
                ? "Full Window Control Granted"
                : "Accessibility Granted"
        case .selectedApps:
            "Selected Apps Only"
        case .notGranted:
            permissions.usesSystemProtectionOverrideFlow
                ? "Window Control Required"
                : "Accessibility Required"
        }
    }

    private var permissionsStatusIcon: String {
        switch permissions.accessLevel {
        case .fullAccess:
            "checkmark.shield.fill"
        case .selectedApps, .notGranted:
            "exclamationmark.shield.fill"
        }
    }

    private var permissionsStatusColor: Color {
        switch permissions.accessLevel {
        case .fullAccess:
            .green
        case .selectedApps, .notGranted:
            .orange
        }
    }

    private var permissionsGuidanceFooter: String {
        switch permissions.accessLevel {
        case .fullAccess:
            "Managed in \(permissions.settingsPathDescription). After installing an updated release, remove (−) and re-add (+) Ledge if permission resets."
        case .selectedApps:
            "Ledge can currently group only the apps you selected. Choose Override System Protections in \(permissions.settingsPathDescription) to group windows from all apps."
        case .notGranted:
            "In \(permissions.settingsPathDescription), remove (−) any older Ledge entry, then click + to add Ledge and allow Override System Protections."
        }
    }
}

// MARK: - Shortcuts Tab

private struct ShortcutsSettingsTab: View {
    @Bindable var settings: LedgeSettings
    let onToggleShortcuts: () -> Void

    var body: some View {
        Form {
            Section {
                Toggle("Enable Global Keyboard Shortcuts", isOn: $settings.globalShortcutsEnabled)
            }

            Section("Registered Shortcuts") {
                ForEach(LedgeShortcutAction.allCases) { action in
                    HStack {
                        Text(action.title)
                        Spacer()
                        Text(action.defaultBinding.keyDisplay)
                            .font(.system(.callout, design: .rounded).weight(.medium))
                            .foregroundStyle(settings.globalShortcutsEnabled ? .primary : .tertiary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.globalShortcutsEnabled) { _, _ in
            onToggleShortcuts()
        }
    }
}

// MARK: - Excluded Apps Tab

private struct ExcludedAppsSettingsTab: View {
    let coordinator: AppCoordinator
    @State private var manualBundleID = ""

    private var runningCandidateApps: [(bundleID: String, name: String)] {
        let currentBundleID = Bundle.main.bundleIdentifier?.lowercased()
        var seen = Set<String>()
        var results: [(String, String)] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier,
                  bundleID.lowercased() != currentBundleID,
                  !coordinator.settings.isBundleExcluded(bundleID),
                  seen.insert(bundleID.lowercased()).inserted else {
                continue
            }
            results.append((bundleID, app.localizedName ?? bundleID))
        }
        return results.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section("Add Application to Exclude") {
                HStack(spacing: 8) {
                    TextField("Bundle Identifier (e.g. com.apple.calculator)", text: $manualBundleID)
                        .textFieldStyle(.roundedBorder)

                    Button("Add") {
                        let trimmed = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        coordinator.excludeApplication(bundleIdentifier: trimmed)
                        manualBundleID = ""
                    }
                    .disabled(manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Menu("Exclude a Running App…") {
                    if runningCandidateApps.isEmpty {
                        Text("No Additional Running Apps")
                    } else {
                        ForEach(runningCandidateApps, id: \.bundleID) { candidate in
                            Button("\(candidate.name) (\(candidate.bundleID))") {
                                coordinator.excludeApplication(bundleIdentifier: candidate.bundleID)
                            }
                        }
                    }
                }
            }

            Section("Excluded Applications") {
                if coordinator.settings.excludedBundleIdentifiers.isEmpty {
                    Text("No excluded applications. Ledge can group windows from all regular macOS apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.settings.excludedBundleIdentifiers, id: \.self) { bundleID in
                        HStack {
                            Text(displayName(for: bundleID))
                            Spacer()
                            Text(bundleID)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                coordinator.includeApplication(bundleIdentifier: bundleID)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove exclusion")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func displayName(for bundleID: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return appURL.deletingPathExtension().lastPathComponent
        }
        return bundleID
    }
}

// MARK: - Saved Profiles Tab

private struct SavedProfilesSettingsTab: View {
    let coordinator: AppCoordinator

    var body: some View {
        Form {
            Section("Saved Group Profiles") {
                if coordinator.settings.savedProfiles.isEmpty {
                    Text(
                        "Save any active group from the menu bar or tab shelf (⋯ → Save Group as Profile) to relaunch and group those apps in one click."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.settings.savedProfiles) { profile in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.callout.weight(.medium))
                                Text(profile.appEntries.map(\.appName).joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Button("Launch & Group") {
                                Task {
                                    await coordinator.launchAndGroup(profile: profile)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(coordinator.isLaunchingProfile || !coordinator.isEngineActive)

                            Button {
                                coordinator.settings.removeProfile(id: profile.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Delete profile")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
