import AppKit
import ApplicationServices
import SwiftUI
import Synchronization
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testRevealingMenuDoesNotDisableExposedTabsOnEitherDisplay() throws {
        let desktop = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: desktop.visibleFrame.midX - 240, y: desktop.frame.maxY - desktop.visibleFrame.midY, width: 480, height: 165)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
            scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: frame.insetBy(dx: 8, dy: 8), edge: .top, topOf: display)
        let window = NSWindow(contentRect: WindowOutlineCoordinatePolicy().appKitFrame(for: layout.windowFrame, mainScreenFrame: desktop.frame),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        let pid = ProcessInfo.processInfo.processIdentifier
        let wid = UInt32(window.windowNumber)
        var item = switcherItem(assignmentID: UUID(), windowID: wid, zoneID: .main)
        item.identity.processIdentifier = pid
        var model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item],
          hostsStatusItems: true, statusDisplayFrame: frame, showsNativeMenuItems: true)
        let member = ZoneTabVisibleWindow(key: .init(pid: pid, number: wid), frame: layout.windowFrame)
        let band = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 24)
        let menu = ZoneTabVisibleWindow(key: .init(pid: 111, number: 221), frame: band,
             level: Int(CGWindowLevelForKey(.mainMenuWindow)), ownerName: "Window Server")
        var moving = menu
        moving.frame = band.offsetBy(dx: 0, dy: -22)
        let status = ZoneTabVisibleWindow(key: .init(pid: 112, number: 222), frame: band,
             level: Int(CGWindowLevelForKey(.statusWindow)), ownerName: "MenuBarAgent")
        var otherStatus = status
        otherStatus.key.number = 223
        otherStatus.frame = band.offsetBy(dx: 0, dy: -6)
        var sample = [member]
        var other: [ZoneTabSnapshot] = []
        var otherMembers: [ZoneTabVisibleWindow] = []
        var displays = [display]
        let controller = ZoneTabController(snapshots: { [model] + other }, focus: { _ in }, radiusQuery: { _ in 16 },
            menuBarGeometryQuery: { _ in [:] }, visibleWindowQuery: { sample }, uptime: { 0 },
            displaySnapshotQuery: { .init(displays: displays) })
        defer { controller.stop() }
        func route(_ state: String, _ rows: [ZoneTabVisibleWindow]) {
            sample = rows + [member] + otherMembers
            controller.refresh()
            let active = controller.panels.filter {
                $0.isVisible && !$0.ignoresMouseEvents && ($0 as? ZoneTabPanel)?.stripHost?.rootView.snapshot.zoneID == .main
            }
            let raised = active.filter { $0.level.rawValue > status.level }
            XCTAssertEqual(active.count, 1, state)
            XCTAssertTrue(raised.isEmpty, state)
        }
        route("hidden", [])
        route("movingIn", [moving])
        route("full", [menu, status])
        route("movingOut", [moving])
        route("onlyStatus", [status])
        route("ambiguousStatus", [status, otherStatus])
        route("hiddenAgain", [])
        model.layout = ZoneTabLayout(zoneFrame: frame.insetBy(dx: 32, dy: 32), edge: .top, topOf: display)
        route("fullyShownAt32ptSpacing", [menu, status])
        model.showsNativeMenuItems = false
        route("fullyShownAt32ptSpacingMirrorOff", [menu, status])
        model.layout = layout
        route("movingInMirrorOff", [moving])
        route("onlyStatusMirrorOff", [status])
        route("hiddenMirrorOff", [])
        let frameB = frame.offsetBy(dx: 500, dy: 0)
        let displayB = DisplaySnapshot.Display(id: 2, frame: frameB, visibleFrame: frameB, scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layoutB = ZoneTabLayout(zoneFrame: frameB, edge: .top, topOf: displayB)
        model.hostsStatusItems = false
        model.statusDisplayFrame = nil
        let secondWindow = NSWindow(contentRect: WindowOutlineCoordinatePolicy().appKitFrame(for: layoutB.windowFrame, mainScreenFrame: desktop.frame),
                              styleMask: .borderless, backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false
        secondWindow.orderFrontRegardless()
        defer { secondWindow.close() }
        let numberB = UInt32(secondWindow.windowNumber)
        var secondItem = switcherItem(assignmentID: UUID(), windowID: numberB, zoneID: ZoneID(rawValue: "second"))
        secondItem.identity.processIdentifier = pid
        otherMembers = [ZoneTabVisibleWindow(key: .init(pid: pid, number: numberB), frame: layoutB.windowFrame)]
        displays.append(displayB)
        other = [ZoneTabSnapshot(zoneID: secondItem.zoneID, edge: .top, layout: layoutB, items: [secondItem],
                                 hostsStatusItems: true, statusDisplayFrame: frameB, showsNativeMenuItems: true)]
        route("movingInMirrorOnDifferentDisplay", [moving])
        other[0].showsNativeMenuItems = false
        route("movingInWithTwoDisplaysMirrorOff", [moving])
    }

    func testDefaultRoutingRequiresFreshMatchingReadsAndRevokesOnFailure() async throws {
        let desktop = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: desktop.visibleFrame.midX - 240, y: desktop.frame.maxY - desktop.visibleFrame.midY,
                           width: 480, height: 165)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 32)
        let layout = ZoneTabLayout(zoneFrame: frame, edge: .top, topOf: display)
        let window = NSWindow(contentRect: WindowOutlineCoordinatePolicy().appKitFrame(for: layout.windowFrame,
            mainScreenFrame: desktop.frame), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        let pid = ProcessInfo.processInfo.processIdentifier
        let wid = UInt32(window.windowNumber)
        var item = switcherItem(assignmentID: UUID(), windowID: wid, zoneID: .main)
        item.identity.processIdentifier = pid
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item])
        let member = ZoneTabVisibleWindow(key: .init(pid: pid, number: wid), frame: layout.windowFrame)
        let band = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 32)
        let menu = ZoneTabVisibleWindow(key: .init(pid: 111, number: 221), frame: band,
                                        level: Int(CGWindowLevelForKey(.mainMenuWindow)), ownerName: "Window Server")
        let status = ZoneTabVisibleWindow(key: .init(pid: 112, number: 222), frame: band,
                                          level: Int(CGWindowLevelForKey(.statusWindow)), ownerName: "MenuBarAgent")
        let occupied = CGRect(x: band.maxX - 120, y: band.minY, width: 120, height: band.height)
        let fail = Mutex(false)
        var sample = [member, status]
        var now = 0.0
        let controller = ZoneTabController(snapshots: { [model] }, focus: { _ in }, radiusQuery: { _ in 16 },
            menuBarGeometryQuery: { geometry in
                if fail.withLock({ $0 }) { return [frame: .failure(.unreadableStatusItems)] }
                let app = CGRect(x: frame.minX, y: frame.minY, width: 24, height: 32)
                return [frame: .success(geometry.statusOnly.contains(frame) ? [occupied] : [app, occupied])]
            }, visibleWindowQuery: { sample }, uptime: { now }, displaySnapshotQuery: { .init(displays: [display]) })
        defer { controller.stop() }
        func raised() -> [NSPanel] {
            controller.panels.filter { $0.isVisible && !$0.ignoresMouseEvents && $0.level.rawValue == ZoneTabMenuBarOrdering.gapLevel }
        }
        func read(_ state: String) async throws {
            now += 0.14
            controller.refresh()
            for _ in 0..<100 {
                if controller.detailedDiagnosticLines().contains(where: { $0.hasPrefix("Native menu routing:") && $0.hasSuffix("=\(state)") }) {
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTFail("Expected \(state) after the injected Accessibility read")
        }
        try await read("confirming")
        XCTAssertTrue(raised().isEmpty)
        try await read("verified")
        XCTAssertEqual(raised().map(\.frame.width), [360])
        sample.append(menu)
        try await read("confirming")
        XCTAssertTrue(raised().isEmpty)
        try await read("verified")
        XCTAssertEqual(raised().map(\.frame.width), [336])
        fail.withLock { $0 = true }
        try await read("unreadableStatusItems")
        XCTAssertTrue(raised().isEmpty)
        fail.withLock { $0 = false }
        try await read("confirming")
        try await read("verified")
        var conflict = status
        conflict.key.number += 1
        conflict.frame.origin.y -= 2
        sample.append(conflict)
        try await read("ambiguous")
        XCTAssertTrue(raised().isEmpty)
        sample = [member, status]
        try await read("confirming")
        try await read("verified")
        now += 0.5
        try await read("confirming")
        XCTAssertTrue(raised().isEmpty)
    }

    func testInputOutsetOnlyUsesOffscreenSpaceAboveTheTabs() throws {
        let frame = CGRect(x: -520, y: 120, width: 520, height: 360)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame, scale: 2,
                                              menuBarAutoHides: true, menuBarHeight: 24)
        let above = frame.offsetBy(dx: 120, dy: -frame.height)
        let other = DisplaySnapshot.Display(id: 2, frame: above, visibleFrame: above, scale: 1)
        let single = DisplaySnapshot(displays: [display])
        let stacked = DisplaySnapshot(displays: [display, other])
        func tabs(spacing: CGFloat) throws -> ZoneTabSnapshot {
            let layout = ZoneTabLayout(zoneFrame: frame.insetBy(dx: spacing, dy: spacing), edge: .top, topOf: display)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [])
            return try XCTUnwrap(model.presentationParts().first { $0.part == .menuBarTabs })
        }
        let flush = try tabs(spacing: 0)
        let extended = flush.reachingScreenEdge(in: single)
        XCTAssertEqual(extended.panelFrame().minY, frame.minY - 1)
        XCTAssertEqual(extended.panelFrame().maxY, flush.panelFrame().maxY)
        XCTAssertEqual(extended.layout, flush.layout)
        XCTAssertEqual(flush.reachingScreenEdge(in: stacked), flush)
        XCTAssertEqual(flush.reachingScreenEdge(in: .init(displays: [])), flush)
        for spacing: CGFloat in [8, 32] {
            let inset = try tabs(spacing: spacing)
            XCTAssertEqual(inset.reachingScreenEdge(in: single), inset)
        }
    }

    func testTopEdgeTargetsTheVisibleTabAndRejectsControlsCutByAGap() throws {
        let frame = CGRect(x: 0, y: 0, width: 880, height: 600)
        let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        for (notched, style) in [(false, ZoneTabStyle.frame), (false, .shelf), (true, .frame), (true, .shelf)] {
            let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                  scale: 2, menuBarAutoHides: true, menuBarHeight: 24,
                  notchAreas: notched ? [CGRect(x: 0, y: 0, width: 350, height: 38),
                                         CGRect(x: 500, y: 0, width: 380, height: 38)] : nil,
                  notchDepth: notched ? 38 : 0)
            let layout = ZoneTabLayout(zoneFrame: display.placementFrame, edge: .top, style: style, topOf: display)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item], showsClock: true)
            let tabs = try XCTUnwrap(model.presentationParts().first { $0.part == .menuBarTabs })
            let panel = ZoneTabController.makePanel()
            let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: tabs, focus: { _ in }))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(CGRect(origin: .zero, size: tabs.panelFrame().size), display: false)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            defer { panel.orderOut(nil) }
            func buttons(_ v: NSView) -> [ZoneTabNativeButton] {
                if let b = v as? ZoneTabNativeButton { return [b] }
                return v.subviews.flatMap { buttons($0) }
            }
            let b = try XCTUnwrap(buttons(host).first)
            let rect = b.convert(b.bounds, to: host)
            let hits = (0..<Int(tabs.panelFrame().height)).filter { line in
                let p = host.convert(CGPoint(x: rect.midX, y: CGFloat(line)+0.5), to: host.superview)
                guard let hit = host.hitTest(p) else { return false }
                return hit === b || hit.isDescendant(of: b)
            }.map { $0 + Int(tabs.panelFrame().minY) }
            XCTAssertEqual(hits, Array(0..<Int(tabs.panelFrame().maxY)))
            let iconPoint = host.convert(CGPoint(x: rect.minX - 12, y: 1), to: host.superview)
            XCTAssertFalse(host.hitTest(iconPoint) is ZoneTabNativeButton)
            var clipped = tabs
            clipped.menuBarGap = CGRect(x: floor(rect.midX), y: tabs.panelFrame().minY, width: 130, height: tabs.panelFrame().height)
            let input = ZoneTabController.makePanel()
            let inputHost = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: clipped, focus: { _ in }))
            inputHost.sizingOptions = []
            inputHost.wantsLayer = true
            input.contentView = inputHost
            input.setFrame(CGRect(origin: .zero, size: clipped.panelFrame().size), display: false)
            inputHost.layoutSubtreeIfNeeded()
            inputHost.displayIfNeeded()
            defer { input.orderOut(nil) }
            let copy = try XCTUnwrap(buttons(inputHost).first)
            let p = inputHost.convert(CGPoint(x: 8, y: rect.midY), to: inputHost.superview)
            let hit = inputHost.hitTest(p)
            XCTAssertFalse(inputHost.isInsideMenuBarGap(copy))
            XCTAssertFalse(hit === copy || hit?.isDescendant(of: copy) == true)
        }
    }

    func testTabStripBackgroundMenuCoversBlankSpaceAndZoneIconButNotControls() throws {
        for edge in ZoneTabEdge.allCases {
            let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 800, height: 500), edge: edge, style: .shelf)
            let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
            let model = ZoneTabSnapshot(zoneID: .main, edge: edge, layout: layout, items: [item])
            let panel = ZoneTabController.makePanel()
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            let menu = NSMenu(title: "Zonal")
            var menuRequests = 0
            panel.makeBackgroundMenu = { menuRequests += 1; return menu }
            let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: model, focus: { _ in }))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(CGRect(origin: .zero, size: model.panelFrame().size), display: false)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let footprint = model.panelFrame()
            let strip = layout.stripFrame.offsetBy(dx: -footprint.minX, dy: -footprint.minY)
            // A point in strip padding cannot belong to a window or system control.
            let blank = CGPoint(x: strip.minX + 1, y: strip.midY)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            let hit = try XCTUnwrap(host.hitTest(host.superview?.convert(blank, from: host) ?? blank))
            XCTAssertTrue(hit is ZoneTabInputView)
            XCTAssertTrue(hit.shouldDelayWindowOrdering(for: event))
            XCTAssertTrue(panel.backgroundMenu(at: host.convert(blank, to: nil)) === menu)
            // The own-zone icon is at the leading end, ahead of the first window tab.
            let icon = CGPoint(x: strip.minX + layout.tabPadding + (edge.isVertical ? 50 : 12),
                               y: edge.isVertical ? strip.minY + layout.tabPadding + 12 : strip.midY)
            XCTAssertTrue(panel.backgroundMenu(at: host.convert(icon, to: nil)) === menu)
            XCTAssertTrue(host.hitTest(host.superview?.convert(icon, from: host) ?? icon) is ZoneTabInputView)
            XCTAssertNil(panel.backgroundMenu(at: host.convert(.zero, to: nil)), "Transparent effect outset must not open menus")
            func tabButtons(_ view: NSView) -> [ZoneTabNativeButton] {
                if let button = view as? ZoneTabNativeButton { return [button] }
                return view.subviews.flatMap(tabButtons)
            }
            let tab = try XCTUnwrap(tabButtons(host).first)
            let tabCenter = CGPoint(x: tab.bounds.midX, y: tab.bounds.midY)
            XCTAssertNil(panel.backgroundMenu(at: tab.convert(tabCenter, to: nil)))
            var withClock = model
            withClock.showsClock = true
            host.rootView = ZoneTabStripView(snapshot: withClock, focus: { _ in })
            host.layoutSubtreeIfNeeded()
            func clocks(_ view: NSView) -> [ZoneTabClockField] {
                if let field = view as? ZoneTabClockField { return [field] }
                return view.subviews.flatMap(clocks)
            }
            let clock = try XCTUnwrap(clocks(host).first)
            XCTAssertNil(panel.backgroundMenu(at: clock.convert(CGPoint(x: clock.bounds.midX, y: clock.bounds.midY), to: nil)))
            XCTAssertEqual(menuRequests, 2)
        }
    }

    func testIconsOnlyTabsKeepAccessibleNamesAndNativeHitTargets() async throws {
        var item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        item.title = "Window title"
        let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 600, height: 400), edge: .top)
        var model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item])
        let panel = ZoneTabController.makePanel()
        defer { panel.close() }
        panel.setFrame(CGRect(origin: .zero, size: model.panelFrame().size), display: false)
        let host = NSHostingView(rootView: ZoneTabStripView(snapshot: model, focus: { _ in }))
        host.sizingOptions = []
        panel.contentView = host
        func buttons(_ view: NSView) -> [ZoneTabNativeButton] {
            if let button = view as? ZoneTabNativeButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        for names in [true, false, true] {
            model.showsNames = names
            host.rootView = ZoneTabStripView(snapshot: model, focus: { _ in })
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            let button = try XCTUnwrap(buttons(host).first)
            XCTAssertEqual(button.title, names ? "Window title" : "")
            XCTAssertEqual(button.imagePosition, names ? .imageLeft : .imageOnly)
            XCTAssertNotNil(button.image)
            if !names { XCTAssertEqual(button.bounds.width, 24, accuracy: 0.5) }
            XCTAssertTrue(button.cell is ZoneTabButtonCell)
            XCTAssertTrue(button.accessibilityLabel()?.contains("Window title") == true)
            XCTAssertEqual(button.assignmentID, item.assignmentID)
        }
    }

    func testMoveMenuDoesNotFocusAndKeepsCapturedTargetThroughRedraw() throws {
        var button: ZoneTabNativeButton? = ZoneTabNativeButton()
        let original = UUID()
        button?.assignmentID = original
        button?.zoneID = .main
        button?.destinations = [Zone(id: .main, name: "Main", frame: .full),
                                Zone(id: .left, name: "Left", frame: .full)]
        var focused: [UUID] = []
        var moved: [(UUID, ZoneID)] = []
        button?.focus = { focused.append($0) }
        button?.performAction = { id, action in
            if case .move(let zone) = action { moved.append((id, zone)) }
        }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(button?.menu(for: event))
        XCTAssertEqual(menu.items.map(\.title), ["Move to Left", "", "Close Window"])
        XCTAssertNotNil(menu.items.first?.image)
        XCTAssertTrue(focused.isEmpty)
        XCTAssertTrue(moved.isEmpty)
        button?.assignmentID = UUID()
        button = nil
        menu.performActionForItem(at: 0)
        XCTAssertTrue(focused.isEmpty)
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(moved.first?.0, original)
        XCTAssertEqual(moved.first?.1, .left)
    }

    func testSizeMenuActionKeepsOriginalWindowWithoutFocusingOnOpen() throws {
        let button = ZoneTabNativeButton()
        let original = UUID()
        button.assignmentID = original
        var actions: [(UUID, ZoneTabAction)] = []
        button.performAction = { actions.append(($0, $1)) }
        button.focus = { _ in XCTFail("Opening the menu must not focus its window") }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        for action in [ZoneTabAction.fit, .restoreCustom] {
            button.assignmentID = original
            button.sizeAction = action
            let menu = try XCTUnwrap(button.menu(for: event))
            XCTAssertEqual(menu.items.map(\.title), [action == .fit ? "Fit to Zone" : "Restore Custom Size", "", "Close Window"])
            XCTAssertNotNil(menu.items.first?.image)
            button.assignmentID = UUID()
            button.sizeAction = nil
            menu.performActionForItem(at: 0)
            XCTAssertEqual(actions.last?.0, original)
            XCTAssertEqual(actions.last?.1, action)
            menu.performActionForItem(at: 2)
            XCTAssertEqual(actions.last?.0, original)
            XCTAssertEqual(actions.last?.1, .close)
        }
    }

    func testDoubleClickKeepsOriginalTabThroughMRUReordering() {
        let original = UUID(), replacement = UUID()
        var focuses: [UUID] = []
        var actions: [(UUID, ZoneTabAction)] = []
        let interaction = ZoneTabInteractionController(focus: { focuses.append($0) },
            performAction: { actions.append(($0, $1)) }, prepareDrag: { _ in nil }, preview: { _, _ in })
        interaction.press(id: original, point: .zero, timestamp: 1, clickCount: 1, sizeAction: .fit)
        XCTAssertEqual(focuses, [original], "Single-click focus must remain immediate")
        interaction.pointer(.leftMouseUp, at: .zero)
        interaction.press(id: replacement, point: .zero, timestamp: 1 + NSEvent.doubleClickInterval / 2,
                          clickCount: 2, sizeAction: .restoreCustom)
        XCTAssertEqual(focuses, [original])
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.0, original)
        XCTAssertEqual(actions.first?.1, .fit)
        interaction.press(id: original, point: .zero, timestamp: 3, clickCount: 1, sizeAction: nil)
        interaction.pointer(.leftMouseUp, at: .zero)
        interaction.press(id: replacement, point: .zero, timestamp: 3 + NSEvent.doubleClickInterval / 2,
                          clickCount: 2, sizeAction: .fit)
        XCTAssertEqual(actions.count, 1, "A fitted window without saved custom size must stay fitted")
        XCTAssertEqual(focuses.last, original)
    }

    func testTabDragCommitsOnlyOnValidDropAndEscapeOrChangedPlanCancels() throws {
        let (store, service, tracker, manager, _, assignments) = try fixture()
        defer { service.stop(); tracker.stop(); try? FileManager.default.removeItem(at: store.supportDirectory) }
        var config = store.loadConfiguration()
        config.profiles[0].zones[0].frame = NormalizedFrame(x: 0.25, y: 0, width: 0.75, height: 1)
        config.profiles[0].zones.append(Zone(id: .left, name: "Left",
            frame: NormalizedFrame(x: 0, y: 0, width: 0.25, height: 1), windowPresentation: .tabs))
        XCTAssertTrue(store.saveConfiguration(config))
        manager.reloadProfiles()
        service.reconcile()
        let id = assignments[2].id
        var plan = try XCTUnwrap(service.tabDragPlan(assignmentID: id))
        XCTAssertFalse(plan.isFitted)
        XCTAssertEqual(plan.destinations.count, 1)
        XCTAssertEqual(plan.destinations.first?.landingFrame.size, CGSize(width: 1600, height: 944))
        let initialBytes = try Data(contentsOf: store.workspaceURL)
        var actions: [(UUID, ZoneTabAction)] = []
        var preview: ZoneTabDragPlan?
        let interaction = ZoneTabInteractionController(focus: { _ in }, performAction: { actions.append(($0, $1)) },
            prepareDrag: { candidate in candidate == id ? plan : nil }, preview: { preview = $0; _ = $1 })
        let origin = CGPoint(x: 1200, y: 950), drop = CGPoint(x: 100, y: 600)
        interaction.press(id: id, point: origin, timestamp: 1, clickCount: 1, sizeAction: .fit)
        interaction.pointer(.leftMouseDragged, at: CGPoint(x: 1202, y: 950))
        XCTAssertNil(preview)
        interaction.pointer(.leftMouseDragged, at: drop)
        XCTAssertEqual(preview, plan)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.workspaceURL), initialBytes, "Preview must be read-only")
        interaction.pointer(.leftMouseUp, at: drop)
        XCTAssertNil(preview)
        XCTAssertEqual(actions.first?.0, id)
        XCTAssertEqual(actions.first?.1, .move(.left))
        for cancel in [true, false] {
            interaction.press(id: id, point: origin, timestamp: 3, clickCount: 1, sizeAction: .fit)
            interaction.pointer(.leftMouseDragged, at: drop)
            if cancel { XCTAssertTrue(interaction.cancel()) } else { plan.profileID = "changed" }
            interaction.pointer(.leftMouseUp, at: drop)
            XCTAssertEqual(actions.count, 1)
            XCTAssertNil(preview)
        }
        interaction.press(id: id, point: origin, timestamp: 5, clickCount: 1, sizeAction: .fit)
        interaction.pointer(.leftMouseDragged, at: drop)
        interaction.pointer(.leftMouseUp, at: CGPoint(x: 1200, y: 950))
        XCTAssertEqual(actions.count, 1, "Dropping outside a destination must cancel")
    }

    func testTabDragOverlappingZonesRequireAnExplicitTarget() {
        let frame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let destinations = [ZoneID.left, .right].map { id in
            ZoneTabDragDestination(zone: Zone(id: id, name: id.rawValue, frame: .full), zoneFrame: frame,
                landingFrame: CGRect(x: 200, y: 500, width: 500, height: 300))
        }
        let plan = ZoneTabDragPlan(assignmentID: UUID(), windowID: .quartz(processIdentifier: 42, windowNumber: 1),
            profileID: "test", displays: DisplaySnapshot(displays: []), destinations: destinations, isFitted: false)
        XCTAssertNil(plan.destination(at: CGPoint(x: 500, y: 700)))
        let markers = HotZoneResolver().dropTargets(for: destinations.map { ZoneFrame(zoneID: $0.zone.id, frame: $0.zoneFrame) })
        for marker in markers {
            let point = CGPoint(x: marker.frame.midX, y: marker.frame.midY)
            XCTAssertEqual(plan.destination(at: point), marker.zoneID)
            let targets = plan.overlayTargets(at: point)
            XCTAssertEqual(targets.filter { $0.landingFrame != nil }.count, 1)
            XCTAssertEqual(targets.first { $0.zoneID == marker.zoneID }?.landingFrame, destinations[0].landingFrame)
            XCTAssertTrue(targets.allSatisfy(\.preservesCustomSize))
        }
    }

    func testCloseUsesExactWindowWithoutFocusingIt() async throws {
        let access = TabCloseAccess()
        let controller = WindowController(closeAccess: access)
        let window = managedWindow(cgWindowID: 42, observedOrder: 0)
        let completed = expectation(description: "close request")
        controller.close(window) { accepted in XCTAssertTrue(accepted); completed.fulfill() }
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertTrue(access.matches(window.element))
    }

    func testNativeTabDragPreviewCompositing() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in native preview fixture.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let appKitFrame = CGRect(x: screen.frame.minX + 40, y: screen.frame.minY + 60, width: 800, height: 600)
        let quartz = CGRect(x: appKitFrame.minX, y: screen.frame.maxY - appKitFrame.maxY, width: 800, height: 600)
        let backdrop = NSWindow(contentRect: appKitFrame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        backdrop.backgroundColor = .systemGreen
        backdrop.orderFrontRegardless()
        let known = Set(NSApp.windows.map(\.windowNumber))
        let overlay = HotZoneOverlayController()
        defer { overlay.hide(); backdrop.close() }
        let zone = quartz.insetBy(dx: 30, dy: 30)
        let landing = CGRect(x: zone.minX + 140, y: zone.maxY - 200, width: 460, height: 200)
        let target = HotZoneTarget(zoneID: .left, name: "Left", zoneFrame: .full,
            previewFrame: zone, frame: CGRect(x: zone.midX - 140, y: zone.minY + 70, width: 280, height: 84),
            isMaximizeTargetActive: false, isMembershipActive: true, landingFrame: landing, preservesCustomSize: true)
        overlay.show(targets: [target], coordinateDisplayFrame: quartz, windowFrame: appKitFrame)
        try await Task.sleep(for: .milliseconds(150))
        let panel = try XCTUnwrap(NSApp.windows.first { !known.contains($0.windowNumber) && $0.level == .statusBar })
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.ignoresMouseEvents)
        let host = try XCTUnwrap(panel.contentView)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: bitmap.pixelsWide - 1, y: 0),
                      CGPoint(x: 0, y: bitmap.pixelsHigh - 1), CGPoint(x: bitmap.pixelsWide - 1, y: bitmap.pixelsHigh - 1)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: Int(point.x), y: Int(point.y))).alphaComponent, 0.01)
        }
        let image = NSImage(size: appKitFrame.size)
        image.lockFocus()
        NSColor.systemGreen.setFill()
        CGRect(origin: .zero, size: appKitFrame.size).fill()
        let capturedImage = NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: appKitFrame.size)
        capturedImage.draw(in: CGRect(origin: .zero, size: appKitFrame.size), from: .zero, operation: .sourceOver, fraction: 1)
        let fillAlpha = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)).alphaComponent
        XCTAssertGreaterThan(fillAlpha, 0.01)
        XCTAssertLessThan(fillAlpha, 0.1, "The zone highlight must remain translucent")
        image.unlockFocus()
        let rendered = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(rendered.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "/tmp/zonal-tab-drag-preview-runtime.png"))
        let capture = try await FixtureWindowCapture.image(windows: [backdrop, panel], on: screen, rect: quartz)
        try XCTUnwrap(capture.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "/tmp/zonal-tab-drag-preview-desktop.png"))
    }

    func testMoveMenuKeepsFrameBehindWindowWhileTracking() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in native menu ordering fixture.")
        }
        let panel = ZoneTabController.makePanel()
        let native = NSWindow(contentRect: CGRect(x: 100, y: 140, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        native.isReleasedWhenClosed = false
        defer { panel.close(); native.close() }
        panel.setFrame(CGRect(x: 90, y: 90, width: 420, height: 380), display: false)
        let button = ZoneTabNativeButton(frame: CGRect(x: 10, y: 10, width: 180, height: 24))
        button.assignmentID = UUID()
        button.zoneID = .main
        button.destinations = [Zone(id: .main, name: "Main", frame: .full),
                               Zone(id: .left, name: "Left", frame: .full)]
        var focused = false
        button.focus = { _ in focused = true }
        panel.contentView?.addSubview(button)
        native.orderFrontRegardless()
        for controlClick in [false, true] {
            panel.order(.below, relativeTo: native.windowNumber)
            try await Task.sleep(for: .milliseconds(100))
            let observer = ZoneTabMenuTrackingObserver {
                let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] ?? []
                let ids = rows.compactMap { $0[kCGWindowNumber as String] as? Int }
                let frameIndex = try XCTUnwrap(ids.firstIndex(of: panel.windowNumber))
                let nativeIndex = try XCTUnwrap(ids.firstIndex(of: native.windowNumber))
                XCTAssertGreaterThan(frameIndex, nativeIndex, "The open menu must not raise its backing frame")
            }
            NotificationCenter.default.addObserver(observer, selector: #selector(ZoneTabMenuTrackingObserver.began(_:)),
                name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(observer); observer.timer?.invalidate() }
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: controlClick ? .leftMouseDown : .rightMouseDown,
                location: CGPoint(x: 50, y: 20), modifierFlags: controlClick ? [.control] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if controlClick { button.mouseDown(with: event) } else { button.rightMouseDown(with: event) }
            XCTAssertTrue(observer.sampled, "Sample the frame during actual menu tracking")
            XCTAssertFalse(focused)
        }
    }

    func testMouseDownCommitsExactTabBeforeRecencyReordering() {
        let first = UUID(), second = UUID()
        let button = ZoneTabNativeButton()
        button.assignmentID = first
        var chosen: [UUID] = []
        button.focus = { id in chosen.append(id); button.assignmentID = second }
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        XCTAssertTrue(button.acceptsFirstMouse(for: event), "An inactive tab panel must accept the first click")
        button.mouseDown(with: event)
        XCTAssertEqual(chosen, [first])
        XCTAssertFalse(button.acceptsFirstResponder)
    }

    func testTabClickCannotCancelItsOwnFocusRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = PersistenceStore(supportDirectory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = ProfileManager(store: store)
        let registry = WindowRegistry()
        let controller = WindowController()
        let workspace = WorkspaceStateService(profileManager: manager, layoutEngine: LayoutEngine(),
            windowRegistry: registry, windowTracker: WindowTracker(registry: registry),
            windowController: controller, store: store)
        let observer = WindowMovementObserver(profileManager: manager, layoutEngine: LayoutEngine(),
            windowRegistry: registry, windowController: controller, workspaceState: workspace,
            overlayController: HotZoneOverlayController(), store: store)
        var pendingFocus = true
        var cancellations = 0
        observer.onMouseDown = { pendingFocus = false; cancellations += 1 }
        let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
            mouseCursorPosition: CGPoint(x: -100_000, y: -100_000), mouseButton: .left))
        let button = ZoneTabNativeButton()
        button.assignmentID = UUID()
        button.focus = { _ in pendingFocus = true }
        let click = try XCTUnwrap(NSEvent(cgEvent: event))
        _ = observer.handleFromEventTap(type: .leftMouseDown, event: event)
        XCTAssertFalse(pendingFocus, "Cancel the earlier request before AppKit receives this click")
        button.mouseDown(with: click)
        await Task.yield()
        XCTAssertTrue(pendingFocus, "The deferred gesture lookup must not cancel the tab's new request")
        XCTAssertEqual(cancellations, 1)
        _ = observer.handleFromEventTap(type: .leftMouseDown, event: event)
        XCTAssertFalse(pendingFocus, "A later click must still interrupt pending focus")
        await Task.yield()
    }

    func testTabHitTargetsFollowRecencyReordering() async throws {
        for fitted in [true, false] {
            let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 30, width: 700, height: 600), edge: .bottom)
            let original = (1...3).map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
            var model = ZoneTabSnapshot(zoneID: .main, edge: .bottom, layout: layout, items: original,
                                        hasFittedWindows: fitted)
            let panel = ZoneTabController.makePanel()
            defer { panel.close() }
            panel.isReleasedWhenClosed = false
            panel.setFrame(CGRect(origin: CGPoint(x: 50, y: 50), size: model.panelFrame().size), display: false)
            let host = NSHostingView(rootView: ZoneTabStripView(snapshot: model, focus: { _ in }))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderFrontRegardless()
            func buttons(_ view: NSView) -> [ZoneTabNativeButton] {
                if let button = view as? ZoneTabNativeButton { return [button] }
                return view.subviews.flatMap(buttons)
            }
            for order in [[0, 1, 2], [1, 0, 2], [0, 1, 2], [1, 0, 2]] {
                model.items = order.map { original[$0] }
                host.rootView = ZoneTabStripView(snapshot: model, focus: { _ in })
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                host.wantsLayer = true
                host.layer?.backgroundColor = NSColor.clear.cgColor
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                for button in buttons(host) {
                    let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host.superview)
                    let hit = host.hitTest(point)
                    // Global WindowServer hit regions need an isolated native run;
                    // parallel test windows can reorder between its two queries.
                    if ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" {
                        let screenPoint = panel.convertPoint(toScreen: button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil))
                        let rows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
                        let ids = rows.compactMap { $0[kCGWindowNumber as String] as? Int }
                        let index = try XCTUnwrap(ids.firstIndex(of: panel.windowNumber))
                        // Ignore unrelated windows above the fixture, including a locked test host.
                        let above = index > 0 ? ids[index - 1] : 0
                        XCTAssertEqual(NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: above), panel.windowNumber,
                            "WindowServer must route the whole tab to its panel")
                    }
                    XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true,
                        "fitted=\(fitted) order=\(order) frame=\(button.convert(button.bounds, to: host)) hit=\(String(describing: hit))")
                }
                XCTAssertEqual(buttons(host).count, 3)
            }
        }
    }
}

@MainActor
private final class ZoneTabMenuTrackingObserver: NSObject {
    var sampled = false
    var timer: Timer?
    private var menu: NSMenu?
    private let check: () throws -> Void

    init(check: @escaping () throws -> Void) { self.check = check }

    @objc func began(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        self.menu = menu
        let timer = Timer(timeInterval: 0.1, target: self, selector: #selector(sample), userInfo: nil, repeats: false)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    @objc private func sample() {
        sampled = true
        do { try check() } catch { XCTFail("Menu ordering sample failed: \(error)") }
        menu?.cancelTracking()
        menu = nil
    }
}

private final class TabCloseAccess: AXCloseAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var element: AXUIElement?
    func close(_ request: AXCloseRequest) -> Bool {
        lock.withLock { element = request.element }
        return true
    }
    func matches(_ candidate: AXUIElement) -> Bool {
        lock.withLock { element.map { CFEqual($0, candidate) } ?? false }
    }
}
