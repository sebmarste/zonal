import AppKit
import Darwin

@MainActor
final class NativeMenuBar {
    struct Preferences: Codable, Equatable {
        var desktop: Bool?
        var controlCenterOption: Int?
        var fullScreenVisible: Bool

        var autoHides: Bool { desktop ?? false }

        func overridingDesktop(_ enabled: Bool) -> Self {
            Self(desktop: enabled, controlCenterOption: NativeMenuBar.systemOption(
                desktopAutoHide: enabled, fullScreenVisible: fullScreenVisible), fullScreenVisible: fullScreenVisible)
        }
    }

    private struct Override: Codable {
        let version: Int
        let original: Preferences
        var previous: Preferences?
        let applied: Preferences

        func owns(_ current: Preferences) -> Bool {
            if current == applied { return true }
            guard let previous, current.fullScreenVisible == applied.fullScreenVisible else { return false }
            // The two preference domains may have been synchronized separately before an interruption.
            return (current.desktop == previous.desktop || current.desktop == applied.desktop)
                && (current.controlCenterOption == previous.controlCenterOption
                    || current.controlCenterOption == applied.controlCenterOption)
        }
    }

    private let overrideURL: URL
    private let read: @MainActor () -> Preferences
    private let set: @MainActor (Preferences, Preferences) -> Bool
    private var activation: Activation?

    private struct Activation: Equatable {
        var profileID: String?
        var autoHides: Bool?
    }

    static let hidingChanged = Notification.Name("AppleInterfaceMenuBarHidingChangedNotification")
    private nonisolated static let desktopKey = "_HIHideMenuBar"
    private static let fullScreenKey = "AppleMenuBarVisibleInFullscreen"
    private static let controlCenter = "com.apple.controlcenter" as CFString
    private static let optionKey = "AutoHideMenuBarOption" as CFString

    init(overrideURL: URL = ZonalStoragePaths.instanceLock.deletingLastPathComponent()
        .appendingPathComponent("native-menu-bar-override.json"),
         read: @escaping @MainActor () -> Preferences = NativeMenuBar.readPreferences,
         set: @escaping @MainActor (Preferences, Preferences) -> Bool = NativeMenuBar.setPreferences) {
        self.overrideURL = overrideURL
        self.read = read
        self.set = set
    }

    nonisolated static var desktopAutoHides: Bool {
        globalBoolean(desktopKey) ?? false
    }

    nonisolated private static func globalBoolean(_ key: String) -> Bool? {
        CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool
    }

    private static func readPreferences() -> Preferences {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(controlCenter, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return Preferences(desktop: globalBoolean(desktopKey),
            controlCenterOption: CFPreferencesCopyValue(optionKey, controlCenter,
                kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Int,
            fullScreenVisible: globalBoolean(fullScreenKey) ?? false)
    }

    nonisolated static func systemOption(desktopAutoHide: Bool, fullScreenVisible: Bool) -> Int {
        switch (desktopAutoHide, fullScreenVisible) {
        case (true, false): 0
        case (true, true): 1
        case (false, false): 2
        case (false, true): 3
        }
    }

    /// Applies the preference once per profile activation and reports failed system changes.
    func apply(profile: DisplayProfile?) -> Bool {
        let next = Activation(profileID: profile?.id, autoHides: profile?.nativeMenuBarPreference?.desktopAutoHide)
        guard activation != next else { return true }
        activation = nil
        do {
            let saved = try loadOverride()
            let current = read()
            let original = saved?.owns(current) == true ? saved?.original ?? current : current
            let desired = if let enabled = next.autoHides, enabled != original.autoHides {
                original.overridingDesktop(enabled)
            } else {
                original
            }
            if current != desired {
                let pending = Override(version: 1, original: original, previous: current, applied: desired)
                try saveOverride(pending)
                guard set(desired, current) else { return false }
            }
            if desired == original {
                if saved != nil || current != desired { try FileManager.default.removeItem(at: overrideURL) }
            } else if current != desired || saved?.applied != desired || saved?.previous != nil || saved?.original != original {
                try saveOverride(Override(version: 1, original: original, previous: nil, applied: desired))
            }
            activation = next
            return true
        } catch {
            return false
        }
    }

    private func loadOverride() throws -> Override? {
        do {
            let override = try JSONDecoder().decode(Override.self, from: Data(contentsOf: overrideURL))
            guard override.version == 1 else { throw CocoaError(.fileReadUnknown) }
            return override
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func saveOverride(_ override: Override) throws {
        try JSONEncoder().encode(override).write(to: overrideURL, options: .atomic)
    }

    private static func setPreferences(_ desired: Preferences, previous: Preferences) -> Bool {
        typealias Connection = @convention(c) () -> Int32
        typealias SetAutoHide = @convention(c) (Int32, Bool) -> Int32
        // The live desktop change is private. Resolve it before writing any settings.
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)
        else { return false }
        defer { dlclose(library) }
        guard let connectionSymbol = dlsym(library, "SLSMainConnectionID"),
              let setterSymbol = dlsym(library, "SLSSetMenuBarAutohideEnabled")
                ?? dlsym(library, "CGSSetMenuBarAutohideEnabled") else { return false }
        let connection = unsafeBitCast(connectionSymbol, to: Connection.self)()
        let setAutoHide = unsafeBitCast(setterSymbol, to: SetAutoHide.self)
        guard connection != 0, readPreferences() == previous else { return false }

        let desktopKey = Self.desktopKey as CFString
        func write(_ values: Preferences) -> Bool {
            CFPreferencesSetValue(desktopKey, values.desktop.map { NSNumber(value: $0) }, kCFPreferencesAnyApplication,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesSetValue(optionKey, values.controlCenterOption.map { NSNumber(value: $0) }, controlCenter,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            let globalSynced = CFPreferencesSynchronize(kCFPreferencesAnyApplication,
                                                         kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            let controlCenterSynced = CFPreferencesSynchronize(controlCenter, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            return globalSynced && controlCenterSynced
        }
        guard write(desired), setAutoHide(connection, desired.autoHides) == 0 else {
            _ = write(previous)
            _ = setAutoHide(connection, previous.autoHides)
            return false
        }
        DistributedNotificationCenter.default().postNotificationName(hidingChanged, object: nil,
                                                                       userInfo: nil, deliverImmediately: true)
        return true
    }
}
