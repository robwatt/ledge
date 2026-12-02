import Foundation
import Observation

/// Controls how dragging a window onto another window triggers tab grouping.
enum DragToGroupMode: String, CaseIterable, Identifiable, Sendable {
    /// Automatically offers grouping after hovering over another window's title bar,
    /// or triggers immediately while holding the Option key.
    case automaticAndOption
    /// Requires holding the Option key while dragging a window onto another window.
    case optionOnly
    /// Disables drag-to-group; windows can still be grouped via menu bar or shortcuts.
    case disabled

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automaticAndOption:
            "Automatic Hover + Option Key"
        case .optionOnly:
            "Hold Option Key Only"
        case .disabled:
            "Disabled"
        }
    }

    var summary: String {
        switch self {
        case .automaticAndOption:
            "Hover a dragged window over another title bar to group, or hold Option to snap immediately."
        case .optionOnly:
            "Hold Option while dragging a window onto another window's title bar to group them."
        case .disabled:
            "Group windows manually from the Ledge menu bar or keyboard shortcuts."
        }
    }
}

/// Controls the color appearance of Ledge's floating tab shelf and nested tab pills.
enum ShelfAppearance: String, CaseIterable, Identifiable, Sendable {
    /// Automatically follows macOS System Light / Dark appearance.
    case system
    /// Always renders the floating shelf and pills in Light appearance.
    case light
    /// Always renders the floating shelf and pills in Dark appearance.
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system:
            "System"
        case .light:
            "Light"
        case .dark:
            "Dark"
        }
    }
}

/// Persistent user configuration for Ledge.
@Observable
@MainActor
final class LedgeSettings {
    private enum Keys {
        static let dragToGroupMode = "ledge.dragToGroupMode"
        static let hoverDwellDuration = "ledge.hoverDwellDuration"
        static let tabBarHeight = "ledge.tabBarHeight"
        static let shelfBackgroundOpacity = "ledge.shelfBackgroundOpacity"
        static let shelfAppearance = "ledge.shelfAppearance"
        static let isPaused = "ledge.isPaused"
        static let globalShortcutsEnabled = "ledge.globalShortcutsEnabled"
        static let syncMinimizeForGroup = "ledge.syncMinimizeForGroup"
        static let excludedBundleIdentifiers = "ledge.excludedBundleIdentifiers"
        static let savedProfiles = "ledge.savedProfiles"
    }

    private let defaults: UserDefaults

    var dragToGroupMode: DragToGroupMode {
        didSet {
            defaults.set(dragToGroupMode.rawValue, forKey: Keys.dragToGroupMode)
        }
    }

    /// Seconds to hover over a target title bar before automatic drag-to-group activates
    /// when Option is not held.
    var hoverDwellDuration: Double {
        didSet {
            defaults.set(hoverDwellDuration, forKey: Keys.hoverDwellDuration)
        }
    }

    /// Height in points of the floating Ledge tab shelf perched above grouped windows.
    var tabBarHeight: Double {
        didSet {
            defaults.set(tabBarHeight, forKey: Keys.tabBarHeight)
        }
    }

    /// Background opacity (`0.0...1.0`) for the floating pill container behind grouped tabs.
    var shelfBackgroundOpacity: Double {
        didSet {
            let clamped = min(max(shelfBackgroundOpacity, 0.0), 1.0)
            if clamped != shelfBackgroundOpacity {
                shelfBackgroundOpacity = clamped
                return
            }
            defaults.set(shelfBackgroundOpacity, forKey: Keys.shelfBackgroundOpacity)
        }
    }

    /// Appearance mode (`system`, `light`, or `dark`) for the floating tab shelf and pills.
    var shelfAppearance: ShelfAppearance {
        didSet {
            defaults.set(shelfAppearance.rawValue, forKey: Keys.shelfAppearance)
        }
    }

    /// Temporarily suspends window observation and overlay synchronization without quitting.
    var isPaused: Bool {
        didSet {
            defaults.set(isPaused, forKey: Keys.isPaused)
        }
    }

    /// Enables system-wide keyboard shortcuts for cycling tabs and managing groups.
    var globalShortcutsEnabled: Bool {
        didSet {
            defaults.set(globalShortcutsEnabled, forKey: Keys.globalShortcutsEnabled)
        }
    }

    /// Minimizes and restores all windows in a group together when the active window minimizes.
    var syncMinimizeForGroup: Bool {
        didSet {
            defaults.set(syncMinimizeForGroup, forKey: Keys.syncMinimizeForGroup)
        }
    }

    /// Bundle identifiers ignored by Ledge window discovery and Drag-to-Group.
    private(set) var excludedBundleIdentifiers: [String] {
        didSet {
            defaults.set(excludedBundleIdentifiers, forKey: Keys.excludedBundleIdentifiers)
        }
    }

    /// Saved multi-app group profiles that can be launched and grouped in one click.
    private(set) var savedProfiles: [SavedGroupProfile] {
        didSet {
            persistSavedProfiles()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawMode = defaults.string(forKey: Keys.dragToGroupMode),
           let storedMode = DragToGroupMode(rawValue: rawMode) {
            self.dragToGroupMode = storedMode
        } else {
            self.dragToGroupMode = .automaticAndOption
        }

        if defaults.object(forKey: Keys.hoverDwellDuration) != nil {
            self.hoverDwellDuration = defaults.double(forKey: Keys.hoverDwellDuration)
        } else {
            self.hoverDwellDuration = 0.35
        }

        if defaults.object(forKey: Keys.tabBarHeight) != nil {
            self.tabBarHeight = defaults.double(forKey: Keys.tabBarHeight)
        } else {
            self.tabBarHeight = 32.0
        }

        if defaults.object(forKey: Keys.shelfBackgroundOpacity) != nil {
            self.shelfBackgroundOpacity = min(max(defaults.double(forKey: Keys.shelfBackgroundOpacity), 0.0), 1.0)
        } else {
            self.shelfBackgroundOpacity = 0.85
        }

        if let rawAppearance = defaults.string(forKey: Keys.shelfAppearance),
           let storedAppearance = ShelfAppearance(rawValue: rawAppearance) {
            self.shelfAppearance = storedAppearance
        } else {
            self.shelfAppearance = .system
        }

        self.isPaused = defaults.bool(forKey: Keys.isPaused)

        if defaults.object(forKey: Keys.globalShortcutsEnabled) != nil {
            self.globalShortcutsEnabled = defaults.bool(forKey: Keys.globalShortcutsEnabled)
        } else {
            self.globalShortcutsEnabled = true
        }

        if defaults.object(forKey: Keys.syncMinimizeForGroup) != nil {
            self.syncMinimizeForGroup = defaults.bool(forKey: Keys.syncMinimizeForGroup)
        } else {
            self.syncMinimizeForGroup = true
        }

        if let storedExclusions = defaults.stringArray(forKey: Keys.excludedBundleIdentifiers) {
            self.excludedBundleIdentifiers = Self.normalizedBundleIDs(storedExclusions)
        } else {
            self.excludedBundleIdentifiers = []
        }

        if let data = defaults.data(forKey: Keys.savedProfiles),
           let decoded = try? JSONDecoder().decode([SavedGroupProfile].self, from: data) {
            self.savedProfiles = decoded
        } else {
            self.savedProfiles = []
        }
    }

    // MARK: - Exclusions

    func isBundleExcluded(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
        let normalized = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return excludedBundleIdentifiers.contains { $0.lowercased() == normalized }
    }

    func addExcludedBundleIdentifier(_ bundleIdentifier: String) {
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBundleExcluded(trimmed) else { return }
        excludedBundleIdentifiers = Self.normalizedBundleIDs(excludedBundleIdentifiers + [trimmed])
    }

    func removeExcludedBundleIdentifier(_ bundleIdentifier: String) {
        let target = bundleIdentifier.lowercased()
        excludedBundleIdentifiers.removeAll { $0.lowercased() == target }
    }

    // MARK: - Saved Group Profiles

    func addProfile(_ profile: SavedGroupProfile) {
        savedProfiles.append(profile)
    }

    func removeProfile(id: UUID) {
        savedProfiles.removeAll { $0.id == id }
    }

    func renameProfile(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = savedProfiles.firstIndex(where: { $0.id == id }) else {
            return
        }
        savedProfiles[index].name = trimmed
    }

    func resetToDefaults() {
        dragToGroupMode = .automaticAndOption
        hoverDwellDuration = 0.35
        tabBarHeight = 32.0
        shelfBackgroundOpacity = 0.85
        shelfAppearance = .system
        isPaused = false
        globalShortcutsEnabled = true
        syncMinimizeForGroup = true
        excludedBundleIdentifiers = []
    }

    // MARK: - Private Helpers

    private static func normalizedBundleIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func persistSavedProfiles() {
        guard let encoded = try? JSONEncoder().encode(savedProfiles) else { return }
        defaults.set(encoded, forKey: Keys.savedProfiles)
    }
}
