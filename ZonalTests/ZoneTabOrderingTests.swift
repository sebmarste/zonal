import AppKit
import SwiftUI
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testMenuSamplingKeepsRapidReversalsAndReducesMirrorOnlyWakeups() {
        let sharedTick = MenuBarSampling.tick(sharesNativeRow: true)
        let standaloneTick = MenuBarSampling.tick(sharesNativeRow: false)
        XCTAssertEqual(sharedTick, 0.04)
        XCTAssertEqual(standaloneTick / sharedTick, 3, accuracy: 0.001)
        for sliding in [true, false] {
            let interval = MenuBarSampling.interval(approaching: !sliding, sliding: sliding, nearTop: true, visible: true)
            XCTAssertLessThanOrEqual(interval, sharedTick)
        }
        let idle = MenuBarSampling.interval(approaching: false, sliding: false, nearTop: false, visible: false)
        XCTAssertLessThan(standaloneTick, idle)
        XCTAssertLessThan(idle, NativeMenuContinuity.visibleInterval)
    }

    func testTabPanelSurvivesLockAndBriefNativeReadGapButInvalidatesChangedDisplay() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        var item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        item.identity.processIdentifier = 999999
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 100, y: 100, width: 600, height: 400), edge: .bottom), items: [item])
        var models = [model]
        var native: [ZoneTabVisibleWindow]? = [.init(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)]
        var suspended = false
        var now: TimeInterval = 10
        var topology = DisplaySnapshot(displays: [.init(id: 1, frame: screen.frame, visibleFrame: screen.visibleFrame, scale: 1)])
        let controller = ZoneTabController(snapshots: { models }, focus: { _ in }, radiusQuery: { _ in 16 },
            isSuspended: { suspended }, visibleWindowQuery: { native }, uptime: { now }, displaySnapshotQuery: { topology })
        defer { controller.stop() }
        controller.refresh()
        let panel = try XCTUnwrap(controller.panels.first)
        let host = try XCTUnwrap(panel.contentView)
        let frame = panel.frame
        suspended = true
        controller.refresh()
        XCTAssertTrue(controller.panels.first === panel)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(controller.visibilityState.contains("reason=session-suspended"))
        now = 100; suspended = false
        controller.refresh()
        XCTAssertTrue(controller.panels.first === panel)
        XCTAssertTrue(panel.contentView === host)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(controller.visibilityState.contains("reason=presented"))
        let transitionCount = controller.detailedDiagnosticLines().filter { $0.hasPrefix("tab.visibility ") }.count
        controller.refresh()
        XCTAssertEqual(controller.detailedDiagnosticLines().filter { $0.hasPrefix("tab.visibility ") }.count, transitionCount,
                       "Unchanged refreshes must not spam the visibility log")
        native = nil; now += 0.1
        controller.refresh()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertTrue(panel.contentView === host)
        topology.displays[0].scale = 2
        controller.refresh()
        XCTAssertTrue(controller.panels.isEmpty, "A scale change invalidates stale geometry even inside the grace interval")
        native = [.init(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)]
        controller.refresh()
        let replacement = try XCTUnwrap(controller.panels.first)
        native = nil; now += 0.6
        controller.refresh()
        XCTAssertFalse(replacement.isVisible)
        XCTAssertTrue(controller.panels.isEmpty)
        native = [.init(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)]
        controller.refresh()
        models = []
        controller.refresh()
        XCTAssertTrue(controller.panels.isEmpty, "Disabling tabs or confirmed empty membership must remove the panel immediately")
        XCTAssertTrue(controller.visibilityState.contains("reason=no-models"))
    }

    func testGeometryRefreshReusesContentsAndRechecksLiveStackingAndDisplayChanges() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        var item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        item.identity.processIdentifier = 999999
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 100.5, y: 100.5, width: 600, height: 400), edge: .bottom), items: [item])
        var topology = DisplaySnapshot(displays: [.init(id: 1, frame: screen.frame, visibleFrame: screen.visibleFrame, scale: 1)])
        var projections = 0
        var samples = 0
        var member = ZoneTabVisibleWindow(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)
        let controller = ZoneTabController(snapshots: { projections += 1; return [model] }, focus: { _ in },
            radiusQuery: { _ in 16 }, visibleWindowQuery: { samples += 1; return [member] },
            displaySnapshotQuery: { topology })
        defer { controller.stop() }
        controller.windowDragChanged(.quartz(processIdentifier: 999999, windowNumber: 1))
        let panel = try XCTUnwrap(controller.panels.first)
        let host = panel.contentView
        member.frame.origin.x += 900
        for _ in 0..<12 { controller.requestGeometryRefresh() }
        XCTAssertEqual(samples, 13)
        XCTAssertEqual(projections, 1)
        XCTAssertEqual(controller.geometryRefreshCount, 12)
        XCTAssertEqual(controller.layoutCount, 1)
        XCTAssertTrue(controller.panels.first?.contentView === host)
        XCTAssertEqual(panel.frame.origin.x, panel.frame.origin.x.rounded())
        XCTAssertEqual(panel.frame.origin.y, panel.frame.origin.y.rounded())
        topology.displays[0].scale = 2
        controller.requestGeometryRefresh()
        XCTAssertEqual(projections, 2)
        XCTAssertFalse(controller.panels.first === panel)
        controller.windowDragChanged(nil)
        XCTAssertTrue(controller.panels.isEmpty, "A drag can keep a departed member visible only until release")
    }

    func testTabPanelPlacementRequiresTwoFreshMismatchesAndBoundsRepairs() {
        let source = CGRect(x: -99.5, y: 20.5, width: 51.5, height: 24)
        let frame = ZoneTabPanelPlacement.aligned(source, insideMenuGap: false)
        XCTAssertEqual(frame, CGRect(x: -100, y: 21, width: 52, height: 24))
        let gap = ZoneTabPanelPlacement.aligned(source, insideMenuGap: true)
        XCTAssertGreaterThanOrEqual(gap.minX, source.minX)
        XCTAssertLessThanOrEqual(gap.maxX, source.maxX)
        var placement = ZoneTabPanelPlacement()
        let stale = frame.offsetBy(dx: 1, dy: 0)
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: stale))
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: nil))
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: stale))
        XCTAssertTrue(placement.needsReplacement(target: frame, observed: stale))
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: stale))
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: frame))
        XCTAssertFalse(placement.needsReplacement(target: frame, observed: stale))
        XCTAssertFalse(placement.needsReplacement(target: gap, observed: stale))
    }

    func testLiveFractionalPanelTracksWindowServerThroughDragAndSettlement() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in WindowServer geometry fixture")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let origin = CGPoint(x: floor(screen.visibleFrame.midX) - 260.5,
                             y: floor(screen.frame.maxY - screen.visibleFrame.midY) - 153.5)
        let layout = ZoneTabLayout(zoneFrame: CGRect(origin: origin, size: CGSize(width: 520, height: 307)), edge: .bottom)
        let initial = WindowOutlineCoordinatePolicy().appKitFrame(for: layout.windowFrame, mainScreenFrame: screen.frame)
        let window = NSWindow(contentRect: initial, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.backgroundColor = .systemTeal
        window.orderFrontRegardless()
        defer { window.close() }
        let number = UInt32(window.windowNumber)
        var item = switcherItem(assignmentID: UUID(), windowID: number, zoneID: .main)
        item.identity.processIdentifier = getpid()
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom, layout: layout, items: [item])
        let controller = ZoneTabController(snapshots: { [model] }, focus: { _ in }, radiusQuery: { _ in 16 })
        defer { controller.stop() }
        let target = ZoneTabPanelPlacement.aligned(model.panelFrame(), insideMenuGap: false)
        controller.refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while controller.panels.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            controller.refresh()
        }
        let panel = try XCTUnwrap(controller.panels.first)
        for offset in [0.0, 10.5, 37.5, 0.0] {
            window.setFrameOrigin(CGPoint(x: initial.minX + offset, y: initial.minY))
            controller.windowDragChanged(offset == 0 ? nil : .quartz(processIdentifier: getpid(), windowNumber: number))
            try await Task.sleep(for: .milliseconds(50))
            controller.requestGeometryRefresh()
            XCTAssertTrue(controller.panels.first === panel)
            let rows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionIncludingWindow, UInt32(panel.windowNumber)) as? [[String: Any]])
            let observed = ZoneTabController.visibleWindows(rows).first { $0.key.pid == getpid() && $0.key.number == panel.windowNumber }
            XCTAssertEqual(observed?.frame, target)
        }
        XCTAssertEqual(controller.placementRepairCount, 0)
    }

    func testUnchangedTabsDoNotRelayoutOrRereadCornerRadii() async throws {
        var item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        item.identity.processIdentifier = 999999
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 100, y: 100, width: 600, height: 400), edge: .bottom), items: [item])
        var reads = 0
        var now: TimeInterval = 10
        let controller = ZoneTabController(snapshots: { [model] }, focus: { _ in },
            radiusQuery: { _ in reads += 1; return 16 },
            visibleWindowQuery: { [.init(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)] },
            uptime: { now })
        defer { controller.stop() }
        controller.refresh()
        let host = try XCTUnwrap(controller.panels.first?.contentView as? ZoneTabHostingView)
        try await Task.sleep(for: .milliseconds(250))
        let passes = host.layoutPassCount
        for _ in 0..<60 { controller.refresh() }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(controller.contentUpdateCount, 1)
        XCTAssertEqual(controller.layoutCount, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertLessThanOrEqual(host.layoutPassCount - passes, 2, "An idle hosted tab must settle instead of negotiating layout forever")
        now += 2
        controller.refresh()
        XCTAssertEqual(reads, 2, "A slow fallback still detects native shape changes")
    }

    func testAlwaysVisibleMenuBarStillProjectsTheConfiguredMirrorHost() throws {
        guard ZoneTabController.supportsNativeMenuMirroring else { throw XCTSkip("Native mirroring requires macOS 27") }
        let screen = CGRect(x: 0, y: 0, width: 800, height: 600)
        let menu = CGRect(x: 0, y: 0, width: 800, height: 24)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: CGRect(x: 0, y: 24, width: 800, height: 576),
                                             scale: 1, menuBarAutoHides: false, menuBarHeight: 24)
        var item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        item.identity.processIdentifier = 999999
        var model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: ZoneTabLayout(zoneFrame: display.visibleFrame, edge: .top,
            topOf: display), items: [item], hostsStatusItems: true, statusDisplayFrame: screen, showsNativeMenuItems: true)
        let status = ZoneTabVisibleWindow(key: .init(pid: 70, number: 71), frame: menu,
                                          level: Int(CGWindowLevelForKey(.statusWindow)), ownerName: "MenuBarAgent")
        let controller = ZoneTabController(snapshots: { [model] }, focus: { _ in }, radiusQuery: { _ in 16 },
            visibleWindowQuery: { [status, .init(key: .init(pid: 999999, number: 1), frame: model.layout.windowFrame)] },
            displaySnapshotQuery: { .init(displays: [display]) })
        defer { controller.stop() }
        controller.refresh()
        let host = try XCTUnwrap(controller.panels.first?.contentView as? ZoneTabHostingView)
        XCTAssertTrue(host.rootView.snapshot.showsNativeMenuItems)
        XCTAssertEqual(host.rootView.snapshot.mirrorDisplay, screen)
        XCTAssertNil(host.rootView.snapshot.layout.menuBarSpace)
        XCTAssertEqual(ZoneTabMenuBarOrdering().visibleStatusRow(on: screen, visible: [status]), menu)
        model.showsNativeMenuItems = false
        controller.refresh()
        XCTAssertEqual((controller.panels.first?.contentView as? ZoneTabHostingView)?.rootView.snapshot.showsNativeMenuItems, false)
    }

    func testTabCornersRetainKnownRadiusWhileWindowServerShapeIsUnavailable() {
        var reported: CGFloat? = nil
        let controller = ZoneTabController(snapshots: { [] }, focus: { _ in }, radiusQuery: { _ in reported })
        let key = OutlineWindowKey(pid: 42, number: 1)
        XCTAssertEqual(controller.cornerRadius(for: key), 16)
        reported = 12
        XCTAssertEqual(controller.cornerRadius(for: key), 12, "Retry unknown shapes instead of caching the default forever")
        reported = 0
        XCTAssertEqual(controller.cornerRadius(for: key), 12)
        reported = nil
        XCTAssertEqual(controller.cornerRadius(for: key), 12)
        let replacement = OutlineWindowKey(pid: 42, number: 2)
        XCTAssertEqual(controller.cornerRadius(for: replacement, fallback: 12), 12)
        reported = 20
        XCTAssertEqual(controller.cornerRadius(for: replacement, fallback: 12), 20)
        reported = .nan
        XCTAssertEqual(controller.cornerRadius(for: replacement), 20)
    }

    func testLastDraggedMemberKeepsSourceTabBarAliveOutsideZone() {
        let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        let snapshot = ZoneTabSnapshot(zoneID: .main, edge: .bottom,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), edge: .bottom), items: [item])
        let key = OutlineWindowKey(pid: 42, number: 1)
        let outside = ZoneTabVisibleWindow(key: key, frame: CGRect(x: 1200, y: 20, width: 400, height: 300))
        let dragged = LiveWindowID.quartz(processIdentifier: 42, windowNumber: 1)
        XCTAssertNil(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [outside]))
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [outside], draggedWindowID: dragged), key)
        XCTAssertNil(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [], draggedWindowID: dragged))
        XCTAssertNil(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [outside],
            draggedWindowID: .quartz(processIdentifier: 43, windowNumber: 1)))
    }

    func testProjectionMatchesSwitcherMRUIncludesCustomExcludesIgnoredAndNeverWrites() throws {
        let (store, service, tracker, _, windows, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        store.saveZoneStackState(ZoneStackState(globalRecency: [assignments[1].id, assignments[0].id, assignments[2].id],
            activeAssignmentByZone: [.main: assignments[1].id],
            assignmentRecencyByZone: [.main: [assignments[1].id, assignments[0].id, assignments[2].id]]))
        let bytes = try Data(contentsOf: store.workspaceURL)
        let tabs = try XCTUnwrap(service.tabSnapshots().first)
        let expected = service.switcherSnapshot(mode: .byZone).zones.first?.items
            .filter { [assignments[0].id, assignments[1].id, assignments[2].id].contains($0.assignmentID) }.map(\.assignmentID)
        XCTAssertEqual(tabs.items.map(\.assignmentID), expected)
        XCTAssertEqual(tabs.items.map(\.assignmentID), [assignments[1].id, assignments[0].id, assignments[2].id])
        XCTAssertTrue(tabs.hasFittedWindows)
        XCTAssertEqual(tabs.fittedWindowIDs, Set([windows[0].id, windows[1].id]))
        XCTAssertTrue(tabs.items[0].isActive)
        for _ in 0..<10 { _ = service.tabSnapshots() }
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), bytes)
        store.saveZoneStackState(ZoneStackState(activeAssignmentByZone: [.main: assignments[0].id],
            assignmentRecencyByZone: [.main: [assignments[0].id, assignments[1].id]]))
        XCTAssertEqual(service.tabSnapshots().first?.items.first?.assignmentID, assignments[0].id)
        let beforeRecovery = service.tabSnapshots()
        let recoveryBytes = try Data(contentsOf: store.workspaceURL)
        XCTAssertTrue(service.beginSessionRecovery())
        XCTAssertEqual(service.tabSnapshots(), beforeRecovery, "Rendering need not wait for restore verification")
        XCTAssertTrue(service.isSessionRecoveryActive)
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), recoveryBytes)
        service.finishSessionRecovery()
        let generation = service.beginDisplayTransition()
        XCTAssertEqual(service.tabSnapshots(), beforeRecovery)
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), recoveryBytes)
        service.finishDisplayTransition(generation: generation)
        XCTAssertEqual(service.tabSnapshots().count, 1)
    }

    func testTabVisibilityRecoversWhenSameFocusedWindowLeavesFullScreenDuringWakeScan() throws {
        let inventory = Inventory()
        let (store, service, tracker, _, _, _) = try fixture(inventory: inventory, reportsFocus: true)
        defer { service.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        inventory.windows[0].isFullScreen = true
        inventory.focusedWindow = inventory.windows[0]
        tracker.reconcile()
        _ = tracker.captureFocusedWindow(origin: "before-sleep")
        XCTAssertTrue(service.tabSnapshots().isEmpty)
        XCTAssertTrue(service.tabSnapshotDiagnostic.contains("reason=focused-full-screen"))
        let focusedID = tracker.focusedWindowID
        var focusEvents = 0
        let onFocusChanged = tracker.onFocusChanged
        tracker.onFocusChanged = { window in focusEvents += 1; onFocusChanged?(window) }
        XCTAssertTrue(service.beginSessionRecovery())
        inventory.windows[0].isFullScreen = false
        inventory.focusedWindow = inventory.windows[0]
        tracker.reconcile()
        service.finishSessionRecovery()
        XCTAssertEqual(tracker.focusedWindowID, focusedID)
        XCTAssertEqual(focusEvents, 0, "Wake can update presentation without another focus event")
        XCTAssertFalse(service.tabSnapshots().isEmpty, "Tabs must return without switching apps")
        XCTAssertTrue(service.tabSnapshotDiagnostic.contains("reason=ready"))
        inventory.windows[0].isFullScreen = true
        inventory.focusedWindow = inventory.windows[0]
        tracker.reconcile()
        XCTAssertTrue(service.tabSnapshots().isEmpty, "Actual full-screen windows must still hide tabs")
    }

    func testFocusCallbackSeesCurrentFullScreenState() throws {
        let inventory = Inventory()
        let (store, service, tracker, _, _, _) = try fixture(inventory: inventory)
        defer { service.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        inventory.windows[1].isFullScreen = true
        tracker.reconcile()
        var snapshotsAtFocus: [ZoneTabSnapshot] = []
        service.onFocusedWindowChanged = { _ in snapshotsAtFocus = service.tabSnapshots() }
        inventory.focusedWindow = inventory.windows[1]
        _ = tracker.captureFocusedWindow(origin: "enter-full-screen")
        XCTAssertTrue(snapshotsAtFocus.isEmpty, "Refresh callbacks must not render the previous focus state")
        inventory.focusedWindow = inventory.windows[0]
        _ = tracker.captureFocusedWindow(origin: "leave-full-screen")
        XCTAssertFalse(snapshotsAtFocus.isEmpty)
    }

    func testCustomOnlyZoneKeepsTabsWithoutBackingOverlapOrPlacementChange() throws {
        let inventory = Inventory()
        let (store, service, tracker, manager, _, assignments) = try fixture(inventory: inventory)
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        inventory.windows = [inventory.windows[2]]
        tracker.reconcile()
        let tabs = try XCTUnwrap(service.tabSnapshots().first)
        XCTAssertEqual(tabs.items.map(\.assignmentID), [assignments[2].id])
        XCTAssertFalse(tabs.hasFittedWindows)
        XCTAssertTrue(tabs.fittedWindowIDs.isEmpty)
        XCTAssertEqual(tabs.panelFrame(), tabs.layout.stripFrame.insetBy(dx: -12, dy: -12))
        XCTAssertEqual(service.targetFrame(for: assignments[2], profile: store.loadConfiguration().profiles[0], snapshot: manager.currentSnapshot())?.frame,
                       manager.currentSnapshot().displays[0].placementFrame)
    }

    func testRestoreTargetsAndReflowUseTabEdgeWithoutChangingCustomPlacement() throws {
        let (store, service, tracker, manager, _, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        let snapshot = manager.currentSnapshot()
        let profile = store.loadConfiguration().profiles[0]
        for edge in ZoneTabEdge.allCases {
            var configuration = store.loadConfiguration()
            let old = configuration
            configuration.tabEdge = edge
            XCTAssertTrue(store.saveConfiguration(configuration))
            if old.tabEdge != edge {
                XCTAssertTrue(ConfigurationRuntimePolicy().requiresWorkspaceReconciliation(previous: old, current: configuration))
            }
            let frame = try XCTUnwrap(service.targetFrame(for: assignments[0], profile: profile, snapshot: snapshot)).frame
            XCTAssertEqual(frame, ZoneTabLayout(zoneFrame: snapshot.displays[0].placementFrame, edge: edge).windowFrame)
            XCTAssertTrue(ZoneReflowPolicy.includes(assignments[0], zones: [.main], profile: profile))
            XCTAssertFalse(ZoneReflowPolicy.includes(assignments[2], zones: [.main], profile: profile))
            XCTAssertFalse(ZoneReflowPolicy.includes(assignments[3], zones: [.main], profile: profile))
            XCTAssertEqual(service.targetFrame(for: assignments[2], profile: profile, snapshot: snapshot)?.frame,
                           snapshot.displays[0].placementFrame)
        }
    }

    func testInventoryMetadataUpdatesTabsAndReflowsRestoredMinimizedMember() throws {
        let inventory = Inventory()
        let (store, service, tracker, _, _, _) = try fixture(inventory: inventory)
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var reflows: [ZoneID] = []
        service.onZonePresentationNeedsLayout = { reflows.append($0) }
        inventory.windows[0].isMinimized = true
        tracker.reconcile()
        XCTAssertEqual(reflows, [.main])
        reflows.removeAll()
        inventory.windows[0].isMinimized = false
        inventory.windows[0].title = "Restored editor"
        tracker.reconcile()
        XCTAssertEqual(reflows, [.main])
        XCTAssertTrue(service.tabSnapshots().first?.items.contains { $0.title == "Restored editor" } == true)
    }

    func testForemostFittedWindowIgnoresCustomMemberAndDraggedWindow() throws {
        let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 520, height: 400), edge: .bottom)
        let items = (1...3).map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
        let fittedIDs: Set<LiveWindowID> = [.quartz(processIdentifier: 42, windowNumber: 1),
                                           .quartz(processIdentifier: 42, windowNumber: 2)]
        let snapshot = ZoneTabSnapshot(zoneID: .main, edge: .bottom, layout: layout, items: items, fittedWindowIDs: fittedIDs)
        let front = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 1), frame: layout.windowFrame)
        let back = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 2), frame: layout.windowFrame)
        let floating = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 3),
                                           frame: CGRect(x: 20, y: 330, width: 100, height: 70))
        let policy = ZoneTabVisibilityPolicy()
        let visible = [floating, front, back]
        let seam = try XCTUnwrap(policy.foremostFittedWindow(for: snapshot, visible: visible))
        XCTAssertEqual(seam.key, front.key)
        XCTAssertEqual(policy.foremostFittedWindow(for: snapshot, visible: [floating, back, front])?.key, back.key)
        XCTAssertEqual(policy.foremostFittedWindow(for: snapshot, visible: visible, excluding: front.key)?.key, back.key)

    }

    func testVisibilityRequiresExactVisibleMemberInZone() {
        let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        let snapshot = ZoneTabSnapshot(zoneID: .main, edge: .top,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), edge: .top), items: [item])
        let wrong = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 43, number: 1), frame: snapshot.layout.windowFrame)
        let offZone = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 1), frame: CGRect(x: -2000, y: 0, width: 100, height: 100))
        let right = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 1), frame: snapshot.layout.windowFrame)
        XCTAssertNil(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [wrong, offZone]))
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: snapshot, visible: [wrong, right]), right.key)
        XCTAssertNil(ZoneTabVisibilityPolicy().target(for: snapshot, visible: []))
        var stack = snapshot
        stack.items.append(switcherItem(assignmentID: UUID(), windowID: 2, zoneID: .main))
        let back = ZoneTabVisibleWindow(key: OutlineWindowKey(pid: 42, number: 2), frame: snapshot.layout.windowFrame)
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: stack, visible: [right, wrong, back]), right.key)
        XCTAssertEqual(ZoneTabVisibilityPolicy().target(for: stack, visible: [back, right]), back.key)
    }
}
