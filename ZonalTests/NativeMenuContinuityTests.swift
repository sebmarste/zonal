import AppKit
import ApplicationServices
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testTemporaryHidePreservesSessionOrderAndVisibilityWithoutRevivingExpiredArtwork() throws {
        var time: TimeInterval = 0
        let controller = ZoneTabController(snapshots: { [] }, focus: { _ in }, uptime: { time })
        guard let mirror = controller.nativeMenuMirror else { throw XCTSkip("Requires menu mirroring") }
        let band = CGRect(x: 0, y: 0, width: 120, height: 24)
        func observe() {
            mirror.observe(display: band, profileID: "one", rows: [band: band], agentPID: 1, now: time)
        }
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        func publish(artwork: Bool) {
            let items = (0..<3).map { index in
                NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(pid_t(index + 42)),
                    frame: CGRect(x: index * 40, y: 0, width: 40, height: 24), target: nil,
                    owner: 42, label: "Item", ownerBundleIdentifier: "example")
            }
            let inventory = NativeMenuMirrorDiscovery.Inventory(band: band, items: items, unresolvedSlots: [])
            let glyph = NativeMenuMirrorCapture.Glyph(image: image, size: items[0].frame.size)
            mirror.publish(before: inventory, after: inventory,
                           glyphs: artwork ? Dictionary(uniqueKeysWithValues: items.map { ($0.id, glyph) }) : [:],
                           offscreen: false, now: time, capturedAt: time)
        }
        observe()
        publish(artwork: true)
        let ids = try XCTUnwrap(mirror.items[band]?.map(\.id))
        var rows = mirror.settingsRows(preferences: [], profileID: "one")
        rows[1].isVisible = false
        rows.reverse()
        XCTAssertTrue(mirror.saveSettingsRows(rows, keeping: [], profileID: "one").isEmpty)
        time = 1
        controller.hide(reason: "space-change")
        XCTAssertFalse(mirror.captureIsDue(at: 2))
        observe()
        XCTAssertTrue(mirror.items[band]?.first?.glyph?.image === image)
        publish(artwork: true)
        XCTAssertEqual(mirror.items[band]?.map(\.id), ids)
        controller.hide(reason: "no-models")
        time = 8
        observe()
        XCTAssertTrue(mirror.items.isEmpty)
        publish(artwork: false)
        let returned = try XCTUnwrap(mirror.items[band])
        XCTAssertTrue(returned.allSatisfy { $0.glyph == nil })
        let preferences = mirror.effectivePreferences([], profileID: "one")
        XCTAssertEqual(NativeMenuMirror.orderedItems(returned, preferences: preferences).map(\.id), [ids[2], ids[0]])
        mirror.pause(at: time, discardArtwork: true)
        XCTAssertTrue(mirror.items.isEmpty)
        mirror.observe(display: band, profileID: "one", rows: [:], agentPID: 2, now: time)
        publish(artwork: false)
        XCTAssertTrue(Set(ids).isDisjoint(with: try XCTUnwrap(mirror.items[band]).map(\.id)))
    }

    func testVisibleCaptureBacksOffOnlyWhileStableAndResetsOnChanges() {
        let mirror = NativeMenuMirror()
        let band = CGRect(x: 0, y: 0, width: 40, height: 24)
        mirror.observe(display: band, profileID: "one", rows: [band: band], agentPID: 1, now: 0)
        let item = NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(42),
                                        frame: band, target: nil, owner: 42, label: "Item")
        func send(_ items: [NativeMenuMirrorItem], at time: TimeInterval) {
            let sample = NativeMenuMirrorDiscovery.Inventory(band: band, items: items, unresolvedSlots: [])
            mirror.publish(before: sample, after: sample, glyphs: [:], offscreen: false, now: time, capturedAt: time)
        }
        send([item], at: 0.1)
        XCTAssertTrue(mirror.captureIsDue(at: 0.6))
        send([item], at: 0.6)
        XCTAssertFalse(mirror.captureIsDue(at: 1.1))
        XCTAssertTrue(mirror.captureIsDue(at: 1.5))
        send([item], at: 1.5)
        XCTAssertFalse(mirror.captureIsDue(at: 2.5))
        XCTAssertTrue(mirror.captureIsDue(at: 3.2))
        send([item], at: 3.2)
        XCTAssertTrue(mirror.captureIsDue(at: 4.9))
        send([], at: 4.9)
        XCTAssertTrue(mirror.captureIsDue(at: 5.4), "Confirm missing items promptly")
        send([], at: 5.4)
        XCTAssertTrue(mirror.captureIsDue(at: 5.9))
    }

    func testNativeMenuMirrorKeepsItsSlotAndLastCompleteTransparentCapture() throws {
        let frame = CGRect(x: 0, y: 0, width: 40, height: 24)
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.white.withAlphaComponent(0.5).cgColor)
        context.fill(CGRect(x: 12, y: 8, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: image, frame: frame, band: frame, isolated: true))
        let bitmap = NSBitmapImageRep(cgImage: glyph.image)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 15, y: 4)).alphaComponent, 0.5, accuracy: 0.01)
        XCTAssertEqual(glyph.artworkWidth, 8)
        XCTAssertEqual(glyph.artworkImage.width, 8)
        context.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
        context.fill(CGRect(x: 12, y: 2, width: 8, height: 1))
        let withFringe = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()),
                                                                  frame: frame, band: frame, isolated: true))
        XCTAssertEqual(withFringe.image.height, glyph.image.height + 2, "A distant faint row should not shift the core")
        let centered = NSBitmapImageRep(cgImage: withFringe.image)
        XCTAssertEqual(try XCTUnwrap(centered.colorAt(x: 15, y: 0)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(centered.colorAt(x: 15, y: withFringe.image.height - 1)).alphaComponent, 0)
        context.setFillColor(NSColor.white.withAlphaComponent(0.5).cgColor)
        context.fill(CGRect(x: 0, y: 8, width: 2, height: 8))
        let clipped = try XCTUnwrap(context.makeImage())
        XCTAssertNil(NativeMenuMirrorCapture.icon(from: clipped, frame: frame, band: frame, isolated: true))
        XCTAssertNotNil(NativeMenuMirrorCapture.icon(from: clipped, frame: frame, band: frame, isolated: true, exactSlot: true))

        let slot = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let original = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: frame, target: nil, owner: nil, label: "Ping")
            .reusingSlot(from: nil, capture: glyph)
        XCTAssertEqual(original.buttonWidth, 24)
        context.clear(frame)
        context.fill(CGRect(x: 2, y: 8, width: 28, height: 8))
        let wideInk = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()),
                                                                 frame: frame, band: frame, isolated: true))
        let wideGraph = original.reusingSlot(from: original, capture: wideInk)
        XCTAssertEqual(wideGraph.buttonWidth, 28)
        let freshGraph = original.reusingSlot(from: wideGraph, capture: glyph)
        XCTAssertEqual(freshGraph.buttonWidth, wideGraph.buttonWidth)
        let padded = try XCTUnwrap(freshGraph.icon())
        XCTAssertEqual(padded.size.width, 28)
        let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(padded.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 10, y: 4)).alphaComponent, 0.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 9, y: 4)).alphaComponent, 0, accuracy: 0.01)
        let wider = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: CGRect(x: 0, y: 0, width: 208, height: 24),
                                           target: nil, owner: nil, label: original.label)
        let changed = wider.reusingSlot(from: original, capture: nil)
        XCTAssertEqual(changed.id, original.id)
        XCTAssertEqual(changed.width, original.width)
        XCTAssertEqual(changed.icon()?.size, original.icon()?.size)
        XCTAssertTrue(changed.glyph?.image === original.glyph?.image)

        let next = wider.reusingSlot(from: changed, capture: .init(image: glyph.image, size: CGSize(width: 208, height: 8)))
        XCTAssertEqual(next.id, original.id)
        XCTAssertEqual(next.width, 208)
        XCTAssertEqual(next.icon()?.size, CGSize(width: 208, height: 8))
    }

    func testRepeatedShortRevealsDoNotReplaceHiddenIconsWithScreenPixels() throws {
        let display = CGRect(x: 0, y: 0, width: 900, height: 500)
        let band = CGRect(x: 0, y: 0, width: display.width, height: 24)
        let mirror = NativeMenuMirror()
        func observe(_ row: CGRect?, at time: TimeInterval) {
            mirror.observe(display: display, profileID: "one", rows: row.map { [display: $0] } ?? [:],
                           agentPID: 1, now: time)
        }
        observe(band, at: 0)
        XCTAssertTrue(mirror.captureIsDue(at: 0.1), "An always-visible menu has no hidden artwork to preserve")
        let items = (0..<12).map { index in
            NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(pid_t(index + 20)),
                frame: CGRect(x: index * 36, y: 0, width: 36, height: 24),
                target: nil, owner: 1, label: "Item \(index)")
        }
        let inventory = NativeMenuMirrorDiscovery.Inventory(band: band, items: items, unresolvedSlots: [])
        func glyph(_ color: NSColor) throws -> NativeMenuMirrorCapture.Glyph {
            let context = try XCTUnwrap(CGContext(data: nil, width: 36, height: 24, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 10, y: 4, width: 16, height: 16))
            return .init(image: try XCTUnwrap(context.makeImage()), size: items[0].frame.size, inkColumns: 10..<26)
        }
        let icon = try glyph(.black)
        let changed = try glyph(.green)
        var glyphs = Dictionary(uniqueKeysWithValues: items.map { ($0.id, icon) })
        for cycle in 0..<6 {
            let t = Double(cycle * 4 + 1)
            observe(nil, at: t)
            XCTAssertTrue(mirror.captureIsDue(at: t + 0.1))
            glyphs[items[11].id] = cycle.isMultiple(of: 2) ? icon : changed
            mirror.publish(before: inventory, after: inventory, glyphs: glyphs, offscreen: true, now: t + 0.1,
                           capturedAt: t + 0.2, hiddenWindowID: 8)
            observe(band.offsetBy(dx: 0, dy: -10), at: t + 0.4)
            observe(band, at: t + 0.5)
            for step in 1...8 {
                XCTAssertFalse(mirror.captureIsDue(at: t + 0.5 + 0.4 * Double(step)))
            }
            XCTAssertEqual(mirror.lastVisibleCapture, "holding-hidden")
            let current = try XCTUnwrap(mirror.items[display])
            XCTAssertEqual(current.map(\.id), items.map(\.id))
            XCTAssertTrue(current.dropLast().allSatisfy { $0.glyph?.image === icon.image })
            XCTAssertTrue(current.last?.glyph?.image === glyphs[items[11].id]?.image)
        }
        XCTAssertTrue(mirror.captureIsDue(at: 25.2), "A long reveal must refresh before the stale cutoff")
        observe(.null, at: 26.2)
        XCTAssertTrue(mirror.items.isEmpty)
    }

    func testMirrorPreservesMembershipAcrossRevealAndConfirmsRealRemovals() throws {
        let display = CGRect(x: 0, y: 0, width: 500, height: 300)
        let band = CGRect(x: 0, y: 0, width: 500, height: 24)
        let mirror = NativeMenuMirror()
        mirror.observe(display: display, profileID: "one", rows: [:], agentPID: 1, now: 0)
        func item(_ identifier: String, _ pid: pid_t) -> NativeMenuMirrorItem {
            NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(pid), frame: band,
                                 target: nil, owner: 1, label: identifier,
                                 preferenceID: "MenuBarAgent|" + identifier, nativeIdentifier: identifier)
        }
        let first = item("graph", 21)
        let second = item("status", 22)
        let replacement = item("graph", 23)
        func send(_ items: [NativeMenuMirrorItem], at time: TimeInterval, before: [NativeMenuMirrorItem]? = nil) {
            mirror.publish(before: .init(band: band, items: before ?? items, unresolvedSlots: []),
                           after: .init(band: band, items: items, unresolvedSlots: []),
                           glyphs: [:], offscreen: false, now: time, capturedAt: time)
        }
        send([first, second], at: 0.1)
        let original = [first.id, second.id]
        send([first, second, item("unconfirmed", 25)], at: 0.15, before: [first, second])
        XCTAssertEqual(mirror.items[display]?.map(\.id), original)
        mirror.observe(display: display, profileID: "one", rows: [display: .null], agentPID: 1, now: 0.2)
        send([first], at: 0.3, before: [first, second])
        send([first], at: 0.7)
        XCTAssertEqual(mirror.items[display]?.map(\.id), original)
        send([replacement, second], at: 1)
        let renewed = try XCTUnwrap(mirror.items[display]?.first)
        XCTAssertEqual(mirror.items[display]?.map(\.id), original)
        XCTAssertTrue(CFEqual(renewed.slot, replacement.slot))
        XCTAssertFalse(renewed.hasSameIdentity(as: first))
        send([replacement], at: 1.4)
        XCTAssertEqual(mirror.items[display]?.map(\.id), original)
        send([replacement], at: 1.8)
        XCTAssertEqual(mirror.items[display]?.map(\.id), [first.id])
        send([replacement, item("graph", 24)], at: 2.2)
        XCTAssertEqual(Set(try XCTUnwrap(mirror.items[display]).map(\.id)).count, 2)
        mirror.observe(display: display, profileID: "one", rows: [display: .null], agentPID: 1, now: 7.3)
        XCTAssertTrue(mirror.items.isEmpty)
    }

    func testMirrorClockIgnoresRevealAndMissingInkThenAdoptsConfirmedChange() throws {
        let band = CGRect(x: 0, y: 0, width: 40, height: 24)
        let identifier = NativeMenuMirrorItem.clockIdentifier
        let clock = NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: band,
            target: nil, owner: 1, label: "Clock", preferenceID: "MenuBarAgent|" + identifier, nativeIdentifier: identifier)
        let inventory = NativeMenuMirrorDiscovery.Inventory(band: band, items: [clock], unresolvedSlots: [])
        let mirror = NativeMenuMirror()
        mirror.observe(display: band, profileID: "original", rows: [:], agentPID: 1, now: 0)
        func sample(_ color: NSColor?, at time: TimeInterval, hidden: Bool) throws {
            var glyphs = [UUID: NativeMenuMirrorCapture.Glyph]()
            if let color {
                let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.setFillColor(color.cgColor)
                context.fill(band)
                glyphs[clock.id] = .init(image: try XCTUnwrap(context.makeImage()), size: band.size)
            }
            mirror.publish(before: inventory, after: inventory, glyphs: glyphs, offscreen: hidden, now: time, capturedAt: time)
        }
        try sample(.black, at: 0.1, hidden: true)
        XCTAssertEqual(mirror.settingsPalette, .darkInk)
        try sample(.white, at: 0.5, hidden: false)
        try sample(.white, at: 1, hidden: false)
        try sample(nil, at: 1.5, hidden: false)
        XCTAssertEqual(mirror.palette(on: band), .darkInk)
        XCTAssertEqual(mirror.continuityDiagnostic, "deferred=1 layoutChanges=0 paletteChanges=0")
        try sample(.white, at: 2, hidden: true)
        XCTAssertEqual(mirror.settingsPalette, .darkInk)
        try sample(.white, at: 3, hidden: true)
        XCTAssertEqual(mirror.settingsPalette, .lightInk)
        try sample(nil, at: 4, hidden: false)
        XCTAssertEqual(mirror.settingsPalette, .lightInk)
        try sample(nil, at: 8.1, hidden: false)
        XCTAssertNil(mirror.settingsPalette)
        XCTAssertNil(mirror.clock(on: band)?.glyph)
        try sample(.black, at: 9, hidden: true)
        mirror.observe(display: band, profileID: "different", rows: [:], agentPID: 1, now: 9.1)
        XCTAssertNil(mirror.palette(on: band))
    }
}
