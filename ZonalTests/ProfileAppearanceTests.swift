import AppKit
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testNativeMenuBarAppliesOnlyOnProfileActivationAndRestoresSystemChoice() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = NativeMenuBar.Preferences(desktop: nil, controlCenterOption: nil, fullScreenVisible: true)
        var preferences = original
        var writes: [Bool] = []
        var succeeds = false
        let controller = NativeMenuBar(overrideURL: url, read: { preferences }, set: { desired, _ in
            guard succeeds else { return false }
            writes.append(desired.autoHides)
            preferences = desired
            return true
        })
        var ultrawide = try XCTUnwrap(ZonalConfiguration.default.profiles.first)
        XCTAssertNil(ultrawide.nativeMenuBarPreference)
        ultrawide.nativeMenuBarPreference = .autoHide
        var laptop = ultrawide
        laptop.id = "laptop"
        laptop.nativeMenuBarPreference = .alwaysShow
        let decoded = try JSONDecoder().decode(DisplayProfile.self, from: JSONEncoder().encode(laptop))
        XCTAssertEqual(decoded.nativeMenuBarPreference, .alwaysShow)
        XCTAssertEqual(NativeMenuBar.systemOption(desktopAutoHide: true, fullScreenVisible: false), 0)
        XCTAssertEqual(NativeMenuBar.systemOption(desktopAutoHide: true, fullScreenVisible: true), 1)
        XCTAssertEqual(NativeMenuBar.systemOption(desktopAutoHide: false, fullScreenVisible: false), 2)
        XCTAssertEqual(NativeMenuBar.systemOption(desktopAutoHide: false, fullScreenVisible: true), 3)

        XCTAssertFalse(controller.apply(profile: ultrawide))
        succeeds = true
        XCTAssertTrue(controller.apply(profile: ultrawide))
        XCTAssertTrue(controller.apply(profile: ultrawide))
        XCTAssertTrue(controller.apply(profile: laptop))
        XCTAssertTrue(controller.apply(profile: ultrawide))
        XCTAssertTrue(controller.apply(profile: nil))
        XCTAssertEqual(writes, [true, false, true, false])
        XCTAssertEqual(preferences, original)

        XCTAssertTrue(controller.apply(profile: ultrawide))
        preferences = original.overridingDesktop(false)
        XCTAssertTrue(controller.apply(profile: nil))
        XCTAssertEqual(writes, [true, false, true, false, true], "Honor a manual change made while overridden")
        XCTAssertEqual(preferences, original.overridingDesktop(false))
    }

    func testNativeMenuBarRecoversAfterRestartAndInterruptedPreferenceWrites() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = NativeMenuBar.Preferences(desktop: nil, controlCenterOption: nil, fullScreenVisible: false)
        var preferences = original
        var interrupted = false
        func makeController() -> NativeMenuBar {
            NativeMenuBar(overrideURL: url, read: { preferences }, set: { desired, _ in
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Record ownership before changing macOS")
                if interrupted {
                    preferences.desktop = desired.desktop
                    return false
                }
                preferences = desired
                return true
            })
        }
        var profile = try XCTUnwrap(ZonalConfiguration.default.profiles.first)
        profile.nativeMenuBarPreference = .autoHide
        XCTAssertTrue(makeController().apply(profile: profile))
        XCTAssertEqual(preferences, original.overridingDesktop(true))
        let relaunched = makeController()
        XCTAssertTrue(relaunched.apply(profile: profile))
        XCTAssertTrue(relaunched.apply(profile: nil))
        XCTAssertEqual(preferences, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        interrupted = true
        XCTAssertFalse(makeController().apply(profile: profile))
        XCTAssertEqual(preferences.desktop, true)
        XCTAssertNil(preferences.controlCenterOption)
        interrupted = false
        XCTAssertTrue(makeController().apply(profile: nil))
        XCTAssertEqual(preferences, original)

        XCTAssertTrue(makeController().apply(profile: profile))
        let manual = NativeMenuBar.Preferences(desktop: true, controlCenterOption: 1, fullScreenVisible: true)
        preferences = manual
        XCTAssertTrue(makeController().apply(profile: nil))
        XCTAssertEqual(preferences, manual)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let invalid = Data("invalid".utf8)
        try invalid.write(to: url)
        XCTAssertFalse(makeController().apply(profile: profile))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
        XCTAssertEqual(preferences, manual)
    }

    func testProfileSwitchRestoresSpacingTabsAndClockWithoutChangingOtherProfile() throws {
        let (store, service, tracker, manager, _, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        let baseline = config.profiles[0]
        var alternate = baseline
        alternate.id = "alternate"
        alternate.zoneSpacing = 6
        alternate.tabAppearance = .init(edge: .left, showsNames: false, overlappingTabs: .allWindows, showsClock: true)
        config.profiles.append(alternate)
        for id in [alternate.id, baseline.id, alternate.id] {
            config.activeProfileID = id
            XCTAssertTrue(store.saveConfiguration(config))
            manager.reloadProfiles(); service.reconcile()
            let current = manager.selectedProfile(for: manager.currentSnapshot())
            let appearance = config.tabAppearance(for: current)
            let bounds = LayoutEngine().zoneFrame(for: current.zones[0], in: manager.currentSnapshot().displays[0].placementFrame, spacing: current.zoneSpacing)
            let expected = ZoneTabLayout(zoneFrame: bounds, edge: appearance.edge, style: current.zones[0].tabStyle).windowFrame
            let tabs = try XCTUnwrap(service.tabSnapshots().first)
            XCTAssertEqual(tabs.edge, appearance.edge)
            XCTAssertEqual(tabs.showsNames, appearance.showsNames)
            XCTAssertEqual(tabs.showsClock, appearance.showsClock)
            XCTAssertEqual(tabs.layout.windowFrame, expected)
            XCTAssertEqual(service.targetFrame(for: assignments[0], profile: current, snapshot: manager.currentSnapshot())?.frame, expected)
        }
        XCTAssertEqual(store.loadConfiguration().profiles[0], baseline)
    }

    func testRedundantFittedFrameNotificationPreservesSpacingIntentButRealResizeIsCustom() throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let profile = manager.selectedProfile(for: manager.currentSnapshot())
        let target = try XCTUnwrap(service.targetFrame(for: assignments[0], profile: profile, snapshot: manager.currentSnapshot()))
        XCTAssertEqual(service.recordCustomFrame(for: windows[0], frame: target.frame), .saved)
        let fitted = try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[0].id })
        XCTAssertTrue(fitted.fitsZone(in: profile.id))
        let custom = target.frame.insetBy(dx: 100, dy: 100)
        XCTAssertEqual(service.recordCustomFrame(for: windows[0], frame: custom), .saved)
        XCTAssertFalse(try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[0].id }).fitsZone(in: profile.id))
    }

    func testDelayedFrameCaptureCannotWriteOldGeometryIntoNewProfile() async throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        tracker.onWindowFrameChanged?(windows[0])
        var config = store.loadConfiguration()
        var alternate = config.profiles[0]
        alternate.id = "alternate"
        alternate.zoneSpacing = 16
        config.profiles.append(alternate)
        config.activeProfileID = alternate.id
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles(); service.reconcile()
        try await Task.sleep(for: .milliseconds(650))
        let saved = try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[0].id })
        XCTAssertNil(saved.placementsByProfileID[alternate.id])
        XCTAssertTrue(saved.fitsZone(in: alternate.id))
    }

    func testProfileAppearanceFallsBackToExistingGlobalSettings() throws {
        var configuration = ZonalConfiguration.default
        configuration.tabEdge = .bottom
        configuration.tabShowsNames = false
        configuration.behavior.showMainStackClock = true
        let profile = configuration.profiles[0]
        let saved = try JSONDecoder().decode(ZonalConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertNil(saved.profiles[0].tabAppearance)
        XCTAssertEqual(saved.tabAppearance(for: profile), .init(edge: .bottom, showsNames: false, overlappingTabs: .zoneShortcuts, showsClock: true))
        var customized = profile
        customized.tabAppearance = .init(edge: .right, showsNames: true, overlappingTabs: .currentZoneOnly, showsClock: false)
        XCTAssertEqual(configuration.tabAppearance(for: customized), customized.tabAppearance)
        XCTAssertTrue(ConfigurationRuntimePolicy().requiresWorkspaceReconciliation(previous: configuration, current: {
            var updated = configuration; updated.profiles[0] = customized; return updated
        }()))
        // Appearance-only changes do not alter zone geometry; the container compares effective tab edges.
        XCTAssertTrue(ZoneReflowPolicy.changedZones(from: profile, to: customized).isEmpty)
    }

    func testSpacingUsesSameBoundsForWindowTargetsAndTabSurfaces() throws {
        let (store, service, tracker, manager, _, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let snapshot = manager.currentSnapshot()
        let display = snapshot.displays[0].placementFrame
        for presentation in ZoneWindowPresentation.allCases {
            var config = store.loadConfiguration()
            config.profiles[0].zoneSpacing = 16
            config.profiles[0].zones[0].windowPresentation = presentation
            XCTAssertTrue(store.saveConfiguration(config))
            manager.reloadProfiles()
            service.reconcile()
            let profile = config.profiles[0]
            let zone = profile.zones[0]
            let bounds = LayoutEngine().zoneFrame(for: zone, in: display, spacing: 16)
            let expected = presentation == .tabs
                ? ZoneTabLayout(zoneFrame: bounds, edge: config.tabEdge, style: zone.tabStyle, borderWidth: config.profiles[0].appearance(for: zone).tabBorderWidth).windowFrame
                : bounds
            XCTAssertEqual(service.targetFrame(for: assignments[0], profile: profile, snapshot: snapshot)?.frame, expected)
            if presentation == .tabs {
                XCTAssertEqual(service.tabSnapshots().first?.layout.windowFrame, expected)
            }
        }
    }

    func testProfileZoneDefaultsPreserveExistingMixedLayoutsAndDriveReflow() throws {
        let legacy = DisplayProfile(id: "uw", name: "UW", mainZoneID: .main, zones: [
            Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs,
                 peekWidth: 48, peekDirection: .left, tabBorderWidth: 4),
            Zone(id: .left, name: "Left", frame: NormalizedFrame(x: 0, y: 0, width: 0.5, height: 1),
                 windowPresentation: .tabs, peekWidth: 48, peekDirection: .left, tabBorderWidth: 4),
            Zone(id: .right, name: "Right", frame: NormalizedFrame(x: 0.5, y: 0, width: 0.5, height: 1),
                 windowPresentation: .peekStack, peekWidth: 64, peekDirection: .right, tabBorderWidth: 8)
        ])
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(legacy)) as? [String: Any])
        stored.removeValue(forKey: "zoneAppearance")
        let profile = try decoder.decode(DisplayProfile.self, from: JSONSerialization.data(withJSONObject: stored))
        XCTAssertEqual(profile.zoneAppearance, ProfileZoneAppearance(presentation: .tabFrame, tabBorderWidth: 4))
        XCTAssertNil(profile.zones[0].windowPresentation)
        XCTAssertNil(profile.zones[1].tabBorderWidth)
        XCTAssertEqual(profile.zones.map { profile.appearance(for: $0) }, legacy.zones.map { legacy.appearance(for: $0) })
        XCTAssertEqual(try decoder.decode(DisplayProfile.self, from: encoder.encode(profile)), profile)
        XCTAssertEqual(ZoneTabGroupPolicy.owner(for: profile.zones[0], profile: profile)?.id, .main)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(profile)) as? [String: Any])
        let savedZones = try XCTUnwrap(saved["zones"] as? [[String: Any]])
        XCTAssertEqual(savedZones[0]["windowPresentation"] as? String, ZoneWindowPresentation.tabs.rawValue)
        XCTAssertEqual(savedZones[0]["tabBorderWidth"] as? Double, 4)
        saved.removeValue(forKey: "zoneAppearance")
        saved["zones"] = savedZones.map { $0.filter { $0.key != "inheritedAppearance" } }
        XCTAssertEqual(try decoder.decode(DisplayProfile.self, from: JSONSerialization.data(withJSONObject: saved)), profile)

        var updated = profile
        updated.zoneAppearance.presentation = .tabShelf
        updated.zoneAppearance.tabBorderWidth = 12
        XCTAssertEqual(ZoneReflowPolicy.changedZones(from: profile, to: updated), [.main, .left])
        XCTAssertEqual(updated.appearance(for: updated.zones[0]).presentation, .tabShelf)
        XCTAssertEqual(updated.appearance(for: updated.zones[2]).presentation, .peekStack)
        XCTAssertEqual(updated.appearance(for: updated.zones[2]).tabBorderWidth, 8)
        updated.zones[2].tabBorderWidth = nil
        XCTAssertEqual(updated.appearance(for: updated.zones[2]).tabBorderWidth, 12)
    }

    func testBorderDefaultsClampingAndPersistence() throws {
        var zone = Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs)
        XCTAssertEqual(zone.tabStyle, .frame)
        XCTAssertEqual(ProfileZoneAppearance().tabBorderWidth, 7)
        XCTAssertNil(zone.tabBorderWidth)
        XCTAssertEqual(ZoneTabStyle.allCases, [.shelf, .frame])
        for width in [0.0, 7, 24] {
            zone.tabBorderWidth = width
            XCTAssertEqual(try JSONDecoder().decode(Zone.self, from: JSONEncoder().encode(zone)), zone)
        }
        for (requested, expected) in [(-1.0, 0.0), (100, 24)] {
            zone.tabBorderWidth = requested
            XCTAssertEqual(try JSONDecoder().decode(Zone.self, from: JSONEncoder().encode(zone)).tabBorderWidth, expected)
        }
    }

    func testBorderChangeReflowsSharedMembersAndChangesBothDimensions() throws {
        var config = ZonalConfiguration.default
        config.profiles[0].zones = [Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs),
                                   Zone(id: .left, name: "Left", frame: .full)]
        let previous = config.profiles[0]
        config.profiles[0].zones[0].tabBorderWidth = 8
        XCTAssertEqual(ZoneReflowPolicy.changedZones(from: previous, to: config.profiles[0]), [.main, .left])
        XCTAssertTrue(ConfigurationRuntimePolicy().requiresWorkspaceReconciliation(previous: {
            var old = config; old.profiles[0] = previous; return old
        }(), current: config))
        for edge in ZoneTabEdge.allCases {
            let zone = CGRect(x: 100, y: 100, width: 1000, height: 800)
            let before = ZoneTabLayout(zoneFrame: zone, edge: edge, borderWidth: 7).windowFrame
            let after = ZoneTabLayout(zoneFrame: zone, edge: edge, borderWidth: 8).windowFrame
            XCTAssertEqual(after.width, before.width - (edge.isVertical ? 3 : 2))
            XCTAssertEqual(after.height, before.height - (edge.isVertical ? 2 : 3))
            XCTAssertTrue(WindowPlacementGeometry().needsResize(from: before.size, to: after.size))
            XCTAssertFalse(PlacementNoOpPolicy.shouldSkip(actual: before, target: after))
        }
        config.profiles.append(DisplayProfile(id: "new", name: "New", mainZoneID: .left,
            zones: [Zone(id: .left, name: "Left", frame: .full)]))
        XCTAssertEqual(ConfigurationEditor().sanitized(config).profiles.last?.zones.first { $0.id == .main }?.tabBorderWidth, 8)
    }

    func testAppearanceSwitchUsesSameGeometryForProjectionAndRestoreWithoutChangingCustomWindows() throws {
        let (store, service, tracker, manager, _, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let display = manager.currentSnapshot()
        for style in ZoneTabStyle.allCases {
            for edge in ZoneTabEdge.allCases {
                for border in [0.0, 7, 24] {
                    var config = store.loadConfiguration()
                    config.profiles[0].zones[0].tabStyle = style
                    config.tabEdge = edge
                    config.profiles[0].zones[0].tabBorderWidth = border
                    XCTAssertTrue(store.saveConfiguration(config))
                    manager.reloadProfiles()
                    service.reconcile()
                    let projection = try XCTUnwrap(service.tabSnapshots().first)
                    XCTAssertEqual(projection.layout.style, style)
                    let target = try XCTUnwrap(service.targetFrame(for: assignments[0], profile: config.profiles[0], snapshot: display))
                    XCTAssertEqual(target.frame, projection.layout.windowFrame)
                    XCTAssertEqual(projection.layout.borderWidth, border)
                    XCTAssertEqual(service.targetFrame(for: assignments[2], profile: config.profiles[0], snapshot: display)?.frame,
                                   display.displays[0].placementFrame)
                }
            }
        }
    }

    func testTabPresentationRoundTrip() throws {
        var profile = DefaultProfiles.main
        profile.zones = [Zone(id: .left, name: "Notes", frame: .full, windowPresentation: .tabs),
                         Zone(id: .main, name: "Work", frame: .full, windowPresentation: .peekStack),
                         Zone(id: .right, name: "Reference", frame: .full, windowPresentation: .tabs)]
        var configuration = ZonalConfiguration.default
        configuration.profiles = [profile]
        configuration.behavior.outlinePulseMode = .off
        let data = try JSONEncoder().encode(configuration)
        XCTAssertEqual(try JSONDecoder().decode(ZonalConfiguration.self, from: data), configuration)
        let newProfile = DisplayProfile(id: "new", name: "New", mainZoneID: .main, zones: [profile.zones[1]])
        configuration.profiles.append(newProfile)
        let sanitized = ConfigurationEditor().sanitized(configuration)
    }

    func testOutlinePulseModesRoundTrip() throws {
        for mode in OutlinePulseMode.allCases {
            var behavior = WindowBehaviorSettings()
            behavior.outlinePulseMode = mode
            let data = try JSONEncoder().encode(behavior)
            XCTAssertEqual(try JSONDecoder().decode(WindowBehaviorSettings.self, from: data), behavior)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(object["animateSwitcherFocus"])
        }

    }
}
