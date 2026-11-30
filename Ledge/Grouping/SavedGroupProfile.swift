import CoreGraphics
import Foundation

/// Identifies a single application slot inside a `SavedGroupProfile`.
nonisolated struct SavedAppEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let bundleIdentifier: String
    let appName: String

    init(id: UUID = UUID(), bundleIdentifier: String, appName: String) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
    }
}

/// Reusable workspace profile that launches and auto-groups a set of applications.
nonisolated struct SavedGroupProfile: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var appEntries: [SavedAppEntry]
    /// Optional canonical AX frame restored when launching the profile.
    var savedAXFrame: CGRect?

    init(
        id: UUID = UUID(),
        name: String,
        appEntries: [SavedAppEntry],
        savedAXFrame: CGRect? = nil
    ) {
        self.id = id
        self.name = name
        self.appEntries = appEntries
        self.savedAXFrame = savedAXFrame
    }

    /// Creates a profile from an active `TabGroup`'s tabs that expose bundle identifiers.
    @MainActor
    static func from(group: TabGroup, name: String? = nil) -> SavedGroupProfile? {
        let entries = group.tabs.compactMap { tab -> SavedAppEntry? in
            guard let bundleID = tab.bundleIdentifier, !bundleID.isEmpty else { return nil }
            return SavedAppEntry(bundleIdentifier: bundleID, appName: tab.appName)
        }
        guard entries.count >= 2 else { return nil }

        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName: String
        if !trimmedName.isEmpty {
            resolvedName = trimmedName
        } else {
            let uniqueNames = entries.reduce(into: [String]()) { result, entry in
                if !result.contains(entry.appName) {
                    result.append(entry.appName)
                }
            }
            resolvedName = uniqueNames.prefix(3).joined(separator: " + ")
        }

        return SavedGroupProfile(
            name: resolvedName,
            appEntries: entries,
            savedAXFrame: group.canonicalAXFrame
        )
    }
}
