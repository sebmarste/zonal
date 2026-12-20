import AppKit
import ApplicationServices
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testAXDescriptionsNeverReachStoredMenuPreferences() throws {
        let mirror = NativeMenuMirror()
        let row = NativeMenuItemPreference(id: "example|calendar", isVisible: false, label: "Private event at 11")
        let saved = mirror.saveSettingsRows([row], keeping: [.init(id: "app|absent", label: "Old event")], profileID: "one")
        XCTAssertEqual(saved.map(\.id), [row.id, "app|absent"])
        XCTAssertTrue(saved.allSatisfy { $0.label == nil })
        let data = try JSONEncoder().encode(row)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["id", "isVisible"])
        XCTAssertEqual(try JSONDecoder().decode(NativeMenuItemPreference.self, from: data), saved.first)
    }

    func testMirrorPreviewsAreScopedToTheCurrentHost() {
        let display = CGRect(x: 0, y: 0, width: 800, height: 600)
        let item = NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(42), frame: .zero,
                                        target: nil, owner: 42, label: "Fixture")
        let mirror = NativeMenuMirror(items: [display: [item]])
        XCTAssertFalse(mirror.settingsItems().isEmpty)
        mirror.observe(display: display, profileID: "different", rows: [:], agentPID: 1, now: 0)
        XCTAssertTrue(mirror.items.isEmpty)
        XCTAssertTrue(mirror.settingsItems().isEmpty)
        mirror.observe(rows: [:], agentPID: nil, now: 0)
        XCTAssertNil(mirror.profileID)
    }

    func testNativeMenuMirrorUsesSavedOrderAndVisibility() throws {
        let slot = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let items = ["a", "b", "c", "d"].map {
            NativeMenuMirrorItem(id: UUID(), slot: slot, frame: .zero, target: nil, owner: nil, label: $0,
                                 preferenceID: $0, nativeIdentifier: $0)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zonal-menu-profile-\(UUID())")
        let store = PersistenceStore(supportDirectory: directory)
        store.bootstrap()
        defer { try? FileManager.default.removeItem(at: directory) }
        var original = ZonalConfiguration.default
        var other = original.profiles[0]
        other.id = "second-profile"
        original.profiles.append(other)
        var legacy = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        legacy["nativeMenuMirroringEnabled"] = true
        legacy["nativeMenuPaletteEnabled"] = true
        legacy["nativeMenuTabClicksEnabled"] = true
        legacy["nativeMenuPingHost"] = "unused.local"
        legacy["nativeMenuItemPreferences"] = [
            ["id": "c", "isVisible": true], ["id": "a", "isVisible": false], ["id": "b", "isVisible": true]
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        try legacyData.write(to: store.configURL)
        var configuration = store.loadConfiguration(forceReload: true)
        let adopted = try XCTUnwrap(configuration.profiles[0].tabAppearance?.nativeMenuItems)
        XCTAssertTrue(adopted.isEnabled)
        XCTAssertTrue(adopted.matchesNativeColors)
        XCTAssertEqual(configuration.profiles[1].tabAppearance?.nativeMenuItems, adopted)
        XCTAssertEqual(try Data(contentsOf: store.configURL), legacyData, "Loading should leave the file alone")
        configuration.profiles[1].tabAppearance?.nativeMenuItems = .init(preferences: [.init(id: "d")])
        XCTAssertTrue(store.saveConfiguration(configuration))
        let saved = store.loadConfiguration(forceReload: true)
        XCTAssertEqual(saved.profiles[0].tabAppearance?.nativeMenuItems, adopted)
        XCTAssertEqual(saved.profiles[1].tabAppearance?.nativeMenuItems, .init(preferences: [.init(id: "d")]))
        let stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: store.configURL)) as? [String: Any])
        XCTAssertFalse(stored.keys.contains { $0.hasPrefix("nativeMenu") })
        let preferences = adopted.preferences
        XCTAssertEqual(NativeMenuMirror.orderedItems(items, preferences: preferences).map(\.label), ["c", "b", "d"])
        var ambiguous = items[0]
        ambiguous.id = UUID()
        var unnamed = items[1]
        unnamed.nativeIdentifier = nil
        let hidden = [NativeMenuItemPreference(id: "a", isVisible: false), .init(id: "b", isVisible: false)]
        XCTAssertEqual(NativeMenuMirror.orderedItems([items[0], ambiguous, unnamed], preferences: hidden).count, 3)
    }

    func testSettingsListAndOrderCustomItemsWithoutAccessibilityIdentifiers() throws {
        let spotlight = NativeMenuMirrorItem.appleIdentifier(in: "MenuBarAgent|com.apple.menuextra.Spotlight")
        XCTAssertEqual(NativeMenuMirrorSettings.systemItemDetails(identifier: spotlight)?.title, "Spotlight")
        let unrelatedSearch = NativeMenuMirrorItem.appleIdentifier(in: "example.search|com.apple.menuextra.Spotlight")
        XCTAssertNil(NativeMenuMirrorSettings.systemItemDetails(identifier: unrelatedSearch))
        let ax = AXUIElementCreateApplication(getpid())
        let frame = CGRect(x: 0, y: 0, width: 80, height: 24)
        func app(_ name: String, bundle: String?) -> NativeMenuMirrorItem {
            NativeMenuMirrorItem(id: UUID(), slot: ax, frame: frame, target: nil, owner: nil, label: name,
                                 preferenceID: bundle ?? "MenuBarAgent", ownerBundleIdentifier: bundle)
        }
        let graph = app("PingGraph", bundle: "example.pinggraph")
        let unlock = app("FaceUnlock", bundle: "example.faceunlock")
        let anonymous = app("Custom", bundle: nil)
        let items = [graph, unlock, anonymous]
        let mirror = NativeMenuMirror(items: [frame: items])
        let rows = mirror.settingsRows(preferences: [], profileID: "one")
        XCTAssertEqual(rows.compactMap(\.label), ["PingGraph", "FaceUnlock", "Custom"])
        var savedRows = [rows[1], rows[2], rows[0]]
        savedRows[2].isVisible = false
        let saved = mirror.saveSettingsRows(savedRows, keeping: [], profileID: "one")
        XCTAssertEqual(saved.map(\.id), ["app|example.faceunlock", "app|example.pinggraph"])
        XCTAssertEqual(NativeMenuMirror.orderedItems(items, preferences: mirror.effectivePreferences(saved, profileID: "one")).map(\.label),
                       ["FaceUnlock", "Custom"])
        XCTAssertEqual(mirror.settingsRows(preferences: [], profileID: "two"), rows)
        let relaunched = app("PingGraph restarted", bundle: "example.pinggraph")
        XCTAssertTrue(NativeMenuMirror.orderedItems([relaunched], preferences: saved).isEmpty)

        let otherGraph = app("Second graph", bundle: "example.pinggraph")
        let keys = NativeMenuMirror.preferenceKeys(in: [graph, otherGraph])
        XCTAssertNotEqual(keys[graph.id], keys[otherGraph.id])
        XCTAssertTrue(keys.values.allSatisfy { $0.hasPrefix("session|") })
        let hiddenClock = NativeMenuItemPreference(id: "MenuBarAgent|com.apple.menuextra.clock", isVisible: false)
        XCTAssertTrue(NativeMenuMirrorItem.hidesFallback([hiddenClock]) { $0 == NativeMenuMirrorItem.clockIdentifier })
        let lookalike = NativeMenuItemPreference(id: "example|com.apple.menuextra.clock", isVisible: false)
        XCTAssertFalse(NativeMenuMirrorItem.hidesFallback([lookalike]) { $0 == NativeMenuMirrorItem.clockIdentifier })
    }

    func testNativeMenuSettingsMovesItemsBetweenBarAndBucket() throws {
        let rows: [NativeMenuItemPreference] = [
            .init(id: "clock"), .init(id: "graph"), .init(id: "battery"),
            .init(id: "face", isVisible: false)
        ]
        let shown = try XCTUnwrap(NativeMenuMirrorSettings.moving("face", to: .before("graph"), in: rows))
        XCTAssertEqual(shown.filter(\.isVisible).map(\.id), ["clock", "face", "graph", "battery"])
        let reordered = try XCTUnwrap(NativeMenuMirrorSettings.moving("battery", to: .after("clock"), in: shown))
        XCTAssertEqual(reordered.map(\.id), ["clock", "battery", "face", "graph"])
        let hidden = try XCTUnwrap(NativeMenuMirrorSettings.moving("face", to: .hidden, in: reordered))
        XCTAssertEqual(hidden.filter(\.isVisible).map(\.id), ["clock", "battery", "graph"])
        XCTAssertEqual(hidden.filter { !$0.isVisible }.map(\.id), ["face"])
        XCTAssertNil(NativeMenuMirrorSettings.moving("face", to: .after("face"), in: hidden))
        XCTAssertNil(NativeMenuMirrorSettings.moving("stale", to: .endOfBar, in: hidden))
        XCTAssertNil(NativeMenuMirrorSettings.moving("graph", to: .endOfBar, in: hidden))
        let restored = try XCTUnwrap(NativeMenuMirrorSettings.moving("face", to: .endOfBar, in: [rows[3]]))
        XCTAssertEqual(restored, [.init(id: "face")])
    }

    func testNativeMenuSettingsDragUsesNeighborCentersWithoutCountingTheDraggedItem() {
        let before = [(id: "clock", centerX: CGFloat(30)), (id: "graph", centerX: CGFloat(85)),
                      (id: "battery", centerX: CGFloat(135))]
        let target = NativeMenuMirrorSettings.insertionTarget(for: "graph", x: 140, among: before)
        XCTAssertEqual(target, .endOfBar)
        let after = [(id: "clock", centerX: CGFloat(30)), (id: "battery", centerX: CGFloat(74)),
                     (id: "graph", centerX: CGFloat(124))]
        XCTAssertEqual(NativeMenuMirrorSettings.insertionTarget(for: "graph", x: 140, among: after), target)
        XCTAssertEqual(NativeMenuMirrorSettings.insertionTarget(for: "hidden", x: 75, among: before), .before("graph"))
        XCTAssertEqual(NativeMenuMirrorSettings.insertionTarget(for: "only", x: 0, among: []), .endOfBar)
    }
}
