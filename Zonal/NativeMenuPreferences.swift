import AppKit

struct NativeMenuItemPreference: Codable, Equatable, Identifiable {
    let id: String
    var isVisible = true
    // AX descriptions may include changing or personal data. Labels only live in the editor.
    private enum CodingKeys: String, CodingKey { case id, isVisible }
    var label: String? = nil
}

extension NativeMenuMirror {
    private static let sessionPrefix = "session|"

    static func preferenceKeys(in items: [NativeMenuMirrorItem]) -> [UUID: String] {
        let identifiers = Dictionary(grouping: items, by: \.preferenceID)
        let owners = Dictionary(grouping: items.compactMap { item in item.ownerBundleIdentifier.map { ($0, item.id) } }, by: \.0)
        var keys: [UUID: String] = [:]
        for item in items {
            if item.nativeIdentifier != nil, identifiers[item.preferenceID]?.count == 1 {
                keys[item.id] = item.preferenceID
            } else if item.nativeIdentifier == nil, let bundle = item.ownerBundleIdentifier, owners[bundle]?.count == 1 {
                keys[item.id] = "app|" + bundle
            } else {
                keys[item.id] = sessionPrefix + item.id.uuidString
            }
        }
        return keys
    }

    static func orderedItems(_ items: [NativeMenuMirrorItem], preferences: [NativeMenuItemPreference]) -> [NativeMenuMirrorItem] {
        let keys = preferenceKeys(in: items)
        let configurable = Dictionary(items.compactMap { item in keys[item.id].map { ($0, item) } },
                                      uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let configured = preferences.filter { configurable[$0.id] != nil && seen.insert($0.id).inserted }
        return configured.filter(\.isVisible).compactMap { configurable[$0.id] }
            + items.filter { keys[$0.id].map { !seen.contains($0) } ?? true }
    }

    func effectivePreferences(_ stored: [NativeMenuItemPreference], profileID: String) -> [NativeMenuItemPreference] {
        guard let sessionPreferences = sessionPreferences[profileID] else { return stored }
        let saved = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = sessionPreferences.compactMap { $0.id.hasPrefix(Self.sessionPrefix) ? $0 : saved[$0.id] }
        let orderedIDs = Set(ordered.map(\.id))
        return ordered + stored.filter { !orderedIDs.contains($0.id) }
    }

    func saveSettingsRows(_ rows: [NativeMenuItemPreference], keeping stored: [NativeMenuItemPreference], profileID: String) -> [NativeMenuItemPreference] {
        sessionPreferences[profileID] = rows.contains { $0.id.hasPrefix(Self.sessionPrefix) } ? rows : nil
        let ids = Set(rows.map(\.id))
        let durable = rows + stored.filter { !ids.contains($0.id) }
        return durable.compactMap { row in
            row.id.hasPrefix(Self.sessionPrefix) ? nil : NativeMenuItemPreference(id: row.id, isVisible: row.isVisible)
        }
    }

    func settingsRows(preferences: [NativeMenuItemPreference], profileID: String) -> [NativeMenuItemPreference] {
        let current = self.profileID == nil || self.profileID == profileID
            ? lastCapturedDisplay.flatMap { items[$0] } ?? [] : []
        var known = Set<String>()
        let keys = Self.preferenceKeys(in: current)
        let live = Dictionary(current.compactMap { item in keys[item.id].map { ($0, item) } },
                              uniquingKeysWith: { first, _ in first })
        let configured = effectivePreferences(preferences, profileID: profileID).filter {
            (!$0.id.hasPrefix(Self.sessionPrefix) || live[$0.id] != nil) && known.insert($0.id).inserted
        }.map { preference in
            var row = preference
            row.label = live[row.id]?.label ?? row.label
            return row
        }
        return configured + current.compactMap { item in
            guard let key = keys[item.id], known.insert(key).inserted else { return nil }
            return NativeMenuItemPreference(id: key, label: item.label)
        }
    }

    func settingsItems() -> [String: NativeMenuMirrorItem] {
        let current = lastCapturedDisplay.flatMap { items[$0] } ?? []
        let keys = Self.preferenceKeys(in: current)
        return Dictionary(current.compactMap { item in keys[item.id].map { ($0, item) } },
                          uniquingKeysWith: { first, _ in first })
    }

    var settingsPalette: NativeMenuPalette? {
        lastCapturedDisplay.flatMap { palette(on: $0) }
    }
}
