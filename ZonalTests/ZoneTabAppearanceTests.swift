import AppKit
import SwiftUI
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testOutlinePulseStartsAtBasePeaksOnceAndCancelsWithoutChangingGeometry() async throws {
        let view = ActiveWindowOutlineView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        let bounds = view.bounds
        view.startPulse()
        XCTAssertEqual(view.pulseStrength, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThan(view.pulseStrength, 0)
        XCTAssertLessThan(view.pulseStrength, 1)
        view.stopPulse()
        XCTAssertEqual(view.pulseStrength, 0)
        XCTAssertEqual(view.bounds, bounds)
        view.startPulse()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(view.pulseStrength, 0)
        XCTAssertEqual(view.pulseCount, 2)
    }

    func testConfirmationPulseHasOneFastPeakAndSteadyEndpoints() {
        let duration = OutlineConfirmationPulse.duration
        XCTAssertLessThanOrEqual(duration, 0.18)
        XCTAssertEqual(OutlineConfirmationPulse.strength(at: 0), 0)
        XCTAssertEqual(OutlineConfirmationPulse.strength(at: duration / 2), 1, accuracy: 0.001)
        XCTAssertEqual(OutlineConfirmationPulse.strength(at: duration), 0)
        XCTAssertEqual(OutlineConfirmationPulse.strength(at: duration * 2), 0)
        let strengths = (0...20).map { OutlineConfirmationPulse.strength(at: Double($0) * duration / 20) }
        for i in 1...10 { XCTAssertGreaterThan(strengths[i], strengths[i - 1]) }
        for i in 11...20 { XCTAssertLessThan(strengths[i], strengths[i - 1]) }
        let view = ActiveWindowOutlineView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        view.strokeColor = .systemPurple
        view.strokeWidth = 5
        view.startPulse()
        defer { view.stopPulse() }
        XCTAssertEqual(view.strokeColor, .systemPurple)
        XCTAssertEqual(view.strokeWidth, 5)
        XCTAssertEqual(view.alphaValue, 1)
    }

    func testOutlineSettingsProjectToTabsAndSwitcherWithoutChangingWorkspace() throws {
        let (store, service, tracker, _, _, _) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.activeWindowOutlineColor = .purple
        config.activeWindowOutlineWidth = 6
        config.showActiveWindowOutline = false
        store.saveConfiguration(config)
        let bytes = try Data(contentsOf: store.workspaceURL)
        let tabs = try XCTUnwrap(service.tabSnapshots().first)
        let switcher = service.switcherSnapshot(mode: .byZone)
        XCTAssertEqual(tabs.outlineStyle, switcher.outlineStyle)
        XCTAssertEqual(tabs.outlineStyle.color, .purple)
        XCTAssertEqual(switcher.outlineStyle.width, 6)
        XCTAssertEqual(tabs.outlineStyle.zoneWidth, 2)
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), bytes)
        config.activeWindowOutlineWidth = 1
        XCTAssertEqual(WindowOutlineStyle(configuration: config).zoneWidth, 1)
    }

    func testPulseRequiresConfirmedExactTargetAndRespectsSettingsAndReduceMotion() async throws {
        let store = PersistenceStore(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("zonal-pulse-\(UUID())"))
        store.bootstrap()
        defer { try? FileManager.default.removeItem(at: store.supportDirectory) }
        let window = managedWindow(cgWindowID: 1, observedOrder: 0)
        let key = OutlineWindowKey(pid: 42, number: 1)
        let controller = ActiveWindowOutlineController(store: store, radiusQuery: { _ in 10 },
            visibleFramesProvider: { [key: CGRect(x: 100, y: 100, width: 500, height: 400)] }, reduceMotion: { false })
        defer { controller.stop() }
        controller.update(window: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while controller.panel?.isVisible != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let view = try XCTUnwrap(controller.panel?.contentView as? ActiveWindowOutlineView)
        XCTAssertEqual(view.pulseCount, 0) // Ordinary focus never animates.
        controller.pulseAfterSwitcherFocus(managedWindow(cgWindowID: 2, observedOrder: 1))
        XCTAssertEqual(view.pulseCount, 0)
        controller.pulseAfterSwitcherFocus(window)
        XCTAssertEqual(view.pulseCount, 1)
        controller.cancelPulse()
        XCTAssertEqual(view.pulseStrength, 0)
        var configuration = store.loadConfiguration()
        configuration.behavior.outlinePulseMode = .off
        store.saveConfiguration(configuration)
        controller.pulseAfterSwitcherFocus(window)
        XCTAssertEqual(view.pulseCount, 1)
        configuration.behavior.outlinePulseMode = .switcherOnly
        store.saveConfiguration(configuration)
        controller.placementStarted(for: window.id)
        controller.pulseAfterSwitcherFocus(window)
        controller.update(window: nil)
        controller.placementSettled(for: window.id)
        XCTAssertEqual(view.pulseCount, 1) // A stale pending request cannot reappear.
        let reduced = ActiveWindowOutlineController(store: store, radiusQuery: { _ in 10 },
            visibleFramesProvider: { [key: CGRect(x: 100, y: 100, width: 500, height: 400)] }, reduceMotion: { true })
        defer { reduced.stop() }
        reduced.update(window: window)
        let reducedDeadline = ContinuousClock.now + .seconds(3)
        while reduced.panel?.isVisible != true, ContinuousClock.now < reducedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        reduced.pulseAfterSwitcherFocus(window)
        XCTAssertEqual((reduced.panel?.contentView as? ActiveWindowOutlineView)?.pulseCount, 0)
    }

    func testAllFocusedWindowsPulseOncePerFocusChangeWithoutDoubleSwitcherPulse() async throws {
        let store = PersistenceStore(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("zonal-all-pulse-\(UUID())"))
        store.bootstrap()
        defer { try? FileManager.default.removeItem(at: store.supportDirectory) }
        var configuration = store.loadConfiguration()
        configuration.behavior.outlinePulseMode = .allFocusedWindows
        store.saveConfiguration(configuration)
        let first = managedWindow(cgWindowID: 1, observedOrder: 0)
        let second = managedWindow(cgWindowID: 2, observedOrder: 1)
        let controller = ActiveWindowOutlineController(store: store, radiusQuery: { _ in 10 },
            visibleFramesProvider: {
                [OutlineWindowKey(pid: 42, number: 1): CGRect(x: 100, y: 100, width: 500, height: 400),
                 OutlineWindowKey(pid: 42, number: 2): CGRect(x: 200, y: 100, width: 500, height: 400)]
            }, reduceMotion: { false })
        defer { controller.stop() }
        func waitForPulse(_ count: Int) async throws -> ActiveWindowOutlineView {
            let deadline = ContinuousClock.now + .seconds(3)
            while (controller.panel?.contentView as? ActiveWindowOutlineView)?.pulseCount != count,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let view = try XCTUnwrap(controller.panel?.contentView as? ActiveWindowOutlineView)
            XCTAssertEqual(view.pulseCount, count)
            return view
        }
        controller.update(window: first)
        controller.placementStarted(for: first.id)
        controller.windowServerEvent(.moved(1))
        controller.placementVerified(for: first.id, frame: CGRect(x: 100, y: 100, width: 500, height: 400))
        controller.placementSettled(for: first.id)
        let view = try await waitForPulse(1)
        controller.update(window: first)
        controller.pulseAfterSwitcherFocus(first)
        XCTAssertEqual(view.pulseCount, 1)
        controller.update(window: second)
        _ = try await waitForPulse(2)
        controller.pulseAfterSwitcherFocus(second)
        XCTAssertEqual(view.pulseCount, 2)
        controller.update(window: nil)
        controller.update(window: first)
        _ = try await waitForPulse(3)
    }

    func testChangingPulseModeRejectsPendingOrdinaryFocusPulse() async throws {
        let store = PersistenceStore(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("zonal-pending-pulse-\(UUID())"))
        store.bootstrap()
        defer { try? FileManager.default.removeItem(at: store.supportDirectory) }
        var configuration = store.loadConfiguration()
        configuration.behavior.outlinePulseMode = .allFocusedWindows
        store.saveConfiguration(configuration)
        let window = managedWindow(cgWindowID: 1, observedOrder: 0)
        let controller = ActiveWindowOutlineController(store: store, radiusQuery: { _ in 10 },
            visibleFramesProvider: { [OutlineWindowKey(pid: 42, number: 1): CGRect(x: 100, y: 100, width: 500, height: 400)] }, reduceMotion: { false })
        defer { controller.stop() }
        controller.update(window: window)
        configuration.behavior.outlinePulseMode = .switcherOnly
        store.saveConfiguration(configuration)
        let deadline = ContinuousClock.now + .seconds(3)
        while controller.panel?.isVisible != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let view = try XCTUnwrap(controller.panel?.contentView as? ActiveWindowOutlineView)
        XCTAssertEqual(view.pulseCount, 0)
        controller.pulseAfterSwitcherFocus(window)
        XCTAssertEqual(view.pulseCount, 1)
    }

    func testStripPanelIsTransparentAndCannotTakeKeyboardFocus() {
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
    }

    func testSharedTabSettingsAndOwnerRules() throws {
        var profile = DefaultProfiles.main
        let main = Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs)
        let left = Zone(id: .left, name: "Left", frame: .full)
        let right = Zone(id: .right, name: "Right", frame: .full, windowPresentation: .tabs)
        profile.zones = [left, right, main]
        XCTAssertEqual(ZoneTabGroupPolicy.owner(for: left, profile: profile)?.id, .main)
        XCTAssertEqual(ZoneTabGroupPolicy.owner(for: right, profile: profile)?.id, .main)
        let decoded = try JSONDecoder().decode(Zone.self, from: JSONEncoder().encode(main))
        XCTAssertEqual(decoded, main)

    }

    func testSharedProjectionUsesOneMRUTabPerOtherZoneAndKeepsEmptyOwner() throws {
        let inventory = Inventory()
        let (store, service, tracker, manager, _, original) = try fixture(inventory: inventory)
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.behavior.showMainStackClock = true
        config.profiles[0].zones = [Zone(id: .left, name: "Left", frame: .full),
            Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs),
            Zone(id: .right, name: "Right", frame: .full)]
        store.saveConfiguration(config)
        var assignments = original
        assignments[1].zoneID = .left
        assignments[2].zoneID = .left
        assignments[2].placementsByProfileID[config.profiles[0].id] = .custom(zoneID: .left,
            displayRoleID: .workspace, normalizedDisplayFrame: .full)
        assignments[3].zoneID = .right
        assignments[3].managementMode = .managed
        store.saveAssignments(assignments)
        service.reconcile()
        store.saveZoneStackState(ZoneStackState(activeAssignmentByZone: [.left: assignments[2].id],
            assignmentRecencyByZone: [.left: [assignments[2].id, assignments[1].id]]))
        let bytes = try Data(contentsOf: store.workspaceURL)
        let tabs = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertTrue(tabs.showsClock)
        XCTAssertEqual(service.tabSnapshots().count, 1)
        XCTAssertEqual(tabs.items.map(\.assignmentID), [assignments[0].id])
        XCTAssertEqual(tabs.otherZoneItems.map(\.assignmentID), [assignments[2].id, assignments[3].id])
        XCTAssertEqual(Set(tabs.orderingItems.map(\.assignmentID)), Set(assignments.map(\.id)))
        XCTAssertFalse((tabs.items + tabs.otherZoneItems).contains(where: \.isActive))
        for assignment in [assignments[0], assignments[1], assignments[3]] {
            XCTAssertEqual(service.targetFrame(for: assignment, profile: config.profiles[0], snapshot: manager.currentSnapshot())?.frame,
                           tabs.layout.windowFrame)
        }
        XCTAssertEqual(service.targetFrame(for: assignments[2], profile: config.profiles[0], snapshot: manager.currentSnapshot())?.frame,
                       manager.currentSnapshot().displays[0].placementFrame)
        for _ in 0..<10 { _ = service.tabSnapshots() }
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), bytes)
        let orderedRows = [1, 3, 4, 2].map {
            ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: UInt32($0)), frame: tabs.layout.windowFrame)
        }
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: tabs, visible: orderedRows)?.number, 1)
        inventory.focusedWindow = inventory.windows[2]
        _ = tracker.captureFocusedWindow(origin: "shared-tab-test")
        let focusedTabs = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual((focusedTabs.items + focusedTabs.otherZoneItems).filter(\.isActive).map(\.assignmentID), [assignments[2].id])
        XCTAssertEqual(focusedTabs.items.map(\.assignmentID), [assignments[2].id, assignments[1].id])
        XCTAssertEqual(focusedTabs.otherZoneItems.map(\.assignmentID), [assignments[0].id, assignments[3].id])
        XCTAssertEqual(focusedTabs.zoneID, tabs.zoneID, "Keep the same panel identity when the primary zone changes")
        XCTAssertEqual(focusedTabs.layout, tabs.layout)
        XCTAssertTrue(focusedTabs.showsClock)
        inventory.focusedWindow = inventory.windows[3]
        _ = tracker.captureFocusedWindow(origin: "shared-tab-test")
        let rightTabs = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual(rightTabs.items.map(\.assignmentID), [assignments[3].id])
        XCTAssertEqual(rightTabs.otherZoneItems.map(\.assignmentID), [assignments[2].id, assignments[0].id])
        inventory.focusedWindow = nil
        _ = tracker.captureFocusedWindow(origin: "shared-tab-test")
        let outsideFocus = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual(outsideFocus.items.map(\.assignmentID), [assignments[3].id])
        let afterFocusBytes = try Data(contentsOf: store.workspaceURL)
        for _ in 0..<10 { _ = service.tabSnapshots() }
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), afterFocusBytes)
        inventory.windows.removeFirst()
        inventory.windows[1].isMinimized = true
        inventory.windows[2].isFullScreen = true
        tracker.reconcile()
        let emptyOwner = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual(emptyOwner.items.map(\.assignmentID), [assignments[1].id])
        XCTAssertTrue(emptyOwner.otherZoneItems.isEmpty)
        XCTAssertTrue(emptyOwner.hasFittedWindows)
        let visible = [ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 2), frame: tabs.layout.windowFrame)]
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: emptyOwner, visible: visible)?.number, 2)
    }

    func testSharedTabModesUseGlobalHistoryWithoutChangingAssignmentsOrPlacement() throws {
        let inventory = Inventory()
        let (store, service, tracker, _, _, original) = try fixture(inventory: inventory)
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.profiles[0].zones = [
            Zone(id: .main, name: "Main", frame: .full, windowPresentation: .tabs),
            Zone(id: .left, name: "Left", frame: .full),
            Zone(id: .right, name: "Right", frame: NormalizedFrame(x: 0, y: 0, width: 0.5, height: 1))
        ]
        store.saveConfiguration(config)
        var assignments = original
        assignments[1].zoneID = .left
        assignments[2].zoneID = .left
        assignments[3].zoneID = .right
        assignments[3].managementMode = .managed
        store.saveAssignments(assignments)
        service.reconcile()
        let ids = assignments.map(\.id)
        store.saveZoneStackState(ZoneStackState(globalRecency: [ids[3], ids[2], ids[0], ids[1]],
            activeAssignmentByZone: [.left: ids[2]],
            assignmentRecencyByZone: [.main: [ids[0]], .left: [ids[2], ids[1]]]))
        let workspace = try Data(contentsOf: store.workspaceURL)
        let originalTabs = try XCTUnwrap(service.tabSnapshots().first)
        for mode in OverlappingZoneTabs.allCases {
            config.overlappingZoneTabs = mode
            XCTAssertTrue(store.saveConfiguration(config))
            let tabs = try XCTUnwrap(service.tabSnapshots().first)
            XCTAssertEqual(tabs.zoneID, originalTabs.zoneID)
            XCTAssertEqual(tabs.layout, originalTabs.layout)
            XCTAssertEqual(tabs.fittedWindowIDs, originalTabs.fittedWindowIDs)
            XCTAssertEqual(Set(tabs.orderingItems.map(\.assignmentID)), Set(ids.prefix(3)))
            switch mode {
            case .currentZoneOnly:
                XCTAssertEqual(tabs.items.map(\.assignmentID), [ids[2], ids[1]])
                XCTAssertTrue(tabs.otherZoneItems.isEmpty)
            case .zoneShortcuts:
                XCTAssertEqual(tabs.items.map(\.assignmentID), [ids[2], ids[1]])
                XCTAssertEqual(tabs.otherZoneItems.map(\.assignmentID), [ids[0]])
            case .allWindows:
                XCTAssertEqual(tabs.items.map(\.assignmentID), [ids[2], ids[0], ids[1]])
                XCTAssertEqual(tabs.items.first?.zoneID, .left)
                XCTAssertTrue(tabs.otherZoneItems.isEmpty)
            }
            XCTAssertEqual(try Data(contentsOf: store.workspaceURL), workspace)
        }
        for index in [1, 2, 0] {
            inventory.focusedWindow = inventory.windows[index]
            _ = tracker.captureFocusedWindow(origin: "merged-tab-test")
        }
        let focused = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual(focused.items.map(\.assignmentID), [ids[0], ids[2], ids[1]])
        XCTAssertEqual(focused.items.first?.zoneID, .main)
        XCTAssertEqual(focused.items.filter(\.isActive).map(\.assignmentID), [ids[0]])

        // Windows absent from history remain visible; other groups stay excluded.
        XCTAssertTrue(store.saveZoneStackState(ZoneStackState(globalRecency: [ids[3], ids[2]])))
        XCTAssertEqual(service.tabSnapshots().first?.items.map(\.assignmentID), [ids[0], ids[2], ids[1]])
        inventory.windows[1].isMinimized = true
        inventory.windows[2].isFullScreen = true
        tracker.reconcile()
        XCTAssertEqual(service.tabSnapshots().first?.items.map(\.assignmentID), [ids[0]])
    }

    func testProfileClockRefreshReadsLatestAppearanceWithoutReconciliation() throws {
        let (store, service, tracker, _, _, _) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let original = try XCTUnwrap(service.tabSnapshots().first)
        var config = store.loadConfiguration()
        let baseline = config
        config.profiles[0].tabAppearance = config.tabAppearance(for: config.profiles[0])
        config.profiles[0].tabAppearance?.showsClock = true
        XCTAssertFalse(ConfigurationRuntimePolicy().requiresWorkspaceReconciliation(previous: baseline, current: config))
        XCTAssertTrue(store.saveConfiguration(config))
        let visible = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertTrue(visible.showsClock)
        XCTAssertEqual(visible.layout, original.layout)
        XCTAssertEqual(visible.fittedWindowIDs, original.fittedWindowIDs)
        config.profiles[0].tabAppearance?.showsClock = false
        XCTAssertTrue(store.saveConfiguration(config))
        XCTAssertFalse(try XCTUnwrap(service.tabSnapshots().first).showsClock)
    }

    func testClockOnlyAppearsInMainGroupAndTogglesWithoutChangingPlacement() throws {
        let (store, service, tracker, _, _, _) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let original = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertFalse(original.showsClock)
        var config = store.loadConfiguration()
        config.behavior.showMainStackClock = true
        store.saveConfiguration(config)
        XCTAssertTrue(try XCTUnwrap(service.tabSnapshots().first).showsClock)
        XCTAssertEqual(service.tabSnapshots().first?.layout, original.layout)
        config.profiles[0].mainZoneID = .left
        config.profiles[0].zones.append(Zone(id: .left, name: "Main elsewhere",
            frame: NormalizedFrame(x: 0, y: 0, width: 0.5, height: 1)))
        store.saveConfiguration(config)
        service.reconcile()
        XCTAssertFalse(try XCTUnwrap(service.tabSnapshots().first).showsClock)
        config.profiles[0].mainZoneID = .main
        config.behavior.showMainStackClock = false
        store.saveConfiguration(config)
        service.reconcile()
        XCTAssertFalse(try XCTUnwrap(service.tabSnapshots().first).showsClock)
    }

    func testClockIncludesLocalizedDateTimeAndRollsOverAtMidnight() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let locale = Locale(identifier: "en_US_POSIX")
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-05T23:59:00Z"))
        let before = ZoneTabClockLabel.text(for: date, locale: locale, timeZone: utc)
        XCTAssertTrue(before.contains("Thu"))
        XCTAssertTrue(before.contains("Nov"))
        XCTAssertTrue(before.contains("5"))
        XCTAssertTrue(before.contains(":59"))
        let after = ZoneTabClockLabel.text(for: date.addingTimeInterval(60), locale: locale, timeZone: utc)
        XCTAssertTrue(after.contains("Fri"))
        XCTAssertTrue(after.contains("6"))
        XCTAssertTrue(after.contains(":00"))
        let vertical = ZoneTabClockLabel.text(for: date, stacked: true, locale: locale, timeZone: utc)
        XCTAssertEqual(vertical.components(separatedBy: "\n").count, 2)
        let german = ZoneTabClockLabel.text(for: date, locale: Locale(identifier: "de_DE"), timeZone: utc)
        XCTAssertTrue(german.contains("23:59"))
        XCTAssertNotEqual(german, before)
    }
}
