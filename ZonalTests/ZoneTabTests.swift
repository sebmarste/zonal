import AppKit
import ApplicationServices
import SwiftUI
import Synchronization
import XCTest
@testable import Zonal

@MainActor
final class ZoneTabTests: XCTestCase {
    final class Inventory {
        var windows: [ManagedWindow] = []
        var focusedWindow: ManagedWindow?
    }

    func fixture(inventory: Inventory = Inventory(), reportsFocus: Bool = false) throws -> (PersistenceStore, WorkspaceStateService, WindowTracker, ProfileManager, [ManagedWindow], [WindowAssignment]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zonal-tabs-\(UUID())")
        let store = PersistenceStore(supportDirectory: directory)
        store.bootstrap()
        let snapshot = DisplaySnapshot(displays: [.init(id: 99,
            frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: 0, y: 24, width: 1600, height: 976), scale: 1)])
        let manager = ProfileManager(store: store, displayProvider: FixedDisplayProvider(snapshot: snapshot))
        var config = store.loadConfiguration()
        config.profiles[0].zones = [Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs)]
        config.profiles[0].setupBindings = [manager.setupBinding(for: snapshot)]
        store.saveConfiguration(config)
        let windows = (1...4).map { index -> ManagedWindow in
            var window = managedWindow(cgWindowID: UInt32(index), observedOrder: index)
            window.element = AXUIElementCreateApplication(pid_t(100 + index))
            window.observedFrame = CGRect(x: 0, y: 56, width: 1600, height: 944)
            return window
        }
        var assignments = windows.map { WindowAssignment(id: UUID(), identity: $0.identity, zoneID: .main, updatedAt: Date()) }
        let profileID = config.profiles[0].id
        assignments[2].placementsByProfileID[profileID] = .custom(zoneID: .main, displayRoleID: .workspace,
            normalizedDisplayFrame: .full)
        assignments[3].managementMode = .ignored
        store.saveAssignments(assignments)
        inventory.windows = windows
        let registry = WindowRegistry(inventoryProvider: { complete in
            complete(inventory.windows, reportsFocus ? inventory.focusedWindow?.element : nil)
        })
        let tracker = WindowTracker(registry: registry, focusedWindowProvider: { inventory.focusedWindow })
        let service = WorkspaceStateService(profileManager: manager, layoutEngine: LayoutEngine(),
            windowRegistry: registry, windowTracker: tracker,
            windowController: WindowController(frameProvider: { $0.observedFrame }), store: store)
        service.start()
        return (store, service, tracker, manager, windows, assignments)
    }

    func testMovingBackgroundTabFitsDestinationAndPreservesSourceActiveWindow() throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.profiles[0].zones.append(Zone(id: .left, name: "Left", frame: .full, windowPresentation: .tabs))
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        service.reconcile()
        XCTAssertEqual(service.assignWindow(windows[1], to: .left, clearCustomFrame: true), .saved)
        let active = assignments[0].id, moving = assignments[2].id, destination = assignments[1].id
        XCTAssertTrue(store.saveZoneStackState(ZoneStackState(globalRecency: [active, moving],
            activeAssignmentByZone: [.main: active, .left: destination],
            assignmentRecencyByZone: [.main: [active, moving], .left: [destination]])))
        XCTAssertEqual(service.assignWindow(windows[2], to: .left, clearCustomFrame: true), .saved)
        let history = store.loadZoneStackState()
        XCTAssertEqual(history.activeAssignmentByZone[.main], active)
        XCTAssertEqual(history.assignmentRecencyByZone[.main], [active])
        XCTAssertEqual(history.activeAssignmentByZone[.left], moving)
        XCTAssertEqual(history.assignmentRecencyByZone[.left], [moving, destination])
        let moved = try XCTUnwrap(store.loadAssignments().first { $0.id == moving })
        XCTAssertEqual(moved.zoneID, .left)
        XCTAssertTrue(moved.fitsZone(in: config.profiles[0].id))
    }

    func testTabMovePreservesCustomSizeAndMapsAnchorsBetweenUsableZoneFrames() throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.profiles[0].zones.append(Zone(id: .left, name: "Left",
            frame: NormalizedFrame(x: 0, y: 0, width: 0.25, height: 1), windowPresentation: .tabs))
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        service.reconcile()
        let context = service.currentProfileContext()
        let display = context.snapshot.displays[0].placementFrame
        let source = ZoneTabLayout(zoneFrame: display, edge: store.loadConfiguration().tabEdge).windowFrame
        let destination = ZoneTabLayout(zoneFrame: config.profiles[0].zones[1].frame.rect(in: display), edge: store.loadConfiguration().tabEdge).windowFrame
        for anchor in [CGPoint(x: 0.5, y: 1), CGPoint(x: 0.25, y: 0.25), CGPoint(x: 1, y: 0)] {
            store.saveAssignments(assignments)
            let size = CGSize(width: 300, height: 250)
            let current = CGRect(x: source.minX + anchor.x * (source.width - size.width),
                                 y: source.minY + anchor.y * (source.height - size.height),
                                 width: size.width, height: size.height)
            guard case .fit(.left) = service.tabMoveChange(for: assignments[0], currentFrame: current,
                to: .left, context: context) else { return XCTFail("Fitted tabs must continue fitting") }
            guard case .move(let zone, let target) = service.tabMoveChange(for: assignments[2], currentFrame: current,
                to: .left, context: context) else { return XCTFail("Custom tabs must remain custom") }
            XCTAssertEqual(zone, .left)
            XCTAssertEqual(target.minX, (destination.minX + anchor.x * (destination.width - size.width)).rounded())
            XCTAssertEqual(target.minY, (destination.minY + anchor.y * (destination.height - size.height)).rounded())
            XCTAssertEqual(target.size, current.size)
            XCTAssertTrue(store.saveZoneStackState(ZoneStackState(activeAssignmentByZone: [.main: assignments[0].id],
                assignmentRecencyByZone: [.main: [assignments[0].id, assignments[2].id]])))
            XCTAssertEqual(service.assignCustomFrame(windows[2], to: zone, frame: target), .saved)
            let moved = try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[2].id })
            XCTAssertFalse(moved.fitsZone(in: context.profile.id))
            XCTAssertEqual(service.targetFrame(for: moved, profile: context.profile, snapshot: context.snapshot)?.frame, target)
            XCTAssertEqual(store.loadZoneStackState().activeAssignmentByZone[.main], assignments[0].id)
            XCTAssertEqual(store.loadZoneStackState().activeAssignmentByZone[.left], assignments[2].id)
        }
    }

    func testFitRemembersCustomPlacementAcrossReloadAndMoveToAnotherZone() throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.profiles[0].zones.append(Zone(id: .left, name: "Left",
            frame: NormalizedFrame(x: 0, y: 0, width: 0.5, height: 1), windowPresentation: .tabs))
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        service.reconcile()
        let context = service.currentProfileContext()
        let profileID = context.profile.id
        let fitted = try XCTUnwrap(service.targetFrame(for: assignments[0], profile: context.profile, snapshot: context.snapshot)).frame
        let custom = CGRect(x: (fitted.midX - 250).rounded(), y: fitted.maxY - 300, width: 500, height: 300)
        XCTAssertEqual(service.assignCustomFrame(windows[2], to: .main, frame: custom), .saved)
        func current() throws -> WindowAssignment {
            try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[2].id })
        }
        let saved = try XCTUnwrap(current().savedCustomPlacementsByProfileID[profileID])
        XCTAssertEqual(saved.relativePosition.x, 0.5, accuracy: 0.002)
        XCTAssertEqual(saved.relativePosition.y, 1)
        XCTAssertEqual(saved.size, custom.size)
        XCTAssertEqual(service.assignWindow(windows[2], to: .main, clearCustomFrame: true), .saved)
        XCTAssertTrue(try current().fitsZone(in: profileID))
        XCTAssertEqual(service.assignWindow(windows[2], to: .main, clearCustomFrame: true, customFrameBeforeFit: fitted), .saved)
        XCTAssertEqual(try current().savedCustomPlacementsByProfileID[profileID], saved, "Fitted geometry must not overwrite custom memory")
        XCTAssertEqual(service.tabSnapshots().first?.sizeActions[assignments[2].id], .restoreCustom)
        XCTAssertNil(service.tabSnapshots().first?.sizeActions[assignments[0].id])
        XCTAssertTrue(store.flushPendingWorkspaceWrite())
        let reloaded = try XCTUnwrap(PersistenceStore(supportDirectory: store.supportDirectory).loadAssignments().first { $0.id == assignments[2].id })
        XCTAssertEqual(reloaded.savedCustomPlacementsByProfileID[profileID], saved)
        XCTAssertEqual(service.assignWindow(windows[2], to: .left, clearCustomFrame: true), .saved)
        XCTAssertEqual(try current().savedCustomPlacementsByProfileID[profileID], saved)
        guard case .move(.left, let restored) = service.restoreCustomChange(for: try current(), context: context)
            else { return XCTFail("Custom placement must remain available after fitting and moving") }
        var fittedDestination = assignments[0]
        fittedDestination.zoneID = .left
        fittedDestination.placementsByProfileID[profileID] = .zoneFit(zoneID: .left)
        let target = try XCTUnwrap(service.targetFrame(for: fittedDestination, profile: context.profile, snapshot: context.snapshot)).frame
        XCTAssertEqual(restored.midX, target.midX, accuracy: 1)
        XCTAssertEqual(restored.maxY, target.maxY)
        XCTAssertEqual(restored.size, custom.size)
        XCTAssertEqual(service.assignCustomFrame(windows[2], to: .left, frame: restored), .saved)
        XCTAssertFalse(try current().fitsZone(in: profileID))
        XCTAssertEqual(service.tabSnapshots().first(where: { $0.zoneID == .left })?.sizeActions[assignments[2].id], .fit)
        // Existing workspace files without the optional memory still decode.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reloaded)) as? [String: Any])
        json.removeValue(forKey: "savedCustomPlacementsByProfileID")
        XCTAssertThrowsError(try JSONDecoder().decode(WindowAssignment.self, from: JSONSerialization.data(withJSONObject: json)))
        store.removePlacementState(forProfileID: profileID)
        XCTAssertNil(try current().savedCustomPlacementsByProfileID[profileID])
    }

    func testCustomGeometryKeepsSizeAndClampsOnlyPositionToDisplay() {
        let source = CGRect(x: 100, y: 100, width: 400, height: 400)
        let custom = CGRect(x: 50, y: 300, width: 600, height: 200)
        let relative = ZoneCustomPlacementGeometry.capture(custom, in: source)
        XCTAssertEqual(relative.size, custom.size)
        XCTAssertEqual(relative.relativePosition, CGPoint(x: 0.25, y: 1))
        let destination = CGRect(x: -1000, y: 100, width: 200, height: 400)
        let display = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        let target = ZoneCustomPlacementGeometry.frame(relative, in: destination, display: display)
        XCTAssertEqual(target, CGRect(x: -1000, y: 300, width: 600, height: 200))
        let bottomHalf = CGRect(x: 100, y: 300, width: 400, height: 200)
        let larger = CGRect(x: 600, y: 100, width: 900, height: 600)
        let moved = ZoneCustomPlacementGeometry.frame(ZoneCustomPlacementGeometry.capture(bottomHalf, in: source),
            in: larger, display: CGRect(x: 0, y: 0, width: 2000, height: 1000))
        XCTAssertEqual(moved.size, bottomHalf.size)
        XCTAssertEqual(moved.midX, larger.midX)
        XCTAssertEqual(moved.maxY, larger.maxY)
        let oversized = SavedCustomPlacement(size: CGSize(width: 1200, height: 900), relativePosition: CGPoint(x: 1, y: 1))
        XCTAssertEqual(ZoneCustomPlacementGeometry.frame(oversized, in: destination, display: display).size, oversized.size)
    }

    func testCombinedPresentationChoicesPreserveZoneOptions() throws {
        for style in ZoneTabStyle.allCases {
            let original = Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs,
                                peekWidth: 80, peekDirection: .right,
                                tabStyle: style, tabBorderWidth: 12)
            for option in ZonePresentationOption.allCases {
                var zone = original
                option.apply(to: &zone)
                XCTAssertEqual(ZonePresentationOption(zone: zone), option)
                XCTAssertEqual(zone.peekWidth, original.peekWidth)
                XCTAssertEqual(zone.peekDirection, original.peekDirection)
                XCTAssertEqual(zone.tabBorderWidth, original.tabBorderWidth)
                if option == .overlap || option == .peekStack { XCTAssertEqual(zone.tabStyle, style) }
                XCTAssertEqual(try JSONDecoder().decode(Zone.self, from: JSONEncoder().encode(zone)), zone)
            }
        }
    }

    func testTabAppearanceRoundTripsAndSharedOwnerReflowsAllMembers() throws {
        for style in ZoneTabStyle.allCases {
            let zone = Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs,
                            tabStyle: style)
            XCTAssertEqual(try JSONDecoder().decode(Zone.self, from: JSONEncoder().encode(zone)), zone)
            var config = ZonalConfiguration.default
            config.profiles[0].zones = [zone, Zone(id: .left, name: "Left", frame: .full)]
            let before = config.profiles[0]
            config.profiles[0].zones[0].tabStyle = style == .frame ? .shelf : .frame
            XCTAssertEqual(ZoneReflowPolicy.changedZones(from: before, to: config.profiles[0]), [.main, .left])
            config.profiles[0] = before
            config.profiles.append(DisplayProfile(id: "new", name: "New", mainZoneID: .left,
                zones: [Zone(id: .left, name: "Left", frame: .full)]))
            XCTAssertEqual(ConfigurationEditor().sanitized(config).profiles.last?.zones.first { $0.id == .main }?.tabStyle, style)
        }
    }

    func testLayoutEditDiscardsPendingManualFrameCapture() async throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var window = windows[0]
        window.observedFrame = CGRect(x: 90, y: 100, width: 800, height: 600)
        tracker.onWindowFrameChanged?(window)
        var config = store.loadConfiguration()
        config.profiles[0].zoneSpacing = 16
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        try await Task.sleep(for: .milliseconds(650))
        let saved = try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[0].id })
        XCTAssertTrue(saved.fitsZone(in: config.profiles[0].id))
    }

    func testTabActionDeclinesUnavailableWindowsAndRecoveryWithoutSaving() throws {
        let inventory = Inventory()
        let (store, service, tracker, manager, _, assignments) = try fixture(inventory: inventory)
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let engine = RestoreEngine(profileManager: manager, windowRegistry: WindowRegistry(),
            windowTracker: tracker, windowController: WindowController(frameProvider: { $0.observedFrame }),
            workspaceState: service, store: store)
        let bytes = try Data(contentsOf: store.workspaceURL)
        XCTAssertFalse(engine.isTabPresentationSuspended)
        XCTAssertNotNil(service.currentProfileContext().assignments.first { $0.id == assignments[0].id })
        inventory.windows[0].isMinimized = true
        tracker.reconcile()
        XCTAssertFalse(engine.performTabAction(assignmentID: assignments[0].id, action: .fit))
        inventory.windows[0].isMinimized = false
        inventory.windows[0].isFullScreen = true
        tracker.reconcile()
        XCTAssertFalse(engine.performTabAction(assignmentID: assignments[0].id, action: .fit))
        inventory.windows[0].isFullScreen = false
        tracker.reconcile()
        XCTAssertTrue(service.beginSessionRecovery())
        XCTAssertFalse(engine.performTabAction(assignmentID: assignments[0].id, action: .fit))
        XCTAssertFalse(engine.performTabAction(assignmentID: UUID(), action: .fit))
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), bytes)
    }

    func testCosmeticProfileEditDoesNotDiscardPendingManualFrameCapture() async throws {
        let (store, service, tracker, manager, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var window = windows[0]
        window.observedFrame = CGRect(x: 90, y: 100, width: 800, height: 600)
        tracker.onWindowFrameChanged?(window)
        var config = store.loadConfiguration()
        config.profiles[0].name = "Renamed while dragging"
        var appearance = config.tabAppearance(for: config.profiles[0]); appearance.showsClock.toggle()
        config.profiles[0].tabAppearance = appearance
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        try await Task.sleep(for: .milliseconds(650))
        let saved = try XCTUnwrap(store.loadAssignments().first { $0.id == assignments[0].id })
        XCTAssertFalse(saved.fitsZone(in: config.profiles[0].id))
    }
}
