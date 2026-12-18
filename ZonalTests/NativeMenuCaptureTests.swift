import AppKit
import ApplicationServices
import XCTest
@testable import Zonal

extension ZoneTabTests {
    func testVisibleCaptureIsRestrictedToConfirmedStatusItems() throws {
        let band = CGRect(x: -1000, y: 120, width: 1000, height: 30)
        let first = CGRect(x: -160, y: 120, width: 25, height: 30)
        let last = CGRect(x: -125, y: 120, width: 100, height: 30)
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let menu = ZoneTabVisibleWindow(key: .init(pid: 70, number: 12), frame: band, level: level, ownerName: "Window Server")
        let popup = ZoneTabVisibleWindow(key: .init(pid: 80, number: 13), frame: last, level: level + 1)
        func regions(_ items: [CGRect], windows: [ZoneTabVisibleWindow]) -> [CGRect] {
            NativeMenuMirrorCapture.visibleRegions(for: items, in: band, agentPID: 71, windows: windows)
        }
        XCTAssertEqual(regions([first, last], windows: [menu]), [first.union(last)])
        XCTAssertEqual(regions([first.offsetBy(dx: 0, dy: -10), last], windows: [menu]), [last])
        XCTAssertEqual(regions([first, last], windows: [popup, menu]), [first])
        XCTAssertTrue(regions([first, last], windows: []).isEmpty)
        let zonal = ZoneTabVisibleWindow(key: .init(pid: 72, number: 15), frame: first, level: level + 1)
        XCTAssertEqual(regions([first, last], windows: [zonal, menu]), [last])
        XCTAssertEqual(regions([first, last], windows: [menu, zonal]), [first.union(last)])

        let edgeIndicator = ZoneTabVisibleWindow(key: .init(pid: 70, number: 14),
            frame: CGRect(x: -27, y: 1 + band.minY, width: 28, height: 28), level: 2_147_483_630, ownerName: "Window Server")
        XCTAssertEqual(regions([first, last], windows: [edgeIndicator, menu]), [first],
                       "A two-point overlap at the right edge must not block earlier items")
        let betweenItems = ZoneTabVisibleWindow(key: .init(pid: 80, number: 15),
            frame: CGRect(x: -134, y: band.minY, width: 8, height: 30), level: level + 1)
        XCTAssertEqual(regions([first, last], windows: [betweenItems, menu]), [first, last])
    }

    func testMenuCaptureKeepsCurrentArtworkAndUsesTheSameImageInSettings() throws {
        let slot = CGRect(x: 0, y: 0, width: 40, height: 24)
        func frame(accent: NSColor, isolated: Bool, width: CGFloat = 12) throws -> NativeMenuMirrorCapture.Frame {
            let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            if !isolated {
                context.setFillColor(NSColor(white: 0.65, alpha: 1).cgColor)
                context.fill(slot)
            }
            context.setFillColor(NSColor.black.cgColor)
            context.fill(CGRect(x: 12, y: 9, width: width, height: 6))
            context.setFillColor(accent.cgColor)
            context.fill(CGRect(x: 5, y: 9, width: 4, height: 6))
            return .init(image: try XCTUnwrap(context.makeImage()), band: slot, isolated: isolated)
        }
        let hidden = try frame(accent: .black, isolated: true, width: 18)
        let visible = try frame(accent: .systemCyan, isolated: false)
        let sources = NativeMenuMirrorCapture.Sources(isolated: hidden, onScreen: [visible])
        let first = try XCTUnwrap(sources.icon(for: slot))
        let next = try XCTUnwrap(sources.icon(for: slot, offscreen: true))
        let screenshot = NSBitmapImageRep(cgImage: first.image)
        let accent = try XCTUnwrap(screenshot.colorAt(x: 6, y: 3)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(accent.greenComponent - accent.redComponent, 0.5)
        XCTAssertEqual(try XCTUnwrap(screenshot.colorAt(x: 2, y: 3)).alphaComponent, 0, accuracy: 0.01)

        let item = NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: slot,
            target: nil, owner: nil, label: "Calendar", preferenceID: "example|calendar", nativeIdentifier: "calendar")
        let inventory = NativeMenuMirrorDiscovery.Inventory(band: slot, items: [item], unresolvedSlots: [])
        var preferred = NativeMenuMirrorCapture.Sources(isolated: hidden)
        XCTAssertTrue(preferred.missingFrames(in: inventory).isEmpty, "A complete transparent source needs no screen capture")
        let fresh = NativeMenuMirrorItem(id: UUID(), slot: item.slot, frame: slot, target: nil, owner: nil,
                                        label: item.label, preferenceID: item.preferenceID, nativeIdentifier: item.nativeIdentifier)
        let reread = NativeMenuMirrorDiscovery.Inventory(band: slot, items: [fresh], unresolvedSlots: [])
        let cached = preferred.glyphs(before: inventory, after: reread, offscreen: false, preferIsolated: true)
        XCTAssertTrue(cached[fresh.id]?.image === preferred.prepared[item.id]?.image)
        XCTAssertTrue(try XCTUnwrap(cached[fresh.id]).matchesImage(next))
        let missing = NativeMenuMirrorItem(id: UUID(), slot: item.slot, frame: slot.offsetBy(dx: 40, dy: 0),
                                          target: nil, owner: nil, label: "Second")
        let partial = NativeMenuMirrorDiscovery.Inventory(band: slot.union(missing.frame), items: [item, missing], unresolvedSlots: [])
        XCTAssertEqual(preferred.missingFrames(in: partial), [missing.frame])
        let replaced = NativeMenuMirrorDiscovery.Inventory(band: slot, items: [missing], unresolvedSlots: [])
        XCTAssertTrue(preferred.glyphs(before: inventory, after: replaced, offscreen: false, preferIsolated: true).isEmpty)
        let sibling = NativeMenuMirrorItem(id: UUID(), slot: item.slot, frame: slot.offsetBy(dx: 20, dy: 0),
                                          target: nil, owner: 44, label: "Overlapping")
        let overlap = NativeMenuMirrorDiscovery.Inventory(band: slot, items: [item, sibling], unresolvedSlots: [])
        for (before, after) in [(overlap, inventory), (inventory, overlap), (overlap, overlap)] {
            for preferIsolated in [true, false] {
                XCTAssertNil(preferred.glyphs(before: before, after: after, offscreen: false,
                                              preferIsolated: preferIsolated)[item.id])
            }
        }
        let revealed = try XCTUnwrap(sources.glyphs(before: inventory, after: inventory, offscreen: false,
                                                  preferIsolated: true)[item.id])
        XCTAssertTrue(revealed.matchesImage(next), "Revealing an auto-hidden bar keeps using its independent layer")
        let fallback = NativeMenuMirrorCapture.Sources(isolated: nil, onScreen: [visible])
        XCTAssertTrue(try XCTUnwrap(fallback.glyphs(before: inventory, after: inventory, offscreen: false,
                                                  preferIsolated: true)[item.id]).matchesImage(first))
        let captured = item.reusingSlot(from: nil, capture: first)
        let updated = item.reusingSlot(from: captured, capture: next)
        XCTAssertTrue(updated.glyph?.image === next.image, "A new frame must replace the old colors immediately")
        let raw = NSBitmapImageRep(cgImage: next.image)
        XCTAssertLessThan(try XCTUnwrap(raw.colorAt(x: 6, y: 3)?.usingColorSpace(.sRGB)).greenComponent, 0.05)
        XCTAssertGreaterThan(try XCTUnwrap(raw.colorAt(x: 28, y: 3)).alphaComponent, 0.95)
        XCTAssertEqual(updated.icon()?.isTemplate, false)
        let mirror = NativeMenuMirror(items: [slot: [updated]])
        XCTAssertTrue(mirror.settingsItems()[item.preferenceID]?.glyph?.image === next.image)
        XCTAssertNil(mirror.settingsPalette, "Only the clock may choose the appearance")
    }

    func testVisibleCaptureKeepsColoredBadgeThatTouchesBothSideMargins() throws {
        let frame = CGRect(x: 0, y: 0, width: 40, height: 24)
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor(white: 0.65, alpha: 1).cgColor)
        context.fill(frame)
        context.setFillColor(NSColor.green.cgColor)
        context.fill(CGRect(x: 0, y: 4, width: 40, height: 16))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 15, y: 8, width: 10, height: 8))
        let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()), frame: frame, band: frame))
        let pixels = NSBitmapImageRep(cgImage: glyph.image)
        let plate = try XCTUnwrap(pixels.colorAt(x: 2, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(plate.greenComponent - plate.redComponent, 0.65)
        XCTAssertGreaterThan(plate.alphaComponent, 0.95)
    }

    func testNativeMenuRowKeepsCapturedControlPositions() {
        let ax = AXUIElementCreateApplication(getpid())
        func item(_ identifier: String, x: CGFloat, width: CGFloat) -> NativeMenuMirrorItem {
            let frame = CGRect(x: x, y: 0, width: width, height: 24)
            return NativeMenuMirrorItem(id: UUID(), slot: ax, frame: frame, target: nil, owner: nil, label: identifier,
                                        preferenceID: "MenuBarAgent|" + identifier, nativeIdentifier: identifier)
        }
        let first = item("widget.first", x: 0, width: 40)
        let battery = item("com.apple.menuextra.battery", x: 47, width: 24)
        let search = item("search", x: 78, width: 20)
        let clock = item("com.apple.menuextra.clock", x: 102, width: 110)
        let captured = [first, battery, search, clock]
        let row = NativeMenuMirrorStrip.orderedEntries(ordered: captured, mirrors: [search, first],
            controls: [.battery], artwork: [.battery: battery.id], clock: clock.id)
        XCTAssertEqual(row, [.mirror(first.id), .control(.battery), .mirror(search.id), .clock(clock.id)])
        let arranged = NativeMenuMirrorStrip.orderedEntries(ordered: [clock, search, battery, first],
            mirrors: [search], controls: [.battery], artwork: [.battery: battery.id], clock: clock.id)
        XCTAssertEqual(arranged, [.clock(clock.id), .mirror(search.id), .control(.battery)])
    }

    func testNativeMenuKeepsNeutralAndTranslucentDetails() throws {
        let slot = CGRect(x: 0, y: 0, width: 44, height: 24)
        func image(_ draw: (CGContext) -> Void) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(data: nil, width: 44, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            draw(context)
            return try XCTUnwrap(context.makeImage())
        }
        let battery = try image { context in
            context.setFillColor(NSColor(white: 0.67, alpha: 1).cgColor)
            context.fill(slot)
            context.setFillColor(NSColor.black.cgColor)
            context.fill(CGRect(x: 12, y: 7, width: 20, height: 10))
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 21, y: 9, width: 3, height: 6))
        }
        let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: battery, frame: slot, band: slot))
        let tone = NSBitmapImageRep(cgImage: glyph.image)
        XCTAssertGreaterThan(try XCTUnwrap(tone.colorAt(x: 22, y: tone.pixelsHigh / 2)?.usingColorSpace(.sRGB)).redComponent, 0.9)
        XCTAssertLessThan(try XCTUnwrap(tone.colorAt(x: 16, y: tone.pixelsHigh / 2)?.usingColorSpace(.sRGB)).redComponent, 0.1)

        let graph = try image { context in
            context.setFillColor(NSColor(white: 0.75, alpha: 0.6).cgColor)
            context.fill(CGRect(x: 2, y: 1, width: 40, height: 22))
            context.setFillColor(NSColor.black.cgColor)
            context.fill(CGRect(x: 5, y: 11, width: 31, height: 2))
        }
        let graphGlyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: graph, frame: slot, band: slot, isolated: true))
        let item = NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: slot,
            target: nil, owner: nil, label: "Graph", glyph: graphGlyph)
        XCTAssertEqual(item.icon()?.isTemplate, false)
        XCTAssertEqual(item.icon()?.size, CGSize(width: 40, height: 22))

    }

    func testNativeMenuMirrorUsesBackingScaleAndFitsAvailableWidth() throws {
        let band = CGRect(x: -300, y: 120, width: 100, height: 24)
        let item = CGRect(x: -290, y: 120, width: 20, height: 24)
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 48, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 48))
        let blank = try XCTUnwrap(context.makeImage())
        XCTAssertNil(NativeMenuMirrorCapture.icon(from: blank, frame: item, band: band))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 30, y: 12, width: 8, height: 20))
        let crop = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()), frame: item, band: band))
        XCTAssertEqual(crop.image.width, 40)
        XCTAssertEqual(crop.image.height, 20)
        XCTAssertEqual(crop.size, CGSize(width: 20, height: 10))
        let bitmap = NSBitmapImageRep(cgImage: crop.image)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 14, y: 12)).alphaComponent, 1)
        XCTAssertNil(NativeMenuMirrorCapture.pixelRect(for: item.offsetBy(dx: -15, dy: 0), in: band,
                                                        size: CGSize(width: 200, height: 48)))
    }

    func testNativeMenuFittingReservesSpaceBetweenItems() {
        XCTAssertEqual(NativeMenuMirrorStrip.fitting(widths: [24, 48, 24], available: 136).visible, [0, 1, 2])
        XCTAssertTrue(NativeMenuMirrorStrip.fitting(widths: [24], available: 23).visible.isEmpty)
        let cramped = NativeMenuMirrorStrip.fitting(widths: [34, 200, 24], available: 123)
        XCTAssertEqual(cramped.visible, [0])
        XCTAssertTrue(cramped.showsOverflow)
        XCTAssertEqual(NativeMenuMirrorStrip.fitting(widths: [34, 200, 24], available: 124).visible, [0, 2])
        XCTAssertTrue(NativeMenuMirrorStrip.fitting(widths: [24], available: 43, hasClock: true).visible.isEmpty)
        XCTAssertEqual(NativeMenuMirrorStrip.fitting(widths: [24], available: 44, hasClock: true).visible, [0])
    }

    func testNativeMenuMirrorMapsAHiddenWindowFromItsOnDisplayAXRect() throws {
        let display = CGRect(x: -100, y: 120, width: 100, height: 600)
        let window = CGRect(x: -100, y: 96, width: 100, height: 24)
        let reference = try XCTUnwrap(NativeMenuMirrorCapture.hiddenReferenceBand(for: window, display: display))
        XCTAssertEqual(reference, window.offsetBy(dx: 0, dy: 24))
        XCTAssertNil(NativeMenuMirrorCapture.hiddenReferenceBand(for: window, display: display.offsetBy(dx: -100, dy: 0)))
        XCTAssertNil(NativeMenuMirrorCapture.hiddenReferenceBand(for: window.offsetBy(dx: 0, dy: -100), display: display))
        let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 48, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let item = CGRect(x: -46, y: 120, width: 20, height: 24)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 118, y: 12, width: 12, height: 20))
        let capture = NativeMenuMirrorCapture.Frame(image: try XCTUnwrap(context.makeImage()), band: window, isolated: true)
        let icon = try XCTUnwrap(capture.icon(for: item, relativeTo: reference))
        XCTAssertEqual(icon.image.width, 40)
        XCTAssertEqual(icon.image.height, 20)
        XCTAssertEqual(icon.size, CGSize(width: 20, height: 10))
    }

    func testHiddenMenuWindowMatchesOnlyItsExactOffscreenQuartzRecord() {
        let bounds = CGRect(x: 0, y: -30, width: 5120, height: 30)
        let hidden: [String: Any] = [
            kCGWindowNumber as String: CGWindowID(41), kCGWindowOwnerPID as String: pid_t(51),
            kCGWindowBounds as String: bounds.dictionaryRepresentation
        ]
        let otherWindow = hidden.merging([kCGWindowNumber as String: CGWindowID(42)]) { _, new in new }
        let revealed = hidden.merging([kCGWindowIsOnscreen as String: true]) { _, new in new }
        func matches(_ rows: [[String: Any]], frame: CGRect = bounds, agentPID: pid_t = 51) -> Bool {
            NativeMenuMirrorCapture.matchesWindowServer(id: 41, frame: frame, agentPID: agentPID,
                                                        mustBeHidden: true, entries: rows)
        }
        XCTAssertTrue(matches([otherWindow, hidden]))
        XCTAssertFalse(matches([otherWindow]))
        XCTAssertFalse(matches([revealed]))
        XCTAssertFalse(matches([hidden, hidden]))
        XCTAssertFalse(matches([hidden], frame: bounds.offsetBy(dx: 0, dy: 1)))
        XCTAssertFalse(matches([hidden], agentPID: 52))
    }
}
