import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testNarrowMirroredStripKeepsATabAndAnOverflowTarget() throws {
        for width: CGFloat in [96, 104, 120, 144, 180, 240, 320] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 300)
            let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
            let layout = ZoneTabLayout(zoneFrame: frame, edge: .top, topOf: display)
            let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item], showsClock: true,
               hostsStatusItems: true, statusDisplayFrame: frame, showsNativeMenuItems: true)
            let tabs = try XCTUnwrap(model.presentationParts().last)
            let slot = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
            let region = CGRect(x: 0, y: 0, width: 32, height: 24)
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(CGRect(x: 8, y: 4, width: 16, height: 16))
            let icon = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: region, target: nil, owner: nil, label: "Fixture",
                glyph: try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(ctx.makeImage()), frame: region, band: region, isolated: true)))
            let mirror = NativeMenuMirror(items: [frame: [icon]])
            let panel = ZoneTabController.makePanel()
            let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: tabs, focus: { _ in }, nativeMenuMirror: mirror))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(CGRect(origin: .zero, size: tabs.panelFrame().size), display: false)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            defer { panel.orderOut(nil) }
            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            let all = views(host)
            let tabWidths = all.compactMap { ($0 as? ZoneTabNativeButton)?.visibleRect.width }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(tabWidths.first), 24, "width \(width)")
            let mirrors = all.compactMap { $0 as? NativeMenuMirrorButton }
            let overflow = all.compactMap { $0 as? SystemControlNativeButton }
            XCTAssertEqual(mirrors.count + overflow.flatMap(\.mirroredOverflow).count, 1, "width \(width)")
            if width <= 104 {
                XCTAssertEqual(overflow.count, 1)
                XCTAssertNotNil(overflow.first?.overflowDate)
            }
        }
    }

    func testNativeWallpaperShadeMatchesOneDesktopLayerOnTheDisplay() {
        let display = CGRect(x: -5120, y: 120, width: 5120, height: 1440)
        let frame = CGRect(x: -5120, y: 120, width: 5120, height: 122)
        let shade = ZoneTabVisibleWindow(key: .init(pid: 400, number: 12), frame: frame,
            level: ZoneTabMenuBarOrdering.wallpaperShadeLevel, ownerName: "Window Server")
        var applicationWindow = shade
        applicationWindow.ownerName = "Application"
        let ordering = ZoneTabMenuBarOrdering()
        XCTAssertEqual(ordering.wallpaperShade(on: display, visible: [applicationWindow, shade]), frame)
        XCTAssertNil(ordering.wallpaperShade(on: display, visible: [shade, shade]))
        XCTAssertNil(ordering.wallpaperShade(on: display.offsetBy(dx: 5120, dy: 0), visible: [shade]))
    }

    func testFocusedFullScreenKeepsOnlyConfirmedSeparateDisplaysAvailableForTabs() {
        let first = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let above = CGRect(x: -100, y: -800, width: 1600, height: 800)
        let screens = DisplaySnapshot(displays: [
            .init(id: 1, frame: first, visibleFrame: first, scale: 1),
            .init(id: 2, frame: above, visibleFrame: above, scale: 2)
        ])
        XCTAssertEqual(ZoneTabGroupPolicy.displaysOutsideFullScreen(first, in: screens), [2])
        XCTAssertEqual(ZoneTabGroupPolicy.displaysOutsideFullScreen(above, in: screens), [1])
        XCTAssertTrue(ZoneTabGroupPolicy.displaysOutsideFullScreen(nil, in: screens).isEmpty)
        XCTAssertTrue(ZoneTabGroupPolicy.displaysOutsideFullScreen(first.union(above), in: screens).isEmpty)
        var mirrored = screens
        mirrored.displays[1].frame = first
        XCTAssertTrue(ZoneTabGroupPolicy.displaysOutsideFullScreen(first, in: mirrored).isEmpty)
    }

    func testNativeMenuGapLayoutSurvivesVerticalAnimationOnly() {
        let display = CGRect(x: -800, y: 20, width: 800, height: 600)
        let row = CGRect(x: -800, y: 20, width: 800, height: 32)
        let settled = ZoneTabMenuBarGeometry(appPID: 1, agentPID: 2, rows: [display: row])
        let sliding = ZoneTabMenuBarGeometry(appPID: 1, agentPID: 2, rows: [display: row.offsetBy(dx: 0, dy: -8)])
        XCTAssertTrue(sliding.hasSameHorizontalLayout(as: settled, on: display))
        XCTAssertFalse(ZoneTabMenuBarGeometry(appPID: 3, agentPID: 2, rows: [display: row]).hasSameHorizontalLayout(as: settled, on: display))
        XCTAssertFalse(ZoneTabMenuBarGeometry(appPID: 1, agentPID: 2, rows: [display: .null]).hasSameHorizontalLayout(as: settled, on: display))
        XCTAssertFalse(ZoneTabMenuBarGeometry(appPID: 1, agentPID: 2, rows: [display: row.insetBy(dx: 4, dy: 0)])
            .hasSameHorizontalLayout(as: settled, on: display))
    }

    func testReclaimedTopStripUsesNotchSidesAndSafeWindowPlacement() throws {
        let screen = CGRect(x: -1500, y: 120, width: 1500, height: 980)
        let left = CGRect(x: -1500, y: 120, width: 660, height: 38)
        let right = CGRect(x: -660, y: 120, width: 660, height: 38)
        let display = DisplaySnapshot.Display(id: 2, frame: screen, visibleFrame: screen, scale: 2,
            menuBarAutoHides: true, menuBarHeight: 24, notchAreas: [left, right], notchDepth: 38)
        let zone = display.placementFrame
        XCTAssertEqual(zone.minY, 158)
        for style in ZoneTabStyle.allCases {
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .top, style: style, topOf: display)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [], showsClock: true)
            let parts = model.presentationParts()
            let tabs = try XCTUnwrap(parts.first { $0.part == .menuBarTabs })
            let controls = try XCTUnwrap(parts.first { $0.part == .menuBarControls })
            XCTAssertTrue(left.contains(tabs.layout.stripFrame))
            XCTAssertTrue(right.contains(controls.layout.stripFrame))
            let bandBottom = style == .frame ? layout.windowFrame.minY : left.maxY
            XCTAssertEqual(tabs.layout.stripFrame.midY, (left.minY + bandBottom) / 2)
            XCTAssertEqual(controls.layout.stripFrame.midY, tabs.layout.stripFrame.midY)
            XCTAssertFalse(tabs.showsClock)
            XCTAssertTrue(controls.showsClock)
            let backing = try XCTUnwrap(parts.first { $0.part == .backing })
            let surface = try XCTUnwrap(backing.backingSurface)
            XCTAssertTrue(surface.contains(tabs.layout.stripFrame.union(controls.layout.stripFrame)))
            XCTAssertEqual(surface.maxY, style == .frame ? zone.maxY : left.maxY)
            XCTAssertNil(tabs.backingSurface)
            XCTAssertNil(controls.backingSurface)
            XCTAssertEqual(layout.windowFrame.minY, zone.minY + (style == .shelf ? 4 : 0))
            XCTAssertLessThan(layout.windowFrame.minY, ZoneTabLayout(zoneFrame: zone, edge: .top, style: style).windowFrame.minY)
            XCTAssertEqual(layout.windowFrame.maxY, ZoneTabLayout(zoneFrame: zone, edge: .top, style: style).windowFrame.maxY)
            XCTAssertEqual(tabs.panelFrame().minY, screen.minY)
            XCTAssertTrue(left.contains(tabs.panelFrame()))
        }
        let rightZone = CGRect(x: -640, y: zone.minY, width: 640, height: zone.height)
        let rightLayout = ZoneTabLayout(zoneFrame: rightZone, edge: .top, topOf: display)
        XCTAssertEqual(rightLayout.menuBarSpace?.tabs.minX, rightZone.minX)
        XCTAssertNil(rightLayout.menuBarSpace?.controls)
        let blocked = CGRect(x: -800, y: zone.minY, width: 100, height: zone.height)
        XCTAssertNil(ZoneTabLayout(zoneFrame: blocked, edge: .top, topOf: display).menuBarSpace)
        XCTAssertNil(ZoneTabLayout(zoneFrame: zone, edge: .bottom, topOf: display).menuBarSpace)
        var shown = display
        shown.menuBarAutoHides = false
        XCTAssertNil(ZoneTabLayout(zoneFrame: zone, edge: .top, topOf: shown).menuBarSpace)
        var flat = display
        flat.notchDepth = 0
        let flatLayout = ZoneTabLayout(zoneFrame: flat.placementFrame, edge: .top, topOf: flat)
        let flatModel = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: flatLayout, items: [], showsClock: true)
        let combined = try XCTUnwrap(flatModel.presentationParts().last)
        XCTAssertEqual(flatModel.presentationParts().map(\.part), [.backing, .menuBarTabs])
        XCTAssertTrue(combined.showsClock)
        XCTAssertEqual(combined.layout.stripFrame, CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 32))
        XCTAssertTrue(try XCTUnwrap(flatModel.presentationParts().first?.backingSurface).contains(combined.layout.stripFrame))

        let unevenZone = CGRect(x: -970, y: zone.minY, width: 720, height: zone.height)
        let uneven = ZoneTabLayout(zoneFrame: unevenZone, edge: .top, topOf: display)
        var tabsOnly = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: uneven, items: [],
                                       systemControls: .init(isEnabled: true, items: []))
        XCTAssertEqual(tabsOnly.presentationParts().first { $0.part == .menuBarTabs }?.layout.stripFrame.minX, right.minX)
        tabsOnly.showsClock = true
        XCTAssertEqual(tabsOnly.presentationParts().first { $0.part == .menuBarTabs }?.layout.stripFrame.minX, unevenZone.minX)
    }

    func testReclaimedFrameOnlyExtendsBelowNotchWhenTabRowAndBorderNeedMoreHeight() {
        let displayFrame = CGRect(x: 180, y: -200, width: 1200, height: 700)
        let notchDepth: CGFloat = 32
        let display = DisplaySnapshot.Display(id: 1, frame: displayFrame, visibleFrame: displayFrame, scale: 2,
            menuBarAutoHides: true, menuBarHeight: 24, notchAreas: [
                CGRect(x: 180, y: -200, width: 525, height: notchDepth),
                CGRect(x: 855, y: -200, width: 525, height: notchDepth)
            ], notchDepth: notchDepth)
        let zone = display.placementFrame
        for (border, extraHeight) in [(0.0, 0.0), (7, 0), (8, 0), (9, 1), (20, 12)] {
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .top, borderWidth: border, topOf: display)
            XCTAssertEqual(layout.windowFrame.minY, zone.minY + extraHeight, "Border width \(border)")
            XCTAssertEqual(layout.menuBarSpace?.band.height, notchDepth)
        }
    }

    func testNotchPanelsRiseAboveOnlyTheHiddenStripAndYieldToVisibleMenuBar() {
        let display = CGRect(x: 100, y: 200, width: 1500, height: 1000)
        let frame = CGRect(x: 100, y: 200, width: 1500, height: 38)
        let status = Int(CGWindowLevelForKey(.statusWindow))
        let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
        let strip = ZoneTabVisibleWindow(key: .init(pid: 1, number: 1), frame: frame,
                                         level: status, ownerName: "MenuBarAgent")
        let visibleBar = ZoneTabVisibleWindow(key: .init(pid: 1, number: 2), frame: frame, level: menu)
        let dismissing = ZoneTabVisibleWindow(key: .init(pid: 1, number: 3), frame: frame.offsetBy(dx: 0, dy: -36), level: menu)
        let policy = ZoneTabMenuBarOrdering()
        XCTAssertEqual(policy.row(on: display, visible: [strip]), .status(frame))
        XCTAssertEqual(policy.row(on: display, visible: [strip, visibleBar]), .menu(frame))
        XCTAssertEqual(policy.row(on: display, visible: [strip, dismissing]), .menu(dismissing.frame))
        XCTAssertEqual(policy.row(on: display.offsetBy(dx: display.width, dy: 0), visible: [strip]), .absent)
        var conflicting = strip
        conflicting.frame.origin.y -= 2
        XCTAssertEqual(policy.row(on: display, visible: [strip, conflicting]), .ambiguous)
        XCTAssertEqual(policy.row(on: display, visible: [strip, conflicting, visibleBar]), .ambiguous)
        XCTAssertEqual(policy.visibleMenuRow(on: display, visible: [strip, dismissing]), dismissing.frame)
        XCTAssertEqual(policy.visibleMenuRow(on: display, visible: [visibleBar, dismissing]), .null)
    }

    func testVerifiedTabGapsReserveFullNativeHitAreas() throws {
        let frame = CGRect(x: -360, y: 120, width: 360, height: 300)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                            scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: frame, edge: .top, topOf: display)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [])
        let tabs = try XCTUnwrap(model.presentationParts().last)
        let occupied = [CGRect(x: -360, y: 120, width: 110.5, height: 24),
                        CGRect(x: -260, y: 120, width: 36, height: 24),
                        CGRect(x: -110.5, y: 120, width: 45, height: 24),
                        CGRect(x: -40, y: 154, width: 40, height: 24)]
        let parts = tabs.partsAroundNativeMenu(row: tabs.panelFrame(), occupied: occupied)
        XCTAssertEqual(parts.map { $0.panelFrame() }, [
            tabs.panelFrame(),
            CGRect(x: -224, y: 120, width: 113, height: 32),
            CGRect(x: -65, y: 120, width: 25, height: 32)
        ])
        XCTAssertEqual(parts.map(\.menuBarGapIndex), [0, 1, 2])
        XCTAssertEqual(parts.map(\.yieldsToNativeMenu), [true, false, false])
        XCTAssertTrue(parts.allSatisfy { $0.layout == tabs.layout })
        let fallback = try XCTUnwrap(tabs.partsAroundNativeMenu(row: tabs.panelFrame(), occupied: nil).first)
        XCTAssertTrue(fallback.yieldsToNativeMenu)
        XCTAssertEqual(fallback.panelFrame(), tabs.panelFrame())
        XCTAssertEqual(fallback.menuBarGapIndex, tabs.menuBarGapIndex)
        XCTAssertTrue(tabs.partsAroundNativeMenu(row: tabs.panelFrame(), occupied: []).allSatisfy(\.yieldsToNativeMenu))
        XCTAssertTrue(tabs.partsAroundNativeMenu(row: tabs.panelFrame(), occupied: [frame]).allSatisfy(\.yieldsToNativeMenu))
    }

    func testVerifiedTabGapsKeepFlatTabGeometryAndSeparatesTheBacking() throws {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen,
                                            scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: screen.insetBy(dx: 8, dy: 8), edge: .top, topOf: display)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [], showsClock: true)
        let parts = model.presentationParts()
        XCTAssertEqual(parts.map(\.part), [.backing, .menuBarTabs])
        let backing = try XCTUnwrap(parts.first)
        let tabs = try XCTUnwrap(parts.last)
        XCTAssertEqual(backing.backingSurface, model.layout.zoneFrame)
        XCTAssertEqual(backing.panelFrame(), model.layout.zoneFrame.insetBy(dx: -12, dy: -12))
        XCTAssertEqual(tabs.layout, backing.layout)
        XCTAssertEqual(tabs.panelFrame(), tabs.layout.stripFrame)
        XCTAssertNil(tabs.backingSurface)
        XCTAssertTrue(tabs.showsClock)
    }

    func testHiddenMenuStripsClearOnlyFittedShadowsAcrossInterleavedZoneWindows() throws {
        let frame = CGRect(x: 0, y: 0, width: 1200, height: 700)
        let policy = ZoneTabVisibilityPolicy()
        for notched in [false, true] {
            let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame, scale: 2,
                menuBarAutoHides: true, menuBarHeight: 24, notchAreas: notched ? [
                    CGRect(x: 0, y: 0, width: 525, height: 38), CGRect(x: 675, y: 0, width: 525, height: 38)
                ] : nil, notchDepth: notched ? 38 : nil)
            let zone = CGRect(x: 200, y: notched ? 38 : 8, width: 992, height: 640)
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .top, borderWidth: 0, topOf: display)
            let items = [1, 2].map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items, showsClock: true)
            let parts = model.presentationParts()
            XCTAssertEqual(parts.count, notched ? 3 : 2)
            let backing = try XCTUnwrap(parts.first { $0.part == .backing })
            let front = ZoneTabVisibleWindow(key: .init(pid: 42, number: 1), frame: layout.windowFrame)
            let older = ZoneTabVisibleWindow(key: .init(pid: 42, number: 2), frame: layout.windowFrame)
            // Eight points of spacing leave the adjacent window inside only the backing's shadow margin.
            let neighbor = ZoneTabVisibleWindow(key: .init(pid: 43, number: 3),
                frame: CGRect(x: 8, y: 40, width: 184, height: 600))
            XCTAssertTrue(neighbor.frame.intersects(backing.panelFrame()))
            let background = ZoneTabVisibleWindow(key: .init(pid: 44, number: 4), frame: backing.panelFrame())
            for strip in parts where strip.part.isInMenuBar {
                XCTAssertFalse(neighbor.frame.intersects(strip.panelFrame()))
                let panel = ZoneTabVisibleWindow(key: .init(pid: 44, number: 5), frame: strip.panelFrame())
                let ignored: Set<UInt32> = [4, 5]
                for (rows, lowerAnchor) in [([front, background, neighbor, older, panel], front),
                                         ([neighbor, front, older, panel, background], older),
                                         ([older, panel, background, neighbor, front], older)] {
                    for part in [backing, strip] {
                        let target = try XCTUnwrap(policy.target(for: part, visible: rows))
                        XCTAssertEqual(policy.panelOrder(for: part, visible: rows, target: target, dragged: nil,
                            ignoredWindowIDs: ignored, menuBarLevel: nil),
                            part.part == .backing ? .below(lowerAnchor.key) : .above(target))
                    }
                }
                func correct(_ rows: [ZoneTabVisibleWindow], dragged: OutlineWindowKey? = nil) -> Bool {
                    policy.stripIsCorrect(for: strip, panelID: 5, anchor: front.key,
                        visible: rows, ignoredWindowIDs: ignored, dragged: dragged)
                }
                XCTAssertFalse(correct([front, background, neighbor, older, panel]))
                XCTAssertFalse(correct([front, panel, background, neighbor, older]))
                XCTAssertTrue(correct([panel, neighbor, front, background, older]))
                XCTAssertFalse(correct([panel, neighbor, front, background, older], dragged: neighbor.key))
                var overlap = neighbor
                overlap.frame = strip.panelFrame().insetBy(dx: 20, dy: 2)
                XCTAssertFalse(correct([panel, overlap, front, background, older]))
                XCTAssertTrue(correct([overlap, panel, front, background, older]))
                var wrongLevel = panel
                wrongLevel.level = 1
                XCTAssertFalse(correct([wrongLevel, front, background, older]))
            }
        }
    }

    func testNotchPanelOrderingYieldsToDragAndReturnsToTheFittedBackingAnchor() throws {
        let frame = CGRect(x: 0, y: 0, width: 1200, height: 700)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame, scale: 2,
            menuBarAutoHides: true, menuBarHeight: 24, notchAreas: [
                CGRect(x: 0, y: 0, width: 525, height: 38), CGRect(x: 675, y: 0, width: 525, height: 38)
            ], notchDepth: 38)
        let layout = ZoneTabLayout(zoneFrame: display.placementFrame, edge: .top, topOf: display)
        let items = (1...3).map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items)
        let tabs = try XCTUnwrap(model.presentationParts().first { $0.part == .menuBarTabs })
        let windows = try items.map { item in
            ZoneTabVisibleWindow(key: .init(pid: try XCTUnwrap(item.identity.processIdentifier),
                                          number: try XCTUnwrap(item.identity.cgWindowID)), frame: layout.windowFrame)
        }
        var custom = windows[0]
        custom.frame = custom.frame.insetBy(dx: 50, dy: 20)
        let fitted = windows[1]
        let olderFitted = windows[2]
        var drag = ZoneTabVisibleWindow(key: .init(pid: 5, number: 90),
                                        frame: CGRect(x: 50, y: 6, width: 350, height: 300))
        let policy = ZoneTabVisibilityPolicy()
        let elevated = Int(CGWindowLevelForKey(.statusWindow)) + 1
        func order(visible: [ZoneTabVisibleWindow], dragged: ZoneTabVisibleWindow? = nil,
                   level: Int?) -> ZoneTabVisibilityPolicy.PanelOrder {
            let target = policy.target(for: tabs, visible: visible)!
            return policy.panelOrder(for: tabs, visible: visible, target: target, dragged: dragged,
                                     ignoredWindowIDs: [], menuBarLevel: level)
        }
        XCTAssertEqual(order(visible: [custom, fitted, olderFitted], level: elevated), .raised(elevated))
        XCTAssertEqual(order(visible: [custom, fitted, olderFitted, drag], dragged: drag, level: elevated), .below(drag.key))
        drag.frame.origin.x = 700
        XCTAssertEqual(order(visible: [custom, fitted, olderFitted, drag], dragged: drag, level: elevated), .raised(elevated))
        XCTAssertEqual(order(visible: [custom, fitted, olderFitted], level: nil), .above(fitted.key))
        XCTAssertEqual(order(visible: [drag, fitted, olderFitted], dragged: drag, level: nil), .above(fitted.key))
        XCTAssertEqual(order(visible: [fitted, olderFitted], dragged: fitted, level: nil), .above(olderFitted.key))
        XCTAssertEqual(order(visible: [fitted], dragged: fitted, level: nil), .below(fitted.key))
    }

    func testReclaimedStripNeverCoversStaleFitsCustomWindowsOrUnverifiedMenuGaps() throws {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
            scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let item = switcherItem(assignmentID: UUID(), windowID: 17, zoneID: .main)
        let key = OutlineWindowKey(pid: try XCTUnwrap(item.identity.processIdentifier), number: 17)
        for style in [ZoneTabStyle.frame, .shelf] {
            let layout = ZoneTabLayout(zoneFrame: frame, edge: .top, style: style, topOf: display)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item],
                fittedWindowIDs: [.quartz(processIdentifier: key.pid, windowNumber: key.number)])
            var strip = try XCTUnwrap(model.presentationParts().last)
            func order(_ rect: CGRect, level: Int = 0) -> ZoneTabVisibilityPolicy.PanelOrder {
                ZoneTabVisibilityPolicy().panelOrder(for: strip,
                    visible: [.init(key: key, frame: rect, level: level)], target: key,
                    dragged: nil, ignoredWindowIDs: [], menuBarLevel: nil)
            }
            XCTAssertEqual(order(layout.windowFrame), .above(key))
            XCTAssertEqual(order(layout.windowFrame, level: 1), .below(key))
            XCTAssertEqual(order(layout.windowFrame.offsetBy(dx: 0, dy: -10)), .below(key))
            XCTAssertEqual(order(layout.windowFrame.insetBy(dx: 16, dy: 8)), .below(key))
            strip.hasFittedWindows = false
            XCTAssertEqual(order(layout.windowFrame), .below(key))
            strip.hasFittedWindows = true
            strip.menuBarGap = strip.panelFrame().insetBy(dx: 30, dy: 0)
            XCTAssertFalse(strip.drawsStripSurface)
            XCTAssertEqual(order(layout.windowFrame), .below(key))
        }
    }

    func testNotchTabsUseFixedWidthAndScrollWithoutShiftingAlignment() throws {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 500)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen, scale: 2,
            menuBarAutoHides: true, menuBarHeight: 24,
            notchAreas: [CGRect(x: 0, y: 0, width: 525, height: 38), CGRect(x: 675, y: 4, width: 525, height: 31)],
            notchDepth: 38)
        let layout = ZoneTabLayout(zoneFrame: display.placementFrame, edge: .top, topOf: display)
        let items = ["Ardia", String(repeating: "Long title ", count: 30), "Finder", "Terminal", "Safari"]
            .enumerated().map { index, title in
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(index + 1), zoneID: .main)
            item.title = title
            return item
        }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items, showsClock: true,
                                    systemControls: .init(isEnabled: true, items: [.volume, .network]))
        let parts = model.presentationParts()
        let tabs = try XCTUnwrap(parts.first { $0.part == .menuBarTabs })
        let controls = try XCTUnwrap(parts.first { $0.part == .menuBarControls })
        var focusedAssignment: UUID?
        func host(for part: ZoneTabSnapshot) -> (NSPanel, ZoneTabHostingView) {
            let panel = ZoneTabController.makePanel()
            let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: part, focus: { focusedAssignment = $0 }))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(CGRect(origin: .zero, size: part.panelFrame().size), display: false)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            return (panel, host)
        }
        let (tabPanel, tabHost) = host(for: tabs)
        let (controlPanel, controlHost) = host(for: controls)
        defer { tabPanel.orderOut(nil); controlPanel.orderOut(nil) }

        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { views(in: $0) }
        }
        let buttons = views(in: tabHost).compactMap { $0 as? ZoneTabNativeButton }
        let byID = Dictionary(uniqueKeysWithValues: buttons.compactMap { button in
            button.assignmentID.map { ($0, button) }
        })
        let short = try XCTUnwrap(byID[items[0].assignmentID])
        let long = try XCTUnwrap(byID[items[1].assignmentID])
        XCTAssertEqual(short.bounds.width, 156, accuracy: 0.5)
        XCTAssertEqual(long.bounds.width, short.bounds.width, accuracy: 0.5)
        XCTAssertEqual(buttons.count, items.count)
        let strip = tabs.layout.stripFrame.offsetBy(dx: -tabs.panelFrame().minX, dy: -tabs.panelFrame().minY)
        XCTAssertEqual(short.convert(short.bounds, to: tabHost).minX, strip.minX + 10 + 24 + 4, accuracy: 0.5)
        let scroll = try XCTUnwrap(views(in: tabHost).compactMap { $0 as? NSScrollView }.first)
        let clip = scroll.contentView
        let lastItem = try XCTUnwrap(items.last)
        let last = try XCTUnwrap(byID[lastItem.assignmentID])
        XCTAssertGreaterThan(last.convert(last.bounds, to: tabHost).minX, strip.maxX)
        XCTAssertTrue(last.visibleRect.isEmpty)
        let clippedAnchor = try XCTUnwrap(last.contextMenuAnchor())
        let viewport = tabPanel.convertToScreen(clip.convert(clip.visibleRect, to: nil))
        XCTAssertEqual(clippedAnchor.x, viewport.midX, accuracy: 0.5)
        XCTAssertEqual(clippedAnchor.y, viewport.midY, accuracy: 0.5)
        XCTAssertTrue(last.accessibilityPerformPress())
        XCTAssertEqual(focusedAssignment, lastItem.assignmentID)
        let document = try XCTUnwrap(scroll.documentView)
        clip.scroll(to: CGPoint(x: document.frame.width - clip.bounds.width, y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
        XCTAssertLessThanOrEqual(last.convert(last.bounds, to: tabHost).maxX, strip.maxX - 10 + 0.5)
        let visibleAnchor = try XCTUnwrap(last.contextMenuAnchor())
        let visibleTab = tabPanel.convertToScreen(last.convert(last.visibleRect, to: nil))
        XCTAssertEqual(visibleAnchor.x, visibleTab.midX, accuracy: 0.5)
        XCTAssertNotEqual(visibleAnchor, clippedAnchor)
        let top = CGPoint(x: last.convert(last.visibleRect, to: tabHost).midX, y: 0.5)
        let topHit = tabHost.hitTest(tabHost.convert(top, to: tabHost.superview))
        let centerHit = tabHost.hitTest(tabHost.convert(CGPoint(x: top.x, y: 15), to: tabHost.superview))
        XCTAssertTrue(centerHit === last)
        XCTAssertTrue(topHit === last,
                      "The top edge must follow the scrolled tab, not the initial offset")
        let controlViews = views(in: controlHost).filter { $0 is SystemControlNativeButton || $0 is ZoneTabClockField }
        XCTAssertEqual(controlViews.count, 3)
        let clock = try XCTUnwrap(controlViews.compactMap { $0 as? ZoneTabClockField }.first)
        XCTAssertTrue(clock.stringValue.contains("  "), "The notch clock has room for the date and time")
        let expectedCenter = layout.windowFrame.minY / 2
        for view in controlViews {
            let center = view.convert(view.bounds, to: controlHost).midY + controls.panelFrame().minY
            XCTAssertEqual(center, expectedCenter, accuracy: 1 / controlPanel.backingScaleFactor,
                           String(describing: type(of: view)))
        }
        for button in buttons {
            let center = button.convert(button.bounds, to: tabHost).midY + tabs.panelFrame().minY
            XCTAssertEqual(center, expectedCenter, accuracy: 0.5)
        }
        var narrowControls = controls
        let fullTextWidth = (clock.stringValue as NSString).size(withAttributes: [.font: SystemControlImages.font]).width
        narrowControls.layout.stripFrame.size.width = fullTextWidth + 44
        let (narrowPanel, narrowHost) = host(for: narrowControls)
        defer { narrowPanel.orderOut(nil) }
        let narrowClock = try XCTUnwrap(views(in: narrowHost).compactMap { $0 as? ZoneTabClockField }.first)
        XCTAssertFalse(narrowClock.stringValue.contains("  "), "Use time only when the date cannot fit")
        narrowControls.systemControls = .init(isEnabled: true, items: [])
        let (clockOnlyPanel, clockOnlyHost) = host(for: narrowControls)
        defer { clockOnlyPanel.orderOut(nil) }
        let fullClock = try XCTUnwrap(views(in: clockOnlyHost).compactMap { $0 as? ZoneTabClockField }.first)
        XCTAssertTrue(fullClock.stringValue.contains("  "), "Empty controls should leave room for the date")
    }

    func testNotchScrollFadesOnlyWhereTabsExtendPastTheViewport() {
        for (origin, width, leading, trailing) in [
            (0.0, 520.0, false, false), (-12, 300, false, true),
            (0, 300, false, true), (120, 300, true, true), (220, 300, true, false),
            (235, 300, true, false)
        ] {
            let edges = ZoneTabScrollEdges(visible: CGRect(x: origin, y: 0, width: width, height: 24),
                                           contentWidth: 520)
            XCTAssertEqual(edges.leading, leading, "origin \(origin)")
            XCTAssertEqual(edges.trailing, trailing, "origin \(origin)")
        }
    }

    private func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }

    func testFrameBackingStaysBehindFittedMemberDuringCustomFocusAndUnrelatedDrag() {
        let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 700, height: 500), edge: .bottom, style: .frame)
        let fitted = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        let custom = switcherItem(assignmentID: UUID(), windowID: 2, zoneID: .main)
        let fittedKey = OutlineWindowKey(pid: fitted.identity.processIdentifier!, number: 1)
        let customKey = OutlineWindowKey(pid: custom.identity.processIdentifier!, number: 2)
        let unrelatedKey = OutlineWindowKey(pid: 888, number: 3)
        let fittedRow = ZoneTabVisibleWindow(key: fittedKey, frame: layout.windowFrame)
        let customRow = ZoneTabVisibleWindow(key: customKey, frame: CGRect(x: 100, y: 100, width: 100, height: 100))
        let unrelated = ZoneTabVisibleWindow(key: unrelatedKey, frame: customRow.frame)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom, layout: layout, items: [custom, fitted],
            fittedWindowIDs: [.quartz(processIdentifier: fittedKey.pid, windowNumber: 1)])
        let policy = ZoneTabVisibilityPolicy()
        XCTAssertEqual(policy.backingTarget(for: model, visible: [customRow, fittedRow], target: customKey, dragged: nil), fittedKey)
        XCTAssertEqual(policy.backingTarget(for: model, visible: [unrelated, customRow, fittedRow], target: customKey, dragged: unrelatedKey), fittedKey)
        XCTAssertEqual(policy.backingTarget(for: model, visible: [customRow, fittedRow, unrelated], target: customKey, dragged: unrelatedKey), unrelatedKey)
        XCTAssertEqual(policy.backingTarget(for: model, visible: [customRow, fittedRow], target: customKey, dragged: customKey), fittedKey)
    }

    func testBackingRemainsStableAcrossSameZoneSwitchesButRepairsOcclusion() {
        for style in [ZoneTabStyle.frame, .shelf] {
            let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 700, height: 500), edge: .bottom, style: style)
            let items = [1, 2].map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
            let rows = items.map { ZoneTabVisibleWindow(key: OutlineWindowKey(pid: $0.identity.processIdentifier!,
                number: $0.identity.cgWindowID!), frame: layout.windowFrame) }
            let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom, layout: layout, items: items)
            let panel = ZoneTabVisibleWindow(key: .init(pid: 900, number: 90), frame: model.panelFrame())
            let unrelated = ZoneTabVisibleWindow(key: .init(pid: 800, number: 80), frame: layout.windowFrame)
            let policy = ZoneTabVisibilityPolicy()
            func correct(_ visible: [ZoneTabVisibleWindow], anchor: OutlineWindowKey = rows[0].key) -> Bool {
                policy.backingIsCorrect(for: model, panelID: 90, anchor: anchor, visible: visible, ignoredWindowIDs: [])
            }
            XCTAssertEqual(policy.backingTarget(for: model, visible: [rows[0], panel, rows[1]],
                target: rows[0].key, dragged: nil, ignoredWindowIDs: [90]), rows[1].key)
            XCTAssertEqual(policy.backingTarget(for: model, visible: [rows[0], unrelated, rows[1], panel],
                target: rows[0].key, dragged: nil, ignoredWindowIDs: [90]), rows[0].key)
            XCTAssertTrue(correct([rows[0], panel, rows[1]]))
            XCTAssertTrue(correct([rows[1], rows[0], panel], anchor: rows[1].key))
            XCTAssertTrue(correct([rows[0], rows[1], panel]))
            XCTAssertFalse(correct([panel, rows[0], rows[1]]))
            XCTAssertFalse(correct([rows[0], unrelated, panel, rows[1]]))
            XCTAssertTrue(correct([unrelated, rows[0], rows[1], panel]))
            XCTAssertFalse(correct([rows[0], rows[1]]))
            var wrongLevel = panel
            wrongLevel.level = 1
            XCTAssertFalse(correct([rows[0], wrongLevel]))
            var custom = rows[1]
            custom.frame.size.width /= 2
            XCTAssertEqual(correct([rows[0], custom, panel]), style == .shelf)
        }
    }

    func testAllEdgesReserveOnlyTheirStripAndKeepSharedWindowFrame() {
        let zone = CGRect(x: -600, y: 24, width: 1000, height: 800)
        for edge in ZoneTabEdge.allCases {
            let layout = ZoneTabLayout(zoneFrame: zone, edge: edge, borderWidth: 0)
            XCTAssertEqual(layout.stripFrame.union(layout.windowFrame), zone)
            XCTAssertEqual(area(layout.stripFrame.intersection(layout.windowFrame)), 0)
            XCTAssertEqual(area(layout.stripFrame) + area(layout.windowFrame), area(zone))
            switch edge {
            case .top: XCTAssertEqual(layout.windowFrame.minY, zone.minY + 32)
            case .bottom: XCTAssertEqual(layout.stripFrame.maxY, zone.maxY)
            case .left: XCTAssertEqual(layout.windowFrame.minX, zone.minX + 144)
            case .right: XCTAssertEqual(layout.stripFrame.maxX, zone.maxX)
            }
        }
        for edge in ZoneTabEdge.allCases {
            let small = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 20, height: 20), edge: edge, borderWidth: 0)
            XCTAssertGreaterThanOrEqual(small.windowFrame.width, 1)
            XCTAssertGreaterThanOrEqual(small.windowFrame.height, 1)
        }
    }

    func testTabContinuityRejectsChangedLayoutMembershipAndObservedMovement() {
        let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .bottom,
            layout: ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 30, width: 1000, height: 800), edge: .bottom), items: [item])
        let key = OutlineWindowKey(pid: item.identity.processIdentifier!, number: 1)
        let policy = ZoneTabContinuityPolicy()
        func retain(_ current: ZoneTabSnapshot, now: TimeInterval = 10.1, visible: [ZoneTabVisibleWindow] = []) -> Bool {
            policy.canRetain(previous: model, current: current, target: key, visible: visible, lastConfirmedAt: 10, now: now)
        }
        XCTAssertTrue(retain(model))
        XCTAssertFalse(retain(model, now: 10.6), "No indefinite ghost bars after a failed read")
        var changed = model
        changed.layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 30, width: 700, height: 500), edge: .bottom)
        XCTAssertFalse(retain(changed), "Never retain ultrawide geometry on the laptop")
        changed = model; changed.edge = .top
        XCTAssertFalse(retain(changed))
        changed = model; changed.items = []
        XCTAssertFalse(retain(changed), "Confirmed removal or minimization invalidates cached membership")
        let moved = ZoneTabVisibleWindow(key: key, frame: CGRect(x: 1200, y: 30, width: 100, height: 100))
        XCTAssertFalse(retain(model, visible: [moved]))
        let occluder = ZoneTabVisibleWindow(key: .init(pid: 99, number: 99), frame: model.layout.stripFrame)
        XCTAssertFalse(retain(model, visible: [occluder]), "Stale backings must not paint over a fresh occluder")
        changed = model; changed.items[0].identity.cgWindowID = 2
        XCTAssertFalse(retain(changed), "An assignment rebound to a new window must not reuse the old generation")
    }

    func testClockFitsInsideNarrowAndWideStripsOnEveryEdge() throws {
        func labels(in view: NSView) -> [NSTextField] {
            if let label = view as? NSTextField, label.accessibilityIdentifier() == "main-stack-clock" { return [label] }
            return view.subviews.flatMap { labels(in: $0) }
        }
        for edge in ZoneTabEdge.allCases {
            for width: CGFloat in [240, 700] {
                let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: width, height: 400), edge: edge)
                let own = (1...6).map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
                let peer = switcherItem(assignmentID: UUID(), windowID: 7, zoneID: .left)
                let model = ZoneTabSnapshot(zoneID: .main, edge: edge, layout: layout, items: own,
                    otherZoneItems: [peer], showsClock: true)
                let panel = ZoneTabController.makePanel()
                defer { panel.orderOut(nil) }
                panel.setFrame(CGRect(origin: .zero, size: layout.panelFrame(edge: edge).size), display: false)
                let host = NSHostingView(rootView: ZoneTabStripView(snapshot: model, focus: { _ in }))
                host.sizingOptions = []
                panel.contentView = host
                host.frame = CGRect(origin: .zero, size: panel.frame.size)
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                let label = try XCTUnwrap(labels(in: host).first)
                let passive = try XCTUnwrap(label as? ZoneTabClockField)
                XCTAssertFalse(passive.acceptsFirstResponder)
                XCTAssertFalse(passive.needsPanelToBecomeKey)
                XCTAssertFalse(passive.mouseDownCanMoveWindow)
                XCTAssertFalse(passive.isSelectable)
                XCTAssertFalse(passive.isEditable)
                let responder = panel.firstResponder
                for type: NSEvent.EventType in [.leftMouseDown, .rightMouseDown, .otherMouseDown] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero,
                        modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
                    XCTAssertTrue(passive.acceptsFirstMouse(for: event))
                    XCTAssertTrue(passive.shouldDelayWindowOrdering(for: event))
                    switch type {
                    case .leftMouseDown: passive.mouseDown(with: event)
                    case .rightMouseDown: passive.rightMouseDown(with: event)
                    default: passive.otherMouseDown(with: event)
                    }
                }
                XCTAssertTrue(panel.firstResponder === responder)
                XCTAssertFalse(panel.isKeyWindow)
                XCTAssertEqual(labels(in: host).count, 1)
                XCTAssertFalse(label.stringValue.isEmpty)
                XCTAssertEqual(label.stringValue.contains("\n"), edge.isVertical)
                XCTAssertFalse(panel.canBecomeKey)
                let clockBounds = label.convert(label.bounds, to: host)
                XCTAssertGreaterThan(clockBounds.width, 20)
                XCTAssertGreaterThanOrEqual(clockBounds.minX, 0)
                XCTAssertLessThanOrEqual(clockBounds.maxX, host.bounds.maxX)
                let trailingEdge = layout.stripFrame.maxX - layout.panelFrame(edge: edge).minX - layout.tabPadding
                XCTAssertLessThanOrEqual(clockBounds.maxX, trailingEdge)
                XCTAssertGreaterThanOrEqual(clockBounds.maxX, trailingEdge - 12)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: "/tmp/zonal-clock-\(edge.rawValue)-\(Int(width)).png"))
                host.rootView = ZoneTabStripView(snapshot: ZoneTabSnapshot(zoneID: .main, edge: edge,
                    layout: layout, items: own), focus: { _ in })
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(labels(in: host).isEmpty)
            }
        }
    }

    func testSharedStripPinsFixedWidthShortcutsAtFarEndOnAllEdges() throws {
        for edge in ZoneTabEdge.allCases {
            let size = edge.isVertical ? CGSize(width: 1000, height: 500) : CGSize(width: 700, height: 800)
            var own = (1...6).map { switcherItem(assignmentID: UUID(), windowID: UInt32($0), zoneID: .main) }
            own[0].title = "Zonal — Main window"
            let others = [ZoneID.left, .right].enumerated().map { index, zone -> SwitcherItem in
                var item = switcherItem(assignmentID: UUID(), windowID: UInt32(index + 7), zoneID: zone)
                item.zoneName = index == 0 ? "Left" : "Right"
                item.title = "Reference window"
                return item
            }
            let layout = ZoneTabLayout(zoneFrame: CGRect(origin: .zero, size: size), edge: edge)
            let model = ZoneTabSnapshot(zoneID: .main, edge: edge, layout: layout, items: own,
                                       otherZoneItems: others, stackItems: own + others)
            let panel = ZoneTabController.makePanel()
            defer { panel.orderOut(nil) }
            panel.setFrame(CGRect(origin: .zero, size: layout.panelFrame(edge: edge).size), display: false)
            let host = NSHostingView(rootView: ZoneTabStripView(snapshot: model, focus: { _ in }))
            host.sizingOptions = []
            panel.contentView = host
            host.frame = CGRect(origin: .zero, size: panel.frame.size)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            func buttons(_ view: NSView) -> [ZoneTabNativeButton] {
                if let button = view as? ZoneTabNativeButton { return [button] }
                return view.subviews.flatMap(buttons)
            }
            let right = try XCTUnwrap(buttons(host).first { $0.title.hasPrefix("Right ·") })
            let bounds = right.convert(right.bounds, to: host)
            XCTAssertEqual(bounds.height, 24, accuracy: 1, "The entire tab row must be clickable")
            let footprint = model.panelFrame()
            let strip = layout.stripFrame.offsetBy(dx: -footprint.minX, dy: -footprint.minY)
            if edge.isVertical {
                XCTAssertEqual(host.isFlipped ? bounds.maxY : bounds.minY,
                    host.isFlipped ? strip.maxY - layout.tabPadding : host.bounds.height - strip.maxY + layout.tabPadding, accuracy: 1)
            } else {
                XCTAssertEqual(bounds.maxX, strip.maxX - layout.tabPadding, accuracy: 1)
                XCTAssertEqual(bounds.width, 132, accuracy: 1)
            }
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/zonal-overlap-tabs-\(edge.rawValue).png"))
        }
    }
}
