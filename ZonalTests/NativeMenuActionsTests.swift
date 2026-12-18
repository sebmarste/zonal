import AppKit
import ApplicationServices
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testVanishedSiblingCannotUseSurvivorsNowUniqueIdentifier() throws {
        let band = CGRect(x: 0, y: 0, width: 100, height: 24)
        func slot(_ id: pid_t) -> NativeMenuMirrorItem {
            let target = NativeMenuMirrorTarget(element: AXUIElementCreateApplication(id), owner: 42, action: kAXPressAction)
            return NativeMenuMirrorItem(id: UUID(), slot: target.element, frame: band, target: target, owner: 42,
                                        label: "Status", preferenceID: "example|shared", nativeIdentifier: "shared")
        }
        let first = slot(100), second = slot(101)
        let survivor = try XCTUnwrap(second.target)
        for unresolved in [false, true] {
            let captured = NativeMenuMirrorDiscovery.Inventory(band: band, items: unresolved ? [first] : [first, second],
                                                              unresolvedSlots: unresolved ? [second] : [])
            let stale = try XCTUnwrap(captured.items.first)
            XCTAssertNil(stale.identifierForAction)
            XCTAssertNil(NativeMenuMirrorTarget.applicationMatch(for: stale.target, identifier: stale.identifierForAction,
                                                                among: [(survivor, "shared")]))
        }
        let single = NativeMenuMirrorDiscovery.Inventory(band: band, items: [second], unresolvedSlots: [])
        XCTAssertEqual(single.items.first?.identifierForAction, "shared")
    }

    func testReusedWrapperCannotAuthorizeADifferentTarget() {
        let slot = AXUIElementCreateApplication(42)
        let first = NativeMenuMirrorTarget(element: AXUIElementCreateApplication(43), owner: 43, action: kAXPressAction)
        let item = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: .zero, target: first, owner: 43, label: "App")
        XCTAssertTrue(item.matchesTarget(first))
        XCTAssertFalse(item.matchesTarget(nil))
        var reused = item
        reused.nativeIdentifier = "different-sibling"
        XCTAssertFalse(item.hasSameIdentity(as: reused))
        XCTAssertFalse(item.hasSameTarget(as: reused))
        XCTAssertFalse(item.matchesTarget(.init(element: slot, owner: 43, action: first.action)))
        XCTAssertFalse(item.matchesTarget(.init(element: first.element, owner: 44, action: first.action)))
    }

    func testNativeMenuMirrorResolvesOnlyOneAppOwnedAction() {
        XCTAssertTrue(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .attributeUnsupported))
        XCTAssertTrue(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .actionUnsupported))
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .success))
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .cannotComplete))
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .notImplemented))
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: nil))
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let target = NativeMenuMirrorTarget(element: element, owner: 73, action: kAXPressAction)
        let renewed = NativeMenuMirrorTarget(element: element, owner: 73, action: kAXShowMenuAction)
        XCTAssertEqual(NativeMenuMirrorTarget.applicationMatch(for: target, identifier: nil,
            among: [(renewed, nil)])?.action, kAXShowMenuAction)
        XCTAssertNil(NativeMenuMirrorTarget.applicationMatch(for: nil, identifier: "clock",
            among: [(target, "clock"), (renewed, "clock")]))
        XCTAssertNotNil(NativeMenuMirrorTarget.applicationMatch(for: nil, identifier: "clock",
            among: [(target, "clock"), (renewed, "graph")]))
        XCTAssertNil(NativeMenuMirrorTarget.applicationMatch(for: nil, identifier: nil,
            among: [(target, nil)]))
        XCTAssertNil(NativeMenuMirrorTarget.applicationMatch(for: nil, identifier: "clock",
            among: [(target, "other")]))
    }

    func testMenuRoutingIsPerAppEvenAcrossMultipleSlotsAndProfileChanges() throws {
        let mirror = NativeMenuMirror()
        func item(_ bundle: String) -> NativeMenuMirrorItem {
            .init(id: UUID(), slot: AXUIElementCreateApplication(42), frame: .zero, target: nil,
                  owner: 42, label: "Same label", ownerBundleIdentifier: bundle)
        }
        let first = item("fixture.one")
        let second = item("fixture.one")
        let other = item("fixture.two")
        let old = try JSONDecoder().decode(ProfileNativeMenuItems.self, from: Data(
            #"{"isEnabled":true,"matchesNativeColors":false,"preferences":[]}"#.utf8))
        XCTAssertNil(old.nativeMenuBundleIDs)
        var saved = old
        saved.nativeMenuBundleIDs = ["fixture.one"]
        let decoded = try JSONDecoder().decode(ProfileNativeMenuItems.self, from: JSONEncoder().encode(saved))
        mirror.setNativeMenuApplications(decoded.nativeMenuBundleIDs ?? [])
        XCTAssertTrue(mirror.usesNativeMenu(for: first))
        XCTAssertTrue(mirror.usesNativeMenu(for: second))
        XCTAssertFalse(mirror.usesNativeMenu(for: other))
        mirror.setNativeMenuApplications([])
        XCTAssertFalse(mirror.usesNativeMenu(for: first))
        XCTAssertTrue(mirror.usesNativeMenu(for: item("com.apple.controlcenter")))
    }

    func testIndexedMenuReadRejectsPartialChangingAndOversizedMenus() {
        let rows = [AXUIElementCreateApplication(42), AXUIElementCreateApplication(43)]
        let full = NativeMenuMirrorDiscovery.completeChildren(limit: 30, count: { 2 }, read: { count in
            XCTAssertEqual(count, 2)
            return rows
        })
        XCTAssertEqual(full?.count, 2)
        for invalid in [nil, -1, 0, 31] {
            XCTAssertNil(NativeMenuMirrorDiscovery.completeChildren(limit: 30, count: { invalid }, read: { _ in
                XCTFail("Do not read an unbounded or empty list")
                return rows
            }))
        }
        XCTAssertNil(NativeMenuMirrorDiscovery.completeChildren(limit: 30, count: { 2 }, read: { _ in [rows[0]] }))
        var counts = [2, 3]
        XCTAssertNil(NativeMenuMirrorDiscovery.completeChildren(limit: 30, count: { counts.removeFirst() }, read: { _ in rows }))
    }

    func testHiddenMenuRetriesOnlyDiscoveryOnceAfterVerifiedReveal() async {
        var reveals = 0
        var reads = 0
        func resolve(_ first: NativeMenuMirror.MenuRead, verified: Bool) async -> NativeMenuMirror.MenuRead {
            await NativeMenuMirror.resolveMenu(first, reveal: {
                reveals += 1
                return verified
            }, reread: {
                reads += 1
                return .missingChildren
            })
        }
        _ = await resolve(.native, verified: true)
        let direct = await resolve(.showMenu, verified: true)
        guard case .showMenu = direct else { return XCTFail("Use the app's public menu action") }
        _ = await resolve(.available(.init(rows: [])), verified: true)
        XCTAssertEqual(reveals, 0)
        _ = await resolve(.missingChildren, verified: false)
        XCTAssertEqual(reads, 0)
        _ = await resolve(.missingChildren, verified: true)
        XCTAssertEqual(reveals, 2)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .cannotComplete))
        XCTAssertFalse(NativeMenuMirrorDiscovery.permitsAlternateAction(after: .success))
    }

    func testNativeRevealOnlyClearsItsOwnVerifiedDisplayAndRetriesFailure() async throws {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        var display = DisplaySnapshot.Display(id: 7, frame: frame, visibleFrame: frame, scale: 2,
                                              persistentID: "one", menuBarAutoHides: true)
        var visible = true
        var writes: [Bool] = []
        var refusesRelease = true
        let access = NativeMenuReveal.Access(read: { $0 == 7 ? visible : nil }, set: { id, value in
            XCTAssertEqual(id, 7)
            writes.append(value)
            if !value && refusesRelease { refusesRelease = false; return false }
            visible = value
            return true
        })
        let reveal = NativeMenuReveal(access: access, displays: { [display] })
        XCTAssertFalse(reveal.begin(on: frame), "An existing override is never ours")
        reveal.end()
        XCTAssertTrue(writes.isEmpty)
        visible = false
        XCTAssertFalse(reveal.begin(on: frame.offsetBy(dx: 1, dy: 0)))
        XCTAssertTrue(reveal.begin(on: frame))
        XCTAssertFalse(reveal.begin(on: frame))
        reveal.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(writes, [true, false, false])
        XCTAssertFalse(visible)
        XCTAssertTrue(reveal.begin(on: frame))
        visible = false
        reveal.end()
        XCTAssertEqual(writes.last, true, "The user cleared the override")
        XCTAssertTrue(reveal.begin(on: frame))
        display.persistentID = "recycled"
        reveal.end()
        XCTAssertTrue(visible, "A new display owns a reused ID")
        let refused = NativeMenuReveal(access: .init(read: { _ in false }, set: { _, _ in true }), displays: { [display] })
        XCTAssertFalse(refused.begin(on: frame), "An accepted call needs confirmation")
        XCTAssertFalse(NativeMenuReveal(access: nil, displays: { [display] }).begin(on: frame))
    }

    func testLocalMenuRejectsIndexedSubmenusAndUncertainReads() {
        typealias Discovery = NativeMenuMirrorDiscovery
        XCTAssertTrue(Discovery.isLeaf(children: .success, directCount: 0, indexed: .success, indexedCount: 0))
        XCTAssertFalse(Discovery.isLeaf(children: .attributeUnsupported, directCount: nil, indexed: .success, indexedCount: 1))
        XCTAssertFalse(Discovery.isLeaf(children: .success, directCount: 0, indexed: .cannotComplete, indexedCount: 0))
        XCTAssertFalse(Discovery.isLeaf(children: .cannotComplete, directCount: nil, indexed: .success, indexedCount: 0))
    }

    func testLocalMenuMarksAndRevalidation() throws {
        typealias Menu = NativeMenuMirrorDiscovery.LocalMenu
        let ax = AXUIElementCreateApplication(getpid())
        let checked = Menu.Row(element: ax, title: "Toggle", action: kAXPickAction, mark: try XCTUnwrap(Menu.Mark("✓")))
        var changed = checked
        changed.mark = .off
        XCTAssertFalse(checked.matches(changed), "The prewarmed toggle changed state before the press")
        XCTAssertNil(Menu.Mark("★"))
        let mixed = Menu.Row(element: ax, title: "More", action: nil, mark: try XCTUnwrap(Menu.Mark("−")))
        let menu = Menu(rows: [checked, mixed]).makeMenu { _ in XCTFail("Preparing rows must never invoke them") }
        XCTAssertEqual(menu.items.map(\.state), [.on, .mixed])
        XCTAssertFalse(menu.items[1].isEnabled)
    }

    func testNativeMenuRendersRowsWithoutInvokingTheOriginalItem() {
        let element = AXUIElementCreateApplication(getpid())
        let snapshot = NativeMenuMirrorDiscovery.LocalMenu(rows: [
            .init(element: element, title: "Open", action: kAXPickAction),
            .init(element: element, title: nil, action: nil),
            .init(element: element, title: "Unavailable", action: nil)
        ])
        var selection: Int?
        let menu = snapshot.makeMenu { selection = $0 }
        XCTAssertNil(selection)
        XCTAssertTrue(menu.items[0].isEnabled)
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertFalse(menu.items[2].isEnabled)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(selection, 0)
    }

    func testNativeMenuClickRequiresAnUnobstructedFullyRevealedRowOnTheSelectedDisplay() {
        let display = CGRect(x: 0, y: 0, width: 900, height: 600)
        let band = CGRect(x: 0, y: 0, width: 900, height: 24)
        let agent: pid_t = 73
        let main = Int(CGWindowLevelForKey(.mainMenuWindow))
        let point = CGPoint(x: 790, y: 12)
        let bar = ZoneTabVisibleWindow(key: .init(pid: agent, number: 1), frame: band, level: main, ownerName: "MenuBarAgent")
        let sliding = ZoneTabVisibleWindow(key: bar.key, frame: band.offsetBy(dx: 0, dy: -10), level: main, ownerName: "MenuBarAgent")
        let cover = ZoneTabVisibleWindow(key: .init(pid: 90, number: 2), frame: CGRect(x: 780, y: 0, width: 40, height: 28),
                                         level: main + 1, ownerName: "Other")
        XCTAssertTrue(NativeMenuMirrorCapture.canClickNativeItem(at: point, on: display, agentPID: agent, windows: [bar]))
        XCTAssertFalse(NativeMenuMirrorCapture.canClickNativeItem(at: point, on: display, agentPID: agent, windows: [cover, bar]))
        XCTAssertFalse(NativeMenuMirrorCapture.canClickNativeItem(at: point, on: display, agentPID: agent, windows: [sliding]))
        XCTAssertFalse(NativeMenuMirrorCapture.canClickNativeItem(at: point, on: display, agentPID: agent, windows: []))
        XCTAssertFalse(NativeMenuMirrorCapture.canClickNativeItem(at: point, on: display.offsetBy(dx: 900, dy: 0),
                                                                 agentPID: agent, windows: [bar]))
    }
}
