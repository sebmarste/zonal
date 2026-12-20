import AppKit
import ApplicationServices
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Zonal

/// Use only the fixture's exact WindowServer IDs. Never capture the desktop,
/// other apps, the Dock or even unrelated test host windows.
@MainActor
enum FixtureWindowCapture {
    static func image(windows: [NSWindow], on screen: NSScreen, rect: CGRect) async throws -> NSBitmapImageRep {
        let content = try await SCShareableContent.currentProcess
        let displayID = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        let display = try XCTUnwrap(content.displays.first { $0.displayID == displayID.uint32Value })
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let sources = content.windows.filter { ids.contains($0.windowID) && $0.owningApplication?.processID == getpid() }
        guard !ids.isEmpty, sources.count == windows.count, Set(sources.map(\.windowID)) == ids else {
            throw XCTSkip("ScreenCaptureKit could not identify every fixture window")
        }
        let filter = SCContentFilter(display: display, including: sources)
        filter.includeMenuBar = false
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.width = Int(rect.width * screen.backingScaleFactor)
        config.height = Int(rect.height * screen.backingScaleFactor)
        config.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return NSBitmapImageRep(cgImage: image)
    }
}

@MainActor
final class ZoneTabPrototypeRenderingTests: XCTestCase {
    private let output = URL(fileURLWithPath: "/tmp/zonal-tab-prototypes-rendering", isDirectory: true)
    private var exportsImages: Bool { ProcessInfo.processInfo.environment["ZONAL_TAB_SCREENSHOTS"] == "1" }

    func testNativeMenuMirrorRendersThroughTheTabPanel() throws {
        let screen = CGRect(x: 0, y: 0, width: 510, height: 300)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen,
                                            scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: screen, edge: .top, topOf: display)
        let snapshot = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [], showsClock: true,
                                       systemControls: .init(isEnabled: true, items: [.volume]), showsNativeMenuItems: true)
        let strip = try XCTUnwrap(snapshot.presentationParts().last)
        let slot = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let source = CGRect(x: 0, y: 0, width: 200, height: 38)
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 76, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 40, y: 4, width: 320, height: 24))
        let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()), frame: source,
                                                               band: source, isolated: true))
        let item = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: source, target: nil, owner: nil, label: "Fixture item")
            .reusingSlot(from: nil, capture: glyph)
        let mirror = NativeMenuMirror(items: [screen: [item]])
        let view = ZoneTabStripView(snapshot: strip, focus: { _ in }, nativeMenuMirror: mirror)
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        panel.setFrame(strip.panelFrame(), display: false)
        let host = ZoneTabHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { views(in: $0) }
        }
        let descendants = views(in: host)
        let buttons = descendants.compactMap { $0 as? NativeMenuMirrorButton }
        XCTAssertEqual(buttons.compactMap(\.toolTip), ["Fixture item"])
        XCTAssertEqual(buttons.first?.image?.size, CGSize(width: 160, height: 12))
        XCTAssertEqual(buttons.first?.imageScaling, .scaleNone)
        XCTAssertEqual(buttons.first?.image?.isTemplate, false)
        XCTAssertNil(buttons.first?.contentTintColor)
        XCTAssertTrue(buttons.allSatisfy(ZoneTabHostingView.isStripControl))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        if exportsImages {
            try save(render(view.background(Color.orange), size: strip.panelFrame().size, appearance: .aqua), name: "native-menu-mirror")
        }
        let button = try XCTUnwrap(buttons.first)
        let bounds = button.convert(button.bounds, to: host)
        XCTAssertEqual(bounds.width, 160)
        let liveViews = descendants.filter { $0 is SystemControlNativeButton || $0 is ZoneTabClockField }
        XCTAssertEqual(liveViews.count, 2)
        for liveView in liveViews {
            XCTAssertEqual(liveView.convert(liveView.bounds, to: host).midY, bounds.midY, accuracy: 1 / panel.backingScaleFactor)
        }
        let control = try XCTUnwrap(liveViews.first { $0 is SystemControlNativeButton })
        let controlBounds = control.convert(control.bounds, to: host)
        XCTAssertEqual(controlBounds.minX - bounds.maxX, 20,
                       accuracy: 1 / panel.backingScaleFactor)
        let gap = CGRect(x: strip.panelFrame().minX + bounds.minX - 1, y: strip.panelFrame().minY,
                         width: bounds.width + 2, height: strip.panelFrame().height)
        let clipped = try XCTUnwrap(strip.partsAroundNativeMenu(row: strip.panelFrame(), occupied: [
            CGRect(x: 0, y: gap.minY, width: gap.minX, height: gap.height),
            CGRect(x: gap.maxX, y: gap.minY, width: screen.maxX - gap.maxX, height: gap.height)
        ]).first { $0.menuBarGap != nil })
        let clippedView = ZoneTabStripView(snapshot: clipped, focus: { _ in }, nativeMenuMirror: mirror)
        let bitmap = try render(clippedView.background(Color.orange), size: clipped.panelFrame().size, appearance: .aqua)
        let pixel = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)
        let center = try XCTUnwrap(pixel?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(center.redComponent, 0.5, "The mirrored glyph should still draw in its verified gap")
        let middleColumn = bitmap.pixelsWide / 2
        let inkRows = (0..<bitmap.pixelsHigh).filter {
            (bitmap.colorAt(x: middleColumn, y: $0)?.usingColorSpace(.deviceRGB)?.redComponent ?? 1) < 0.5
        }
        let first = try XCTUnwrap(inkRows.first)
        let last = try XCTUnwrap(inkRows.last)
        XCTAssertEqual(first, bitmap.pixelsHigh - 1 - last, accuracy: 1, "Visible ink has equal top and bottom padding")
        if exportsImages { try save(bitmap, name: "native-menu-mirror-gap") }
    }

    func testNativeMenuMirrorDispatchesOnePressOnMouseUp() throws {
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        panel.setFrame(CGRect(x: 80, y: 120, width: 100, height: 40), display: false)
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        panel.contentView = content
        let button = NativeMenuMirrorButton(frame: CGRect(x: 10, y: 5, width: 30, height: 24))
        content.addSubview(button)
        panel.orderFrontRegardless()
        var presses = 0
        var anchor: CGRect?
        button.press = { anchor = $0; presses += 1 }
        func send(_ type: NSEvent.EventType, x: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 15), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            NSApp.sendEvent(event)
        }
        try send(.leftMouseDown, x: 25)
        XCTAssertEqual(presses, 0)
        try send(.leftMouseUp, x: 25)
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(anchor, panel.convertToScreen(button.convert(button.bounds, to: nil)))
        try send(.leftMouseDown, x: 25)
        try send(.leftMouseUp, x: 80)
        XCTAssertEqual(presses, 1)
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertEqual(presses, 2)
    }

    func testNativeMenuSettingsReflowsBeforeSavingTheDrag() async throws {
        let frame = CGRect(x: 0, y: 0, width: 178, height: 24)
        func item(_ name: String, color: NSColor, width: CGFloat) throws -> NativeMenuMirrorItem {
            let context = try XCTUnwrap(CGContext(data: nil, width: 178, height: 24, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 4, y: 6, width: width, height: 12))
            let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()),
                                                                  frame: frame, band: frame, isolated: true))
            return NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: frame,
                                        target: nil, owner: nil, label: name, preferenceID: "test|" + name,
                                        nativeIdentifier: name, glyph: glyph)
        }
        let red = try item("Red", color: .red, width: 146)
        let blue = try item("Blue", color: .blue, width: 46)
        let green = try item("Green", color: .green, width: 30)
        let mirror = NativeMenuMirror(items: [frame: [red, blue, green]])
        let initial: [NativeMenuItemPreference] = [.init(id: red.preferenceID), .init(id: blue.preferenceID),
                                                  .init(id: green.preferenceID, isVisible: false)]
        var saved = initial
        let pane = NativeMenuMirrorSettings(mirror: mirror, preferences: Binding(get: { saved }, set: { saved = $0 }),
                                            profileID: "fixture", nativeMenuBundleIDs: .constant(nil))
            .environment(\.colorScheme, .light)
        let host = NSHostingView(rootView: pane)
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 80, y: 120, width: 560, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        func marker(_ component: Int) throws -> CGRect {
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let strideSize = max(1, Int(window.backingScaleFactor))
            var bounds = CGRect.null
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: strideSize) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: strideSize) {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let channels = [c.redComponent, c.greenComponent, c.blueComponent]
                    // Display profile conversion can mix substantial red into a saturated blue marker.
                    guard channels[component] > 0.8,
                          channels.enumerated().allSatisfy({ $0.offset == component || channels[component] - $0.element > 0.55 })
                    else { continue }
                    let py = CGFloat(y) / window.backingScaleFactor
                    let position = host.convert(CGPoint(x: CGFloat(x) / window.backingScaleFactor,
                        y: host.isFlipped ? py : host.bounds.height - py), to: nil)
                    bounds = bounds.union(CGRect(origin: position, size: CGSize(width: 1, height: 1)))
                }
            }
            XCTAssertFalse(bounds.isNull, "Expected visible color marker \(component)")
            return bounds
        }

        func pointer(_ type: NSEvent.EventType, at location: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            NSApp.sendEvent(event)
        }

        let first = try marker(0)
        let second = try marker(2)
        XCTAssertEqual(first.width, 146, accuracy: 1, "Captured previews render at their full point width")
        try pointer(.leftMouseDown, at: CGPoint(x: first.midX, y: first.midY))
        let afterSecond = CGPoint(x: second.maxX + 24, y: second.midY)
        try pointer(.leftMouseDragged, at: afterSecond)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(saved, initial, "Dragging previews the order without writing preferences")
        XCTAssertEqual(try marker(2).minX, first.minX, accuracy: 2, "The neighbor fills the vacated slot during the drag")
        try pointer(.leftMouseUp, at: afterSecond)
        XCTAssertEqual(saved.map(\.id), [blue.preferenceID, red.preferenceID, green.preferenceID])

        try await Task.sleep(for: .milliseconds(180))
        let hidden = try marker(1)
        let nowFirst = try marker(2)
        let beforeFirst = CGPoint(x: nowFirst.minX + 8, y: nowFirst.midY)
        try pointer(.leftMouseDown, at: CGPoint(x: hidden.midX, y: hidden.midY))
        try pointer(.leftMouseDragged, at: beforeFirst)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(saved.filter(\.isVisible).map(\.id), [blue.preferenceID, red.preferenceID])
        XCTAssertGreaterThan(try marker(2).minX, nowFirst.minX + 20, "The bar opens space for an item dragged from the bucket")
        try pointer(.leftMouseUp, at: beforeFirst)
        XCTAssertEqual(saved.filter(\.isVisible).map(\.id), [green.preferenceID, blue.preferenceID, red.preferenceID])
    }

    func testNativeMenuPalettePairsTheCapturedForegroundWithItsOwnBackground() throws {
        let screen = CGRect(x: 0, y: 0, width: 440, height: 300)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: screen.insetBy(dx: 8, dy: 8), edge: .top, topOf: display)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout,
                                    items: [], showsClock: true, showsNativeMenuItems: true, nativeMenuPaletteEnabled: true)
        let parts = model.presentationParts()
        var backing = try XCTUnwrap(parts.first { $0.part == .backing })
        var strip = try XCTUnwrap(parts.last)
        let panel = backing.panelFrame()
        let slot = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let frame = CGRect(x: 0, y: 0, width: 32, height: 24)
        func item(color: NSColor, nativeIdentifier: String? = nil, flattened: Bool = false) throws -> NativeMenuMirrorItem {
            let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            if flattened {
                context.setFillColor(NSColor(white: 0.12, alpha: 1).cgColor)
                context.fill(frame)
                context.setFillColor(NSColor(srgbRed: 0.19, green: 0.10, blue: 0.04, alpha: 1).cgColor)
                context.fill(CGRect(x: 16, y: 0, width: 16, height: 24))
                context.setFillColor(NSColor.cyan.cgColor)
                context.fill(CGRect(x: 4, y: 10, width: 3, height: 3))
            }
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 8, y: 6, width: 16, height: 12))
            let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()), frame: frame,
                                                                   band: frame, isolated: !flattened))
            return NativeMenuMirrorItem(id: UUID(), slot: slot, frame: frame, target: nil, owner: nil, label: "Sample",
                                        preferenceID: "MenuBarAgent|" + (nativeIdentifier ?? "Sample"),
                                        nativeIdentifier: nativeIdentifier, glyph: glyph)
        }
        var backingBrightness: [CGFloat] = []
        for expected in [NativeMenuPalette.lightInk, .darkInk] {
            let clock = try item(color: expected.foreground, nativeIdentifier: "com.apple.menuextra.clock")
            let legible = try item(color: expected == .lightInk ? .cyan : .blue)
            let lowContrast = try item(color: expected == .lightInk
                ? NSColor(srgbRed: 0.30, green: 0.10, blue: 0.10, alpha: 1) : .yellow)
            let flattened = try item(color: .white, flattened: true)
            let mirror = NativeMenuMirror(items: [screen: [clock, legible, lowContrast, flattened]])
            let palette = try XCTUnwrap(mirror.palette(on: screen))
            XCTAssertEqual(palette, expected)
            XCTAssertEqual(legible.icon()?.isTemplate, false)
            XCTAssertEqual(lowContrast.icon()?.isTemplate, false)
            XCTAssertEqual(clock.icon()?.isTemplate, false)
            XCTAssertEqual(flattened.icon()?.isTemplate, false)
            let recovered = NSBitmapImageRep(cgImage: try XCTUnwrap(flattened.glyph?.image))
            let accent = try XCTUnwrap(recovered.colorAt(x: 5, y: 6)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(accent.greenComponent - accent.redComponent, 0.5)
            XCTAssertGreaterThan(accent.blueComponent - accent.redComponent, 0.5)

            backing.nativeMenuWallpaperShade = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 122)
            strip.nativeMenuWallpaperShade = backing.nativeMenuWallpaperShade
            let noClock = NativeMenuMirror(items: [screen: [legible, lowContrast, flattened]])
            XCTAssertNil(noClock.palette(on: screen))
            let canvas = ZStack(alignment: .topLeading) {
                Color(nsColor: .systemOrange)
                ZoneTabStripView(snapshot: backing, focus: { _ in }, nativeMenuMirror: mirror)
                ZoneTabStripView(snapshot: strip, focus: { _ in }, nativeMenuMirror: mirror)
                    .offset(x: strip.panelFrame().minX - panel.minX, y: strip.panelFrame().minY - panel.minY)
            }
            let bitmap = try render(canvas, size: panel.size, appearance: .aqua)
            let band = try XCTUnwrap(layout.menuBarSpace?.band)
            func pixel(x: CGFloat, y: CGFloat) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide) / panel.width),
                                             y: Int(y * CGFloat(bitmap.pixelsHigh) / panel.height))?.usingColorSpace(.sRGB))
            }
            let field = try pixel(x: band.minX - panel.minX + 28, y: band.midY - panel.minY)
            // On a dark strip adjacent samples can quantize to the same 8-bit value.
            let upperField = try pixel(x: band.minX - panel.minX + 28, y: band.minY - panel.minY + 4)
            let lowerField = try pixel(x: band.minX - panel.minX + 28, y: band.maxY - panel.minY - 5)
            XCTAssertGreaterThanOrEqual(field.redComponent, upperField.redComponent)
            XCTAssertLessThanOrEqual(field.redComponent, lowerField.redComponent)
            let midShade = try pixel(x: band.minX - panel.minX + 28,
                                     y: XCTUnwrap(backing.nativeMenuWallpaperShade).midY - panel.minY)
            let behindWindow = try pixel(x: band.minX - panel.minX + 28, y: panel.height / 2)
            XCTAssertLessThan(lowerField.redComponent, midShade.redComponent, "The shade must fade over the panel")
            XCTAssertLessThan(midShade.redComponent, behindWindow.redComponent, "The shade must fall off below the strip")
            backingBrightness.append(behindWindow.redComponent)
            let luminance = NativeMenuPalette.luminance(red: Int((field.redComponent * 255).rounded()),
                green: Int((field.greenComponent * 255).rounded()), blue: Int((field.blueComponent * 255).rounded()))
            let contrast = expected == .lightInk ? 1.05 / (luminance + 0.05) : (luminance + 0.05) / 0.05
            XCTAssertGreaterThanOrEqual(contrast, 4.5, "Check the composited backing against its text color")
            let corner = try pixel(x: 1, y: 1)
            XCTAssertGreaterThan(corner.redComponent - corner.blueComponent, 0.25, "Rounded corners must reveal the backdrop")
            if exportsImages { try save(bitmap, name: expected == .lightInk ? "native-palette-white" : "native-palette-black") }
        }
        XCTAssertLessThan(backingBrightness[0], backingBrightness[1] - 0.25, "The material below the strip follows the native appearance too")
    }

    func testNativeArtworkUsesExistingSystemButtonsAndIgnoresInputlessCopies() throws {
        let screen = CGRect(x: 0, y: 0, width: 650, height: 300)
        let visible = CGRect(x: 0, y: 24, width: 650, height: 276)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: visible,
                                            scale: 2, menuBarAutoHides: false, menuBarHeight: 24)
        let snapshot = ZoneTabSnapshot(zoneID: .main, edge: .top,
            layout: ZoneTabLayout(zoneFrame: visible, edge: .top, topOf: display), items: [], showsClock: true,
            systemControls: .init(isEnabled: true, items: [.volume, .bluetooth, .network]),
            statusDisplayFrame: screen, showsNativeMenuItems: true)
        let strip = try XCTUnwrap(snapshot.presentationParts().last)
        XCTAssertNil(strip.layout.menuBarSpace)
        XCTAssertEqual(strip.part, .standard)
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 7, y: 8, width: 12, height: 9))
        context.setFillColor(NSColor.systemCyan.cgColor)
        context.fill(CGRect(x: 5, y: 9, width: 2, height: 4))
        let source = CGRect(x: 0, y: 0, width: 24, height: 24)
        let glyph = try XCTUnwrap(NativeMenuMirrorCapture.icon(from: try XCTUnwrap(context.makeImage()), frame: source,
                                                              band: source, isolated: true))
        func item(_ identifier: String) -> NativeMenuMirrorItem {
            NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: source, target: nil,
                owner: nil, label: identifier, preferenceID: "MenuBarAgent|" + identifier, nativeIdentifier: identifier, glyph: glyph)
        }
        let volume = item("com.apple.menuextra.sound")
        let network = item("com.apple.menuextra.wifi")
        let battery = item("com.apple.menuextra.battery")
        let clock = item("com.apple.menuextra.clock")
        let custom = item("example.custom-item")
        let mirror = NativeMenuMirror(items: [screen: [volume, network, clock, custom]])
        let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: strip, focus: { _ in }, nativeMenuMirror: mirror))
        host.sizingOptions = []
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        panel.setFrame(strip.panelFrame(), display: false)
        panel.contentView = host
        panel.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let buttons = panel.clickableControls(of: SystemControlNativeButton.self)
        let nativeVolume = try XCTUnwrap(buttons.first { $0.items == [.volume] })
        XCTAssertTrue(nativeVolume.usesNativeArtwork)
        XCTAssertTrue(nativeVolume.displayedGlyph === glyph.image)
        XCTAssertNil(nativeVolume.contentTintColor)
        XCTAssertEqual(buttons.first { $0.items == [.bluetooth] }?.usesNativeArtwork, false)
        let nativeNetwork = try XCTUnwrap(buttons.first { $0.items == [.network] })
        XCTAssertTrue(nativeNetwork.usesNativeArtwork)
        XCTAssertEqual(nativeNetwork.frame.width, network.buttonWidth, accuracy: 1)
        XCTAssertEqual(panel.clickableControls(of: NativeMenuMirrorButton.self).compactMap(\.toolTip), [custom.label])
        let textClock = try XCTUnwrap(panel.clickableControls(of: ZoneTabClockField.self).first)
        XCTAssertFalse(textClock.stringValue.isEmpty)
        XCTAssertNotNil(textClock.press)
        XCTAssertNil(NativeMenuMirrorItem.artwork(in: [volume, volume], matching: { $0.systemControl == .volume }))
        XCTAssertEqual(battery.systemControl, .battery)
        var hidden = strip
        hidden.nativeMenuItemPreferences = [
            .init(id: volume.preferenceID, isVisible: false),
            .init(id: clock.preferenceID, isVisible: false)
        ]
        host.rootView = ZoneTabStripView(snapshot: hidden, focus: { _ in }, nativeMenuMirror: mirror)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.clickableControls(of: SystemControlNativeButton.self).contains { $0.items == [.volume] })
        XCTAssertTrue(panel.clickableControls(of: ZoneTabClockField.self).isEmpty)

        panel.ignoresMouseEvents = true
        XCTAssertTrue(panel.clickableControls(of: SystemControlNativeButton.self).isEmpty)
    }

    func testReclaimedMenuBarRendersOneRoundedBacking() throws {
        let screen = CGRect(x: 0, y: 0, width: 1500, height: 500)
        let left = CGRect(x: 0, y: 0, width: 660, height: 38)
        let right = CGRect(x: 840, y: 0, width: 660, height: 38)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen, scale: 2,
            menuBarAutoHides: true, menuBarHeight: 24, notchAreas: [left, right], notchDepth: 38)
        let layout = ZoneTabLayout(zoneFrame: display.placementFrame, edge: .top, topOf: display)
        let items = ["Zonal / Configure Menu Bar and Notch Space", "Ardia", "Ardia", "~", "Ardia", "Downloads"]
            .enumerated().map { index, title in
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(index + 1), zoneID: .main)
            item.title = title
            item.isActive = index == 0
            return item
        }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items, showsClock: true,
            systemControls: .init(isEnabled: true, items: [.volume, .bluetooth, .network]))
        let parts = model.presentationParts()
        let backing = try XCTUnwrap(parts.first { $0.part == .backing })
        let footprint = backing.panelFrame()
        let surface = try XCTUnwrap(backing.backingSurface).offsetBy(dx: -footprint.minX, dy: -footprint.minY)
        let bitmap = try render(ZoneTabStripView(snapshot: backing, focus: { _ in }),
                                size: footprint.size, appearance: .aqua)
        func alpha(_ point: CGPoint) throws -> CGFloat {
            let x = Int(point.x / footprint.width * CGFloat(bitmap.pixelsWide))
            let y = Int(point.y / footprint.height * CGFloat(bitmap.pixelsHigh))
            return try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent
        }
        XCTAssertEqual(parts.filter { $0.backingSurface != nil }.count, 1)
        XCTAssertLessThan(try alpha(CGPoint(x: 1, y: 1)), 0.01)
        XCTAssertGreaterThan(try alpha(CGPoint(x: surface.midX, y: surface.minY + 16)), 0.99,
                             "The frame's material continues between the tab and control regions")
        for lane in [left, right] {
            XCTAssertLessThan(try alpha(CGPoint(x: lane.midX - footprint.minX, y: surface.minY + 16)), 0.01,
                              "The frost belongs to the raised lane alone")
        }
        let shadow = try alpha(CGPoint(x: surface.midX, y: surface.maxY + 2))
        XCTAssertGreaterThan(shadow, 0.005)
        XCTAssertLessThan(shadow, 0.3)
        if exportsImages {
            let canvas = ZStack(alignment: .topLeading) {
                Color(red: 0.12, green: 0.55, blue: 0.54)
                ForEach(parts, id: \.part) { part in
                    ZoneTabStripView(snapshot: part, focus: { _ in })
                        .offset(x: part.panelFrame().minX + 18, y: part.panelFrame().minY + 18)
                }
                RoundedRectangle(cornerRadius: 16).fill(.white)
                    .frame(width: layout.windowFrame.width, height: layout.windowFrame.height)
                    .offset(x: layout.windowFrame.minX + 18, y: layout.windowFrame.minY + 18)
            }
            .frame(width: screen.width + 36, height: 120, alignment: .topLeading)
            .clipped()
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let bitmap = try render(canvas, size: CGSize(width: screen.width + 36, height: 120),
                                        appearance: appearance)
                try save(bitmap, name: appearance == .aqua ? "notch-menu-bar" : "notch-menu-bar-dark")
            }
        }
    }

    func testAllStylesRenderWithClearCornersAndUnclippedShadows() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for style in ZoneTabStyle.allCases {
                for edge in ZoneTabEdge.allCases {
                    let model = snapshot(style: style, edge: edge)
                    let panel = model.panelFrame()
                    let bitmap = try render(ZoneTabStripView(snapshot: model, focus: { _ in }),
                                            size: panel.size, appearance: appearance)
                    let name = "\(style.rawValue)-\(edge.rawValue)-\(appearance == .darkAqua ? "dark" : "light")"
                    if exportsImages { try save(bitmap, name: name) }
                    func alpha(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                        let px = min(bitmap.pixelsWide - 1, max(0, Int(x / panel.width * CGFloat(bitmap.pixelsWide))))
                        let py = min(bitmap.pixelsHigh - 1, max(0, Int(y / panel.height * CGFloat(bitmap.pixelsHigh))))
                        return try XCTUnwrap(bitmap.colorAt(x: px, y: py), name).alphaComponent
                    }
                    let strip = model.layout.stripFrame.offsetBy(dx: -panel.minX, dy: -panel.minY)
                    XCTAssertGreaterThan(try alpha(strip.midX, strip.midY), 0.99, name)
                    let surface = style == .shelf ? strip
                        : ZoneTabFrameGeometry(zoneFrame: model.layout.zoneFrame, edge: edge).localSurfaceFrame
                    for point in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: panel.width - 0.5, y: 0.5),
                                  CGPoint(x: 0.5, y: panel.height - 0.5),
                                  CGPoint(x: panel.width - 0.5, y: panel.height - 0.5),
                                  CGPoint(x: surface.midX, y: 0.5),
                                  CGPoint(x: surface.midX, y: panel.height - 0.5),
                                  CGPoint(x: 0.5, y: surface.midY),
                                  CGPoint(x: panel.width - 0.5, y: surface.midY)] {
                        XCTAssertLessThan(try alpha(point.x, point.y), 0.01, "Shadow must fade before panel boundary: \(name)")
                    }
                    let shadow = try alpha(surface.midX, surface.maxY + 2)
                    XCTAssertGreaterThan(shadow, 0.005, "Shadow must render outside the rounded surface: \(name)")
                    XCTAssertLessThan(shadow, 0.3, name)
                }
            }
        }
    }

    func testFlatReclaimedTabsRenderInsideOneRoundedPanel() throws {
        let screen = CGRect(x: 0, y: 0, width: 900, height: 340)
        let display = DisplaySnapshot.Display(id: 1, frame: screen, visibleFrame: screen, scale: 2,
                                            menuBarAutoHides: true, menuBarHeight: 24)
        let zone = Zone(id: .main, name: "Main", frame: .full, tabBorderWidth: 4)
        let zoneFrame = LayoutEngine().zoneFrame(for: zone, in: display.placementFrame, spacing: 8)
        var model = snapshot(style: .frame, edge: .top)
        model.layout = ZoneTabLayout(zoneFrame: zoneFrame, edge: .top, borderWidth: try XCTUnwrap(zone.tabBorderWidth), topOf: display)
        let parts = model.presentationParts()
        XCTAssertEqual(parts.map(\.part), [.backing, .menuBarTabs])
        let combined = try XCTUnwrap(parts.first)
        XCTAssertEqual(combined.backingSurface, screen.insetBy(dx: 8, dy: 8))
        XCTAssertEqual(combined.layout.stripFrame.minY, screen.minY + 8)
        XCTAssertEqual(combined.layout.windowFrame.minY, combined.layout.stripFrame.maxY)
        XCTAssertEqual(combined.layout.windowFrame.minX, screen.minX + 8 + 4)
        let panel = combined.panelFrame()
        let tabs = try XCTUnwrap(parts.last)
        let input = try render(ZoneTabStripView(snapshot: tabs, focus: { _ in }),
                               size: tabs.panelFrame().size, appearance: .aqua)
        XCTAssertLessThan(try XCTUnwrap(input.colorAt(x: 0, y: 0)).alphaComponent, 0.01)
        for y in [1, input.pixelsHigh / 2, input.pixelsHigh - 1] {
            XCTAssertGreaterThan(try XCTUnwrap(input.colorAt(x: input.pixelsWide / 2, y: y)).alphaComponent,
                                 0.99, "Window shadows must not bleed through the strip")
        }
        let view = ZStack(alignment: .topLeading) {
            ZoneTabStripView(snapshot: combined, focus: { _ in })
            ZoneTabStripView(snapshot: tabs, focus: { _ in })
                .offset(x: tabs.panelFrame().minX - panel.minX, y: tabs.panelFrame().minY - panel.minY)
        }
        let bitmap = try render(view, size: panel.size, appearance: .aqua)
        let scale = CGFloat(bitmap.pixelsWide) / panel.width
        let strip = combined.layout.stripFrame.offsetBy(dx: -panel.minX, dy: -panel.minY)
        let backing = try render(ZoneTabStripView(snapshot: combined, focus: { _ in }),
                                 size: panel.size, appearance: .aqua)
        if exportsImages { try save(backing, name: "flat-backing") }
        XCTAssertLessThan(try XCTUnwrap(backing.colorAt(x: Int(strip.midX * scale),
                                                        y: Int(strip.midY * scale))).alphaComponent, 0.01,
                          "The frosted strip must sample the desktop without a second material behind it")
        let corner = try XCTUnwrap(bitmap.colorAt(x: 1, y: 1))
        let center = try XCTUnwrap(bitmap.colorAt(x: Int(strip.midX * scale), y: Int(strip.midY * scale)))
        XCTAssertLessThan(corner.alphaComponent, 0.01)
        XCTAssertGreaterThan(center.alphaComponent, 0.99)
        if exportsImages {
            let preview = ZStack(alignment: .topLeading) {
                Color(red: 0.12, green: 0.55, blue: 0.54)
                view.offset(x: panel.minX, y: panel.minY)
            }
            .frame(width: screen.width, height: screen.height, alignment: .topLeading)
            .clipped()
            try save(render(preview, size: screen.size, appearance: .aqua), name: "flat-reclaimed")
        }
    }

    func testReclaimedFrameBlendsIntoBothExposedWindowCorners() throws {
        let frame = CGRect(x: 0, y: 0, width: 424, height: 240)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let size = CGSize(width: frame.width, height: 104)
        let zones = [CGRect(x: 8, y: 8, width: 200, height: 224),
                     CGRect(x: 216, y: 8, width: 200, height: 224)]
        let parts = zones.enumerated().map { index, zone in
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .top, borderWidth: index == 0 ? 0 : 4, topOf: display)
            return ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [],
                                   nativeMenuWallpaperShade: CGRect(x: 0, y: 0, width: frame.width, height: 122))
                .presentationParts()
        }
        let radii: [CGFloat] = [16, 22]
        let canvas = ZStack(alignment: .topLeading) {
            Color(red: 0.12, green: 0.55, blue: 0.54)
            ForEach(zones.indices, id: \.self) { i in
                let backing = parts[i][0]
                let strip = parts[i][1]
                let window = strip.layout.windowFrame
                let radius = radii[i]
                ZoneTabStripView(snapshot: backing, focus: { _ in }, cornerRadius: radius)
                    .offset(x: backing.panelFrame().minX, y: backing.panelFrame().minY)
                // Native windows cast a shadow across the backing, including the
                // small area visible below the strip on either side of the curve.
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(i == 0 ? Color.indigo : Color.mint)
                    .frame(width: window.width, height: window.height)
                    .shadow(color: .black.opacity(0.55), radius: 10, y: -3)
                    .offset(x: window.minX, y: window.minY)
                ZoneTabStripView(snapshot: strip, focus: { _ in }, cornerRadius: radius)
                    .offset(x: strip.panelFrame().minX, y: strip.panelFrame().minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let bitmap = try render(canvas, size: size, appearance: appearance)
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            func pixel(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            }
            for zone in parts {
                let strip = zone[1].panelFrame()
                let join = strip.maxY
                for x in [strip.minX + 3, strip.maxX - 4] {
                    // Opposing alpha ramps must not open a translucent gap
                    // in the neutral frame over the saturated desktop.
                    for y in 1...14 {
                        let color = try pixel(x, join - CGFloat(y))
                        XCTAssertEqual(color.redComponent, color.greenComponent, accuracy: 0.03)
                    }
                    let above = try pixel(x, join - 1)
                    let below = try pixel(x, join)
                    XCTAssertEqual(above.redComponent, below.redComponent, accuracy: 0.03)
                    XCTAssertEqual(above.greenComponent, below.greenComponent, accuracy: 0.03)
                    XCTAssertEqual(above.blueComponent, below.blueComponent, accuracy: 0.03)
                }
                let corner = try pixel(strip.minX + 1, strip.minY + 1)
                XCTAssertGreaterThan(corner.greenComponent - corner.redComponent, 0.25)
            }
            if exportsImages { try save(bitmap, name: appearance == .aqua ? "joined-corners-light" : "joined-corners-dark") }
        }
    }

    // A real JPEG with a sharp color boundary, plus a different lower half
    // to catch an inverted crop or a fresh image origin in every zone.
    private func wallpaperFixture() throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: 900, height: 340, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.systemGreen.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 340))
        context.setFillColor(NSColor(srgbRed: 0.33, green: 0.78, blue: 0.95, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 170, width: 450, height: 170))
        context.setFillColor(NSColor(srgbRed: 0.96, green: 0.65, blue: 0.39, alpha: 1).cgColor)
        context.fill(CGRect(x: 450, y: 170, width: 450, height: 170))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: url)
        return url
    }

    func testDesktopShadeSurvivesRevealAndDelayedReturnButNotASpaceChange() {
        let frame = CGRect(x: -900, y: -185, width: 900, height: 340)
        let cache = ZoneTabWallpaperCache { _ in nil }
        cache.refresh(displays: [frame], now: 0) {}
        defer { cache.reset() }
        let shade = ZoneTabVisibleWindow(key: .init(pid: 1, number: 2),
            frame: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: 122)),
            level: ZoneTabMenuBarOrdering.wallpaperShadeLevel, ownerName: "Window Server")
        let menu = ZoneTabVisibleWindow(key: .init(pid: 1, number: 3),
            frame: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: 24)),
            level: Int(CGWindowLevelForKey(.mainMenuWindow)))
        cache.updateShades(visible: [shade], now: 0)
        XCTAssertEqual(cache.shades[frame], shade.frame)
        cache.updateShades(visible: [menu], now: 1)
        cache.updateShades(visible: [menu], now: 6)
        cache.updateShades(visible: nil, now: 7)
        cache.updateShades(visible: [], now: 8)
        cache.updateShades(visible: [], now: 8.2)
        XCTAssertEqual(cache.shades[frame], shade.frame)
        cache.updateShades(visible: [shade], now: 8.3)
        cache.updateShades(visible: [], now: 9)
        XCTAssertEqual(cache.shades[frame], shade.frame)
        cache.updateShades(visible: [], now: 10)
        XCTAssertNil(cache.shades[frame])
        cache.updateShades(visible: [shade], now: 11)
        cache.reset()
        XCTAssertTrue(cache.shades.isEmpty)
    }

    func testVerifiedGapTabsKeepPrimaryColorsAndLeaveSpaceBetweenControlsClear() throws {
        let url = try wallpaperFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let frame = CGRect(x: -900, y: -185, width: 900, height: 340)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: frame.insetBy(dx: 8, dy: 8), edge: .top, topOf: display)
        let items = [1, 2].map { id in
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(id), zoneID: .main)
            item.title = "A"
            item.isActive = id == 1
            return item
        }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items,
            nativeMenuWallpaperShade: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: 122)),
            wallpaper: try XCTUnwrap(ZoneTabWallpaper(url: url, clips: true).blurred(for: frame.size)))
        let primary = try XCTUnwrap(model.presentationParts().first { $0.part == .menuBarTabs })
        let panel = primary.panelFrame()
        let block = CGRect(x: panel.maxX - 40, y: panel.minY, width: 40, height: panel.height)
        let gap = try XCTUnwrap(primary.partsAroundNativeMenu(row: panel, occupied: [block]).first { $0.menuBarGap != nil })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            func samples(_ snapshot: ZoneTabSnapshot, background: Color) throws -> [NSColor] {
                let view = ZoneTabStripView(snapshot: snapshot, focus: { _ in }).background(background)
                let bitmap = try render(view, size: snapshot.panelFrame().size, appearance: appearance)
                let scale = CGFloat(bitmap.pixelsWide) / snapshot.panelFrame().width
                let y = Int((snapshot.layout.stripFrame.midY - snapshot.panelFrame().minY) * scale)
                return try [150, 310, 400].map { x in
                    try XCTUnwrap(bitmap.colorAt(x: Int(CGFloat(x) * scale), y: y)?.usingColorSpace(.sRGB))
                }
            }
            let original = try samples(primary, background: .green)
            let white = try samples(gap, background: .white)
            let black = try samples(gap, background: .black)
            for index in [0, 1] {
                for field in [white[index], black[index]] {
                    XCTAssertEqual(original[index].redComponent, field.redComponent, accuracy: 3 / 255)
                    XCTAssertEqual(original[index].greenComponent, field.greenComponent, accuracy: 3 / 255)
                    XCTAssertEqual(original[index].blueComponent, field.blueComponent, accuracy: 3 / 255)
                }
            }
            XCTAssertGreaterThan(white[2].redComponent - black[2].redComponent, 0.95)
        }
    }

    func testVerifiedGapKeepsMirroredIconAndClockStrokeWeight() async throws {
        let frame = CGRect(x: -720, y: 120, width: 720, height: 320)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: frame.insetBy(dx: 8, dy: 8), edge: .top, topOf: display)
        let url = try wallpaperFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [], showsClock: true,
            systemControls: .init(isEnabled: true, items: [.volume]), showsNativeMenuItems: true,
            nativeMenuWallpaperShade: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: 122)),
            wallpaper: try XCTUnwrap(ZoneTabWallpaper(url: url, clips: true).blurred(for: frame.size)))
        let primary = try XCTUnwrap(model.presentationParts().first { $0.part == .menuBarTabs })
        let panel = primary.panelFrame()
        let occupied = CGRect(origin: panel.origin, size: CGSize(width: 80, height: panel.height))
        let gap = try XCTUnwrap(primary.partsAroundNativeMenu(row: panel, occupied: [occupied]).first { $0.menuBarGap != nil })
        let size = gap.panelFrame().size
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let ink = appearance == .aqua ? NSColor.black : NSColor.white
            context.setFillColor(ink.withAlphaComponent(0.5).cgColor)
            context.fillEllipse(in: CGRect(x: 4, y: 4, width: 16, height: 16))
            let glyph = NativeMenuMirrorCapture.Glyph(image: try XCTUnwrap(context.makeImage()), size: CGSize(width: 24, height: 24))
            let items = ["example.custom", "com.apple.menuextra.sound", NativeMenuMirrorItem.clockIdentifier].map { id in
                NativeMenuMirrorItem(id: UUID(), slot: AXUIElementCreateApplication(getpid()), frame: panel, target: nil,
                    owner: nil, label: id, preferenceID: "MenuBarAgent|" + id, nativeIdentifier: id, glyph: glyph)
            }
            let mirror = NativeMenuMirror(items: [frame: items])
            let strip = ZoneTabStripView(snapshot: primary, focus: { _ in }, nativeMenuMirror: mirror)
            let copy = ZoneTabStripView(snapshot: gap, focus: { _ in }, nativeMenuMirror: mirror)
            let started = Date()
            let original = try render(strip, size: panel.size, appearance: appearance)
            let shown = try render(strip.overlay(alignment: .trailing) {
                copy.frame(width: size.width, height: size.height)
            }, size: panel.size, appearance: appearance)
            guard Calendar.current.isDate(started, equalTo: Date(), toGranularity: .minute) else {
                throw XCTSkip("Clock rolled over between renders")
            }
            if exportsImages {
                let mode = appearance == .aqua ? "light" : "dark"
                try save(original, name: "status-\(mode)-hidden")
                try save(shown, name: "status-\(mode)-revealed")
                if ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" {
                    try await captureStatusGap(copy, appearance: appearance, name: "status-\(mode)-contrast")
                }
            }
            let scale = CGFloat(original.pixelsWide) / panel.width
            let y = Int((layout.stripFrame.midY - panel.minY) * scale)
            var changed = 0, inkPixels = 0
            for x in Int((panel.width - 300) * scale)..<Int((panel.width - 6) * scale) {
                for row in (y - Int(8 * scale))..<(y + Int(8 * scale)) {
                    let a = try XCTUnwrap(original.colorAt(x: x, y: row)?.usingColorSpace(.sRGB))
                    let b = try XCTUnwrap(shown.colorAt(x: x, y: row)?.usingColorSpace(.sRGB))
                    if appearance == .aqua ? a.redComponent < 0.6 : a.redComponent > 0.5 { inkPixels += 1 }
                    if abs(a.redComponent - b.redComponent) > 0.03 { changed += 1 }
                }
            }
            XCTAssertGreaterThan(inkPixels, 200)
            XCTAssertEqual(changed, 0, "A second copy must not darken or brighten antialiased edges")
        }
    }

    private func captureStatusGap(_ copy: ZoneTabStripView, appearance: NSAppearance.Name, name: String) async throws {
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let size = copy.snapshot.panelFrame().size
        let frame = CGRect(x: floor(screen.frame.midX - size.width / 2), y: floor(screen.frame.midY),
                           width: size.width, height: size.height)
        let backdrop = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        backdrop.backgroundColor = .systemOrange
        backdrop.orderFrontRegardless()
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil); backdrop.close() }
        panel.appearance = NSAppearance(named: appearance)
        panel.setFrame(frame, display: false)
        let host = ZoneTabHostingView(rootView: copy)
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(panel.clickableControls(of: NativeMenuMirrorButton.self).count, 1)
        XCTAssertEqual(panel.clickableControls(of: SystemControlNativeButton.self).count, 1)
        XCTAssertEqual(panel.clickableControls(of: ZoneTabClockField.self).count, 1)
        let rect = CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        let bitmap = try await FixtureWindowCapture.image(windows: [backdrop, panel], on: screen, rect: rect)
        try save(bitmap, name: name)
    }

    func testWallpaperCacheSharesTheDisplayAndDropsStaleSpaces() async throws {
        let url = try wallpaperFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let left = CGRect(x: -900, y: 0, width: 900, height: 340)
        let main = CGRect(x: 0, y: 0, width: 5120, height: 1440)
        var sources = [main: ZoneTabWallpaper(url: url, clips: true), left: ZoneTabWallpaper(url: url)]
        var reads = 0
        let cache = ZoneTabWallpaperCache { display in
            reads += 1
            return sources[display]
        }
        func refresh(at time: TimeInterval) async {
            let changed = expectation(description: "wallpaper loaded or removed")
            cache.refresh(displays: [main, left], now: time) { changed.fulfill() }
            await fulfillment(of: [changed], timeout: 3)
        }
        await refresh(at: 0)
        let image = try XCTUnwrap(cache[main])
        XCTAssertEqual(image.width, 640)
        XCTAssertEqual(image.height, 180)
        XCTAssertNotNil(cache[left])
        cache.refresh(displays: [main, left], now: 1) { XCTFail("No work on a focus change") }
        XCTAssertEqual(reads, 2)
        sources.removeValue(forKey: left)
        await refresh(at: 6)
        XCTAssertNil(cache[left])
        XCTAssertTrue(cache[main] === image, "An unchanged display reuses the same blur")
        sources[main]?.clips = false
        await refresh(at: 12)
        XCTAssertFalse(cache[main] === image)
        XCTAssertNotNil(cache[main])
        cache.refresh(displays: [main], now: 13) { XCTFail("A cancelled Space must not publish") }
        cache.reset()
        XCTAssertNil(cache[main])
        await refresh(at: 14)
        XCTAssertNotNil(cache[main])
        let original = try Data(contentsOf: url)
        try Data().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: url.path)
        await refresh(at: 20)
        XCTAssertNil(cache[main], "An unreadable replacement must clear the old image")
        try original.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: url.path)
        await refresh(at: 26)
        XCTAssertNotNil(cache[main], "Retry even if a temporary failure did not change file metadata")
    }

    func testWallpaperFrostFollowsTheDisplayAcrossContrastingWindows() throws {
        let url = try wallpaperFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let frame = CGRect(x: -900, y: -185, width: 900, height: 340)
        let wallpaper = try XCTUnwrap(ZoneTabWallpaper(url: url, clips: true).blurred(for: frame.size))
        let display = DisplaySnapshot.Display(id: 2, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let zones = [CGRect(x: 8, y: 8, width: 438, height: 324), CGRect(x: 454, y: 8, width: 438, height: 324)]
        let parts = zones.map { zone in
            let layout = ZoneTabLayout(zoneFrame: zone.offsetBy(dx: frame.minX, dy: frame.minY),
                                       edge: .top, borderWidth: 0, topOf: display)
            return ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [],
                nativeMenuWallpaperShade: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: 122)),
                wallpaper: wallpaper).presentationParts()
        }
        let size = CGSize(width: frame.width, height: 92)
        func scene(swapped: Bool, reduceTransparency: Bool = false) -> some View {
            ZStack(alignment: .topLeading) {
                Color(red: 0.12, green: 0.55, blue: 0.54)
                ForEach(zones.indices, id: \.self) { i in
                    let backing = parts[i][0]
                    let strip = parts[i][1]
                    let window = strip.layout.windowFrame
                    ZoneTabStripView(snapshot: backing, focus: { _ in })
                        .offset(x: backing.panelFrame().minX - frame.minX, y: backing.panelFrame().minY - frame.minY)
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill((i == 0) != swapped ? Color(red: 0.2, green: 0.02, blue: 0.21) : .white)
                        .frame(width: window.width, height: window.height)
                        .shadow(color: .black.opacity(swapped ? 0.2 : 0.7), radius: 12, y: -8)
                        .offset(x: window.minX - frame.minX, y: window.minY - frame.minY)
                    ZoneTabStripView(snapshot: strip, focus: { _ in })
                        .offset(x: strip.panelFrame().minX - frame.minX, y: strip.panelFrame().minY - frame.minY)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            // The runner's accessibility preference can otherwise hide the wallpaper.
            .environment(\._accessibilityReduceTransparency, reduceTransparency)
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let original = try render(scene(swapped: false), size: size, appearance: appearance)
            let swapped = try render(scene(swapped: true), size: size, appearance: appearance)
            let reduced = try render(scene(swapped: false, reduceTransparency: true), size: size, appearance: appearance)
            func pixel(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: x * bitmap.pixelsWide / Int(size.width),
                                             y: y * bitmap.pixelsHigh / Int(size.height))?.usingColorSpace(.sRGB))
            }
            for x in [80, 220, 380, 520, 670, 820] {
                for y in [12, 24, 38] {
                    let a = try pixel(original, x, y)
                    let b = try pixel(swapped, x, y)
                    XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 2 / 255)
                    XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 2 / 255)
                    XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 2 / 255)
                }
            }
            let left = try pixel(original, 220, 24)
            let right = try pixel(original, 670, 24)
            for x in [220, 670] {
                let neutral = try pixel(reduced, x, 24)
                XCTAssertEqual(neutral.redComponent, neutral.blueComponent, accuracy: 2 / 255)
                XCTAssertEqual(neutral.redComponent, neutral.greenComponent, accuracy: 2 / 255)
                XCTAssertEqual(neutral.alphaComponent, 1, accuracy: 1 / 255)
            }
            XCTAssertGreaterThan(left.blueComponent - left.redComponent, 0.08)
            XCTAssertGreaterThan(right.redComponent - right.blueComponent, 0.08)
            // Both sides of the JPEG's sharp boundary must be softened.
            XCTAssertGreaterThan(try pixel(original, 434, 24).redComponent, left.redComponent + 0.015)
            XCTAssertLessThan(try pixel(original, 466, 24).redComponent, right.redComponent - 0.015)
            let corner = try pixel(original, 9, 9)
            XCTAssertGreaterThan(corner.greenComponent - corner.redComponent, 0.25)
            if exportsImages {
                let mode = appearance == .aqua ? "light" : "dark"
                try save(original, name: "wallpaper-" + mode)
                try save(swapped, name: "wallpaper-swapped-" + mode)
            }
        }
    }

    func testReclaimedStripsKeepTheirColorOverContrastingWindowShadows() throws {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 340)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                              scale: 2, menuBarAutoHides: true, menuBarHeight: 24)
        let zones = [CGRect(x: 8, y: 8, width: 200, height: 324),
                     CGRect(x: 216, y: 8, width: 468, height: 324),
                     CGRect(x: 692, y: 8, width: 200, height: 324)]
        let parts = zones.map { zone in
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .top, borderWidth: 0, topOf: display)
            let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [],
                                        nativeMenuWallpaperShade: CGRect(x: 0, y: 0, width: frame.width, height: 122))
            return model.presentationParts()
        }
        let size = CGSize(width: frame.width, height: 56)
        let canvas = ZStack(alignment: .topLeading) {
            Color(red: 0.12, green: 0.55, blue: 0.54)
            ForEach(parts.indices, id: \.self) { i in
                let backing = parts[i][0]
                let strip = parts[i][1]
                let rect = strip.panelFrame()
                ZoneTabStripView(snapshot: backing, focus: { _ in })
                    .offset(x: backing.panelFrame().minX, y: backing.panelFrame().minY)
                Color.white.frame(width: rect.width, height: 20)
                    .shadow(color: .black.opacity([0, 0.9, 0.3][i]), radius: 12, y: -12)
                    .offset(x: rect.minX, y: rect.maxY)
                ZoneTabStripView(snapshot: strip, focus: { _ in })
                    .offset(x: rect.minX, y: rect.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let bitmap = try render(canvas, size: size, appearance: appearance)
            func pixel(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                try XCTUnwrap(bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide) / size.width),
                                             y: Int(y * CGFloat(bitmap.pixelsHigh) / size.height))?.usingColorSpace(.sRGB))
            }
            // Average a patch along one scanline so gradient dithering at a single pixel
            // cannot masquerade as a change in the tint of the whole strip.
            func patch(_ zone: CGRect, _ y: CGFloat) throws -> [CGFloat] {
                let colors = try (-16..<16).map { try pixel(zone.midX + CGFloat($0), y) }
                return [\NSColor.redComponent, \.greenComponent, \.blueComponent].map { channel in
                    colors.reduce(CGFloat.zero) { $0 + $1[keyPath: channel] } / CGFloat(colors.count)
                }
            }
            for y: CGFloat in [12, 24, 37] {
                let reference = try patch(zones[0], y)
                for zone in zones.dropFirst() {
                    for (actual, expected) in zip(try patch(zone, y), reference) {
                        XCTAssertEqual(actual, expected, accuracy: 1 / 255)
                    }
                }
            }
            let corner = try pixel(zones[0].minX + 1, zones[0].minY + 1)
            XCTAssertGreaterThan(corner.greenComponent - corner.redComponent, 0.25)
            if exportsImages { try save(bitmap, name: appearance == .aqua ? "strip-shadow-light" : "strip-shadow-dark") }
        }
    }

    func testWriteSideBySideIllustrations() throws {
        guard exportsImages else { throw XCTSkip("Opt-in illustrations: TEST_RUNNER_ZONAL_TAB_SCREENSHOTS=1.") }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let models = ZoneTabStyle.allCases.map { snapshot(style: $0, edge: .bottom) }
            let preview = HStack(alignment: .top, spacing: 24) {
                ForEach(models, id: \.layout.style) { model in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(model.layout.style.title).font(.headline)
                        ZoneTabPrototypeIllustration(snapshot: model)
                    }
                }
            }
            .padding(24)
            .background(Color(nsColor: .windowBackgroundColor))
            let bitmap = try render(preview, size: CGSize(width: 1112, height: 424), appearance: appearance)
            try save(bitmap, name: "comparison-\(appearance == .darkAqua ? "dark" : "light")-illustration")
        }
    }

    func testLivePrototypeOrdering() async throws {
        try await runLivePrototypeFixtures(capture: false)
    }

    func testLiveHiddenMenuTabsStayAboveTheirBackingAcrossZoneSwitches() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in WindowServer zone switching fixture.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: screen.visibleFrame.midX - 320, y: screen.frame.maxY - screen.visibleFrame.midY - 100,
                           width: 640, height: 200).integral
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                            scale: 1, menuBarAutoHides: true, menuBarHeight: 24)
        func layout(x: CGFloat, width: CGFloat) -> ZoneTabLayout {
            ZoneTabLayout(zoneFrame: CGRect(x: frame.minX + x, y: frame.minY + 8, width: width, height: 184),
                          edge: .top, borderWidth: 0, topOf: display)
        }
        let left = layout(x: 8, width: 200)
        let main = layout(x: 216, width: 416)
        var windows: [NSWindow] = []
        func window(_ rect: CGRect, color: NSColor) -> NSWindow {
            let bounds = WindowOutlineCoordinatePolicy().appKitFrame(for: rect, mainScreenFrame: screen.frame)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            // A locked display can freeze AppKit's entrance animation at 98% of
            // the target size. This fixture requires an already fitted member.
            window.animationBehavior = .none
            window.backgroundColor = color
            window.orderFrontRegardless()
            windows.append(window)
            return window
        }
        defer { windows.forEach { $0.close() } }
        _ = window(frame, color: .systemTeal)
        let older = window(main.windowFrame, color: .systemIndigo)
        let neighbor = window(left.windowFrame, color: .systemGreen)
        let front = window(main.windowFrame, color: .systemBlue)
        func model(_ zone: ZoneID, _ layout: ZoneTabLayout, _ members: [NSWindow]) -> ZoneTabSnapshot {
            let items = members.enumerated().map { index, window in
                var item = switcherItem(assignmentID: UUID(), windowID: UInt32(window.windowNumber), zoneID: zone)
                item.identity.processIdentifier = ProcessInfo.processInfo.processIdentifier
                item.title = "Tab \(index + 1)"
                item.isActive = index == 0
                item.icon = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
                return item
            }
            return ZoneTabSnapshot(zoneID: zone, edge: .top, layout: layout, items: items)
        }
        let models = [model(.left, left, [neighbor]), model(.main, main, [front, older])]
        let url = try wallpaperFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ZoneTabWallpaperCache { _ in ZoneTabWallpaper(url: url, clips: true) }
        let controller = ZoneTabController(snapshots: { models }, focus: { _ in }, radiusQuery: { _ in 16 },
            wallpapers: cache, displaySnapshotQuery: { .init(displays: [display]) })
        defer { controller.stop() }
        try await Task.sleep(for: .milliseconds(120))
        controller.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while cache[frame] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let wallpaper = try XCTUnwrap(cache[frame])
        for focused in [front, neighbor, older, neighbor, front] {
            focused.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(40))
            controller.refresh()
            try await Task.sleep(for: .milliseconds(80))
            let rows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            let order = rows.compactMap { $0[kCGWindowNumber as String] as? Int }
            XCTAssertEqual(controller.panels.count, 4)
            for model in models {
                let panels = controller.panels.filter { ($0 as? ZoneTabPanel)?.stripHost?.rootView.snapshot.zoneID == model.zoneID }
                let strip = try XCTUnwrap(panels.first { !$0.ignoresMouseEvents })
                let backing = try XCTUnwrap(panels.first { $0.ignoresMouseEvents })
                for panel in [strip, backing] {
                    let snapshot = try XCTUnwrap((panel as? ZoneTabPanel)?.stripHost?.rootView.snapshot)
                    XCTAssertTrue(snapshot.wallpaper === wallpaper, "All zones and their frames must share the display blur")
                }
                let memberIDs = model.items.compactMap { $0.identity.cgWindowID }.map(Int.init)
                let memberIndex = try XCTUnwrap(order.firstIndex { memberIDs.contains($0) })
                let stripIndex = try XCTUnwrap(order.firstIndex(of: strip.windowNumber))
                let backingIndex = try XCTUnwrap(order.firstIndex(of: backing.windowNumber))
                let member = ZoneTabController.visibleWindows(rows).first { $0.key.number == order[memberIndex] }
                XCTAssertLessThan(stripIndex, memberIndex, "The fitted window's shadow must stay behind the strip. Expected \(model.layout.windowFrame), observed \(String(describing: member)), strip \(strip.frame)")
                XCTAssertLessThan(memberIndex, backingIndex, "The full frame must stay behind the fitted window")
                for x in [strip.frame.minX + 8, strip.frame.maxX - 8] {
                    let point = CGPoint(x: x, y: strip.frame.minY + 2)
                    XCTAssertEqual(NSWindow.windowNumber(at: point,
                        belowWindowWithWindowNumber: stripIndex > 0 ? order[stripIndex - 1] : 0), strip.windowNumber,
                        "The corner blend must not cut holes in the strip's input")
                }
            }
        }
        let floating = window(CGRect(x: main.stripFrame.midX, y: main.stripFrame.minY + 4, width: 130, height: 110),
                              color: .systemOrange)
        try await Task.sleep(for: .milliseconds(100))
        controller.windowDragChanged(.quartz(processIdentifier: ProcessInfo.processInfo.processIdentifier,
                                            windowNumber: UInt32(floating.windowNumber)))
        try await Task.sleep(for: .milliseconds(80))
        let strip = try XCTUnwrap(controller.panels.first {
            !$0.ignoresMouseEvents && ($0 as? ZoneTabPanel)?.stripHost?.rootView.snapshot.zoneID == .main
        })
        let order = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let stripIndex = try XCTUnwrap(order.firstIndex(of: strip.windowNumber))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: floating.windowNumber)), stripIndex)
        XCTAssertLessThan(stripIndex, try XCTUnwrap(order.firstIndex(of: front.windowNumber)))
        let dragIndex = try XCTUnwrap(order.firstIndex(of: floating.windowNumber))
        for (x, expected) in [(floating.frame.midX, floating), (strip.frame.minX + 35, strip)] {
            let point = CGPoint(x: x, y: strip.frame.midY)
            XCTAssertEqual(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: dragIndex > 0 ? order[dragIndex - 1] : 0),
                           expected.windowNumber)
        }
        controller.windowDragChanged(nil)
    }

    func testLiveVerifiedTabGapsReceiveClicksAboveAMenuLevelWindow() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in WindowServer tab priority fixture.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let safe = screen.visibleFrame
        let mouse = NSEvent.mouseLocation
        let top = mouse.y > safe.midY ? safe.midY : safe.maxY - 60
        let frame = CGRect(x: safe.midX - 180, y: screen.frame.maxY - top, width: 360, height: 150)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame,
                                            scale: 1, menuBarAutoHides: true, menuBarHeight: 24)
        let layout = ZoneTabLayout(zoneFrame: frame, edge: .top, topOf: display)
        let space = try XCTUnwrap(layout.menuBarSpace)
        func window(frame: CGRect, color: NSColor, level: NSWindow.Level) -> NSWindow {
            let rect = WindowOutlineCoordinatePolicy().appKitFrame(for: frame, mainScreenFrame: screen.frame)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.backgroundColor = color
            window.level = level
            window.orderFrontRegardless()
            return window
        }
        let native = window(frame: layout.windowFrame, color: .systemTeal, level: .normal)
        let menu = window(frame: space.band, color: .systemOrange, level: .mainMenu)
        let menuID = UInt32(menu.windowNumber)
        let items = (1...7).map { index in
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(native.windowNumber), zoneID: .main)
            item.identity.processIdentifier = ProcessInfo.processInfo.processIdentifier
            item.title = "Tab \(index)"
            item.icon = NSImage(systemSymbolName: "number", accessibilityDescription: nil)
            return item
        }
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: items, showsNames: false)
        let left = CGRect(x: frame.minX, y: frame.minY, width: 72, height: 32)
        let right = CGRect(x: frame.maxX - 76, y: frame.minY, width: 76, height: 32)
        var sampleAvailable = true
        var focused: [UUID] = []
        let controller = ZoneTabController(snapshots: { [model] }, focus: { focused.append($0) }, radiusQuery: { _ in 16 },
            menuBarGeometryQuery: { _ in [frame: .success([left, right])] },
            visibleWindowQuery: {
                guard sampleAvailable,
                      let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                        as? [[String: Any]] else { return nil }
                return ZoneTabController.visibleWindows(rows).map { window in
                    var window = window
                    if window.key.number == menuID { window.ownerName = "MenuBarAgent" }
                    return window
                }
            }, displaySnapshotQuery: { .init(displays: [display]) })
        defer { controller.stop(); menu.close(); native.close() }
        menu.orderOut(nil)
        try await Task.sleep(for: .milliseconds(150))
        controller.start()
        let original = try XCTUnwrap(controller.panels.first { !$0.ignoresMouseEvents })
        XCTAssertTrue(original.isVisible)
        let originalFrame = original.frame
        try await Task.sleep(for: .milliseconds(80))
        let primary = try XCTUnwrap(original as? ZoneTabPanel)
        let first = try XCTUnwrap(primary.clickableControls(of: ZoneTabNativeButton.self).first)
        let edge = CGPoint(x: first.convert(first.bounds, to: nil).midX, y: top - originalFrame.minY - 0.5)
        let initialOrder = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let index = try XCTUnwrap(initialOrder.firstIndex(of: original.windowNumber))
        let target = NSWindow.windowNumber(at: original.convertPoint(toScreen: edge),
                                          belowWindowWithWindowNumber: index > 0 ? initialOrder[index - 1] : 0)
        XCTAssertEqual(originalFrame.maxY, top + 1)
        XCTAssertEqual(target, original.windowNumber)
        func send(_ type: NSEvent.EventType) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: edge, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: original.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            NSApp.sendEvent(event)
        }
        try send(.leftMouseDown)
        let pressedID = try XCTUnwrap(first.assignmentID)
        XCTAssertEqual(focused, [pressedID])
        menu.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()
        XCTAssertTrue(original.isVisible, "The strip must stay visible while native geometry settles")
        XCTAssertTrue(controller.interaction.isActive, "Revealing the bar must preserve a press that started on a tab")
        try send(.leftMouseUp)
        XCTAssertTrue(controller.interaction.pointer(.leftMouseUp, at: frame.origin))
        XCTAssertEqual(focused, [pressedID])
        XCTAssertEqual(original.frame, originalFrame)
        XCTAssertTrue(original.ignoresMouseEvents)
        XCTAssertFalse(controller.panels.contains { $0.isVisible && $0.level.rawValue > menu.level.rawValue },
                       "Zonal must wait for confirmed native item frames before raising a gap")
        try await Task.sleep(for: .milliseconds(420))
        let tabs = try XCTUnwrap(controller.panels.first { $0.level.rawValue > menu.level.rawValue })
        XCTAssertFalse(tabs === original)
        XCTAssertTrue(original.isVisible)
        XCTAssertEqual(original.frame, originalFrame, "Verifying gaps must leave the full strip in place")
        XCTAssertTrue(original.ignoresMouseEvents)
        let backing = try XCTUnwrap(controller.panels.first {
            ($0.contentView as? ZoneTabHostingView)?.rootView.snapshot.part == .backing
        })
        let visible = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let tabIndex = try XCTUnwrap(visible.firstIndex(of: tabs.windowNumber))
        let menuIndex = try XCTUnwrap(visible.firstIndex(of: menu.windowNumber))
        XCTAssertLessThan(tabIndex, menuIndex)
        XCTAssertLessThan(menuIndex, try XCTUnwrap(visible.firstIndex(of: original.windowNumber)))
        XCTAssertGreaterThan(try XCTUnwrap(visible.firstIndex(of: backing.windowNumber)),
                             try XCTUnwrap(visible.firstIndex(of: native.windowNumber)))
        let above = tabIndex > 0 ? visible[tabIndex - 1] : 0
        let host = try XCTUnwrap((tabs as? ZoneTabPanel)?.stripHost as? ZoneTabHostingView)
        XCTAssertEqual(host.layer?.opacity, 1)
        let originalHost = try XCTUnwrap(original.contentView as? ZoneTabHostingView)
        XCTAssertEqual(originalHost.layer?.opacity, 1)
        func buttons(in view: NSView) -> [ZoneTabNativeButton] {
            if let button = view as? ZoneTabNativeButton { return [button] }
            return view.subviews.flatMap { buttons(in: $0) }
        }
        let button = try XCTUnwrap(buttons(in: host).first(where: host.isInsideMenuBarGap))
        let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
        let hit = host.hitTest(button.convert(center, to: host.superview))
        XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true)
        let point = tabs.convertPoint(toScreen: button.convert(center, to: nil))
        XCTAssertEqual(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: above), tabs.windowNumber)
        let withinGap = CGPoint(x: tabs.frame.maxX - 2, y: tabs.frame.midY)
        XCTAssertEqual(NSWindow.windowNumber(at: withinGap, belowWindowWithWindowNumber: above), menu.windowNumber,
                       "Empty pixels of a gap must not capture native input")
        for x in [tabs.frame.minX - 1, tabs.frame.maxX + 1] {
            let nativeTarget = CGPoint(x: x, y: tabs.frame.midY)
            XCTAssertEqual(NSWindow.windowNumber(at: nativeTarget, belowWindowWithWindowNumber: above), menu.windowNumber)
        }
        XCTAssertFalse(tabs.isOpaque)
        XCTAssertFalse(tabs.hasShadow)
        if exportsImages {
            let view = host.rootView.background(Color(nsColor: .systemOrange))
            try save(render(view, size: tabs.frame.size, appearance: .aqua), name: "verified-tab-priority")
        }
        let settledOrigin = menu.frame.origin
        let verifiedGap = tabs.frame
        menu.setFrameOrigin(CGPoint(x: settledOrigin.x, y: settledOrigin.y + 8))
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()
        XCTAssertEqual(tabs.frame, verifiedGap, "Vertical movement alone must not reset a verified gap")
        XCTAssertFalse(tabs.ignoresMouseEvents)
        XCTAssertTrue(original.isVisible)
        XCTAssertEqual(original.frame, originalFrame)
        menu.setFrameOrigin(settledOrigin)
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()

        sampleAvailable = false
        controller.refresh()
        XCTAssertTrue(original.isVisible, "An incomplete read must leave the full strip visible")
        XCTAssertEqual(original.frame, originalFrame)
        XCTAssertTrue(original.ignoresMouseEvents)
        XCTAssertFalse(tabs.isVisible && !tabs.ignoresMouseEvents)
        sampleAvailable = true

        menu.setFrameOrigin(CGPoint(x: menu.frame.minX, y: menu.frame.minY + 8))
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()
        XCTAssertTrue(original.isVisible, "The strip must remain ordered during the dismiss animation")
        XCTAssertEqual(original.frame, originalFrame)
        XCTAssertFalse(original.ignoresMouseEvents, "The exposed bottom of the tab must accept clicks during dismissal")

        menu.orderOut(nil)
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()
        XCTAssertTrue(original.isVisible)
        XCTAssertEqual(original.frame, originalFrame)
        XCTAssertFalse(original.ignoresMouseEvents)

        menu.level = .statusBar
        menu.hasShadow = true
        menu.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(150))
        controller.refresh()
        XCTAssertFalse(controller.panels.contains { $0.level.rawValue > menu.level.rawValue },
                       "A moving status row has no confirmed slots yet")
        menu.setFrameOrigin(settledOrigin)
        try await Task.sleep(for: .milliseconds(40))
        controller.refresh()
        XCTAssertFalse(controller.panels.contains { $0.level.rawValue > menu.level.rawValue })
        try await Task.sleep(for: .milliseconds(420))
        let statusInput = try XCTUnwrap(controller.panels.first { $0.level.rawValue > menu.level.rawValue })
        XCTAssertEqual(statusInput.frame, verifiedGap)
        XCTAssertEqual((statusInput as? ZoneTabPanel)?.stripHost?.layer?.opacity, 1)
        XCTAssertTrue(original.ignoresMouseEvents)
        let ordered = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let statusIndex = try XCTUnwrap(ordered.firstIndex(of: menu.windowNumber))
        XCTAssertLessThan(try XCTUnwrap(ordered.firstIndex(of: statusInput.windowNumber)), statusIndex)
        XCTAssertLessThan(statusIndex, try XCTUnwrap(ordered.firstIndex(of: original.windowNumber)))
    }

    func testLiveNotchTabsReceiveInputAcrossTheEntireTopPadding() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1"
        else { throw XCTSkip("Opt-in WindowServer notch fixture.") }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = CGRect(x: screen.visibleFrame.midX - 400, y: screen.frame.maxY - screen.visibleFrame.midY,
                           width: 800, height: 300)
        let display = DisplaySnapshot.Display(id: 1, frame: frame, visibleFrame: frame, scale: 1,
            menuBarAutoHides: true, menuBarHeight: 24, notchAreas: [
                CGRect(x: frame.minX, y: frame.minY, width: 360, height: 38),
                CGRect(x: frame.maxX - 340, y: frame.minY, width: 340, height: 38)
            ], notchDepth: 38)
        let layout = ZoneTabLayout(zoneFrame: display.placementFrame, edge: .top, topOf: display)
        let item = switcherItem(assignmentID: UUID(), windowID: 1, zoneID: .main)
        let model = ZoneTabSnapshot(zoneID: .main, edge: .top, layout: layout, items: [item])
        let tabs = try XCTUnwrap(model.presentationParts().last).reachingScreenEdge(in: .init(displays: [display]))
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        let host = ZoneTabHostingView(rootView: ZoneTabStripView(snapshot: tabs, focus: { _ in }))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(WindowOutlineCoordinatePolicy().appKitFrame(for: tabs.panelFrame(), mainScreenFrame: screen.frame),
                       display: false)
        panel.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(100))
        let button = try XCTUnwrap(panel.clickableControls(of: ZoneTabNativeButton.self).first)
        let x = panel.convertToScreen(button.convert(button.bounds, to: nil)).midX
        let order = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]])
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let index = try XCTUnwrap(order.firstIndex(of: panel.windowNumber))
        let above = index > 0 ? order[index - 1] : 0
        for line in 0...8 {
            let point = CGPoint(x: x, y: screen.frame.maxY - frame.minY - CGFloat(line) - 0.5)
            XCTAssertEqual(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: above),
                           panel.windowNumber, "Line \(line) must hit the transparent tab host")
        }
    }

    func testLiveMenuNoticeCornersOverContrast() async throws {
        guard exportsImages, ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1"
        else { throw XCTSkip("Opt-in native notice compositing fixture.") }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 24, height: 24)
        let notice = NativeMenuNotice()
        defer { notice.hide() }
        notice.show("Open this item from the macOS menu bar. Move to the top edge to reveal it.", at: anchor)
        let panel = try XCTUnwrap(notice.panel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertEqual(panel.backgroundColor, .clear)
        try await Task.sleep(for: .milliseconds(120))
        let host = try XCTUnwrap(panel.contentView)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)).alphaComponent, 0.01)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(bitmap)
        let view = Image(nsImage: image).background(Color(red: 0.12, green: 0.55, blue: 0.54))
        try save(render(view, size: host.bounds.size, appearance: .aqua), name: "native-notice")
    }

    func testCaptureLivePrototypeCorners() async throws {
        guard exportsImages else { throw XCTSkip("Opt-in screenshots: TEST_RUNNER_ZONAL_TAB_SCREENSHOTS=1.") }
        try await runLivePrototypeFixtures(capture: true)
    }

    private func runLivePrototypeFixtures(capture: Bool) async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_TAB_PROTOTYPE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in native fixtures: TEST_RUNNER_ZONAL_LIVE_TAB_PROTOTYPE_CHECK=1.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let backdropFrame = CGRect(x: screen.frame.minX + 30, y: screen.frame.minY + 60,
                                   width: min(1500, screen.frame.width - 60), height: min(620, screen.frame.height - 120))
        let backdrop = NSWindow(contentRect: backdropFrame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.isReleasedWhenClosed = false
        backdrop.animationBehavior = .none
        backdrop.backgroundColor = NSColor(calibratedRed: 0.13, green: 0.6, blue: 0.57, alpha: 1)
        backdrop.orderFrontRegardless()
        var windows: [NSWindow] = []
        var models: [ZoneTabSnapshot] = []
        let cellWidth = (backdropFrame.width - 45) / 2
        for (index, style) in ZoneTabStyle.allCases.enumerated() {
            let appKitZone = CGRect(x: backdropFrame.minX + 15 + CGFloat(index) * (cellWidth + 15),
                                   y: backdropFrame.minY + 20, width: cellWidth, height: backdropFrame.height - 40)
            let zone = CGRect(x: appKitZone.minX, y: screen.frame.maxY - appKitZone.maxY,
                              width: appKitZone.width, height: appKitZone.height)
            let layout = ZoneTabLayout(zoneFrame: zone, edge: .bottom, style: style)
            let native = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            native.isReleasedWhenClosed = false
            native.animationBehavior = .none
            native.title = style.title
            native.setFrame(WindowOutlineCoordinatePolicy().appKitFrame(for: layout.windowFrame, mainScreenFrame: screen.frame), display: false)
            native.contentView = NSHostingView(rootView: Text("Native window fixture").font(.title2)
                .frame(maxWidth: .infinity, maxHeight: .infinity))
            native.orderFrontRegardless()
            windows.append(native)
            let zoneID = ZoneID(rawValue: "prototype-\(index)")
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(native.windowNumber), zoneID: zoneID)
            item.identity.processIdentifier = ProcessInfo.processInfo.processIdentifier
            item.title = style.title
            item.isActive = true
            models.append(ZoneTabSnapshot(zoneID: zoneID, edge: .bottom, layout: layout, items: [item],
                fittedWindowIDs: [.quartz(processIdentifier: ProcessInfo.processInfo.processIdentifier,
                                          windowNumber: UInt32(native.windowNumber))], showsClock: true))
        }
        // Save the controller's actual inputs so a failure can distinguish a change
        // in stacking after refresh from an intervening window at decision time.
        func sampleWindows() -> [ZoneTabVisibleWindow]? {
            guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return nil }
            return ZoneTabController.visibleWindows(rows).filter {
                $0.level > ZoneTabMenuBarOrdering.wallpaperShadeLevel
                    || ($0.level == ZoneTabMenuBarOrdering.wallpaperShadeLevel && $0.ownerName == "Window Server")
            }
        }
        var lastSample: [ZoneTabVisibleWindow]?
        let controller = ZoneTabController(snapshots: { models }, focus: { _ in }, radiusQuery: { _ in 16 },
            visibleWindowQuery: {
                lastSample = sampleWindows()
                return lastSample
            })
        defer { controller.stop(); windows.forEach { $0.close() }; backdrop.close() }
        func key(_ window: NSWindow) -> OutlineWindowKey {
            OutlineWindowKey(pid: getpid(), number: UInt32(window.windowNumber))
        }
        func orderSummary(_ sample: [ZoneTabVisibleWindow]?, for model: ZoneTabSnapshot, dragged: NSWindow? = nil) -> String {
            guard let sample else { return "unavailable" }
            let members = Set(model.items.compactMap(\.identity.cgWindowID))
            let panels = Set(controller.panels.map { key($0) })
            let policy = ZoneTabVisibilityPolicy()
            let anchor = policy.target(for: model, visible: sample).map {
                policy.backingTarget(for: model, visible: sample, target: $0, dragged: dragged.map { key($0) },
                                     ignoredWindowIDs: Set(panels.map(\.number))).number
            }
            let rows = sample.compactMap { row -> String? in
                if panels.contains(row.key) { return "panel-\(row.key.number)" }
                if row.key.pid == getpid(), members.contains(row.key.number) { return "member-\(row.key.number)" }
                guard row.frame.intersects(model.backingPanelFrame), row.level == NSWindow.Level.normal.rawValue
                else { return nil }
                return "overlap"
            }
            return "anchor=\(anchor.map(String.init) ?? "none") order=\(rows)"
        }
        func assertOrdering(_ phase: String, dragged: NSWindow? = nil) throws {
            let visible = try XCTUnwrap(sampleWindows(), phase)
            XCTAssertEqual(controller.panels.count, models.count, phase)
            var seen = Set<ZoneID>()
            for panel in controller.panels {
                let host = try XCTUnwrap(panel.contentView as? NSHostingView<ZoneTabStripView>)
                let snapshot = host.rootView.snapshot
                let model = try XCTUnwrap(models.first { $0.zoneID == snapshot.zoneID }, phase)
                XCTAssertTrue(seen.insert(model.zoneID).inserted, phase)
                XCTAssertEqual(snapshot.fittedWindowIDs, model.fittedWindowIDs, phase)
                XCTAssertEqual(snapshot.items.count, model.items.count, phase)
                func diagnostic() -> String {
                    "\(phase), \(model.layout.style) panel-\(panel.windowNumber), "
                        + "refresh \(orderSummary(lastSample, for: model, dragged: dragged)), "
                        + "readback \(orderSummary(visible, for: model, dragged: dragged))"
                }
                let panelIndex = try XCTUnwrap(visible.firstIndex { $0.key == key(panel) }, diagnostic())
                for item in model.items {
                    let member = OutlineWindowKey(pid: getpid(), number: try XCTUnwrap(item.identity.cgWindowID))
                    let memberIndex = try XCTUnwrap(visible.firstIndex { $0.key == member }, diagnostic())
                    XCTAssertGreaterThan(panelIndex, memberIndex, "Backing above member-\(member.number). \(diagnostic())")
                }
                if let dragged {
                    let dragIndex = try XCTUnwrap(visible.firstIndex { $0.key == key(dragged) }, diagnostic())
                    XCTAssertGreaterThan(panelIndex, dragIndex, "Native drag must cover backing. \(diagnostic())")
                }
                XCTAssertFalse(panel.isOpaque)
                XCTAssertFalse(panel.hasShadow)
            }
        }
        // Wait for WindowServer to publish the new native windows before the controller's first sample.
        try await Task.sleep(for: .milliseconds(250))
        controller.start()
        try await Task.sleep(for: .milliseconds(80))
        try assertOrdering("initial")
        // A second fitted native member exercises real WindowServer restacking.
        let originalWindows = windows
        for index in models.indices {
            let alternate = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            alternate.isReleasedWhenClosed = false
            alternate.animationBehavior = .none
            alternate.title = "Alternate member"
            alternate.setFrame(originalWindows[index].frame, display: false)
            var item = models[index].items[0]
            item.assignmentID = UUID()
            item.identity.cgWindowID = UInt32(alternate.windowNumber)
            models[index].items.append(item)
            models[index].fittedWindowIDs.insert(.quartz(processIdentifier: ProcessInfo.processInfo.processIdentifier,
                                                         windowNumber: UInt32(alternate.windowNumber)))
            alternate.orderFrontRegardless()
            windows.append(alternate)
        }
        // Let newly created native windows finish presentation before measuring switches.
        try await Task.sleep(for: .milliseconds(250))
        controller.refresh()
        for pass in 0..<6 {
            let front = pass.isMultiple(of: 2) ? 1 : 0
            for index in models.indices {
                windows[index + front * models.count].orderFrontRegardless()
            }
            // Wait only for AppKit's requested sibling switch. Never retry a
            // backing assertion or ask the controller to repair a failed check.
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while true {
                let sample = sampleWindows()
                let pending = models.indices.filter { index in
                    let requested = key(windows[index + front * models.count])
                    let other = key(windows[index + (1 - front) * models.count])
                    guard let sample, let first = sample.firstIndex(where: { $0.key == requested }),
                          let second = sample.firstIndex(where: { $0.key == other }) else { return true }
                    return first >= second
                }
                if pending.isEmpty { break }
                guard ContinuousClock.now < deadline else {
                    let details = pending.map { orderSummary(sample, for: models[$0]) }
                    return XCTFail("Pass \(pass) did not bring the requested members forward. \(details)")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            controller.refresh()
            try await Task.sleep(for: .milliseconds(30))
            try assertOrdering("pass \(pass)")
        }
        let floating = NSWindow(contentRect: CGRect(x: backdropFrame.midX - 100, y: backdropFrame.midY - 80, width: 200, height: 160),
                                styleMask: [.titled], backing: .buffered, defer: false)
        floating.isReleasedWhenClosed = false
        floating.animationBehavior = .none
        floating.title = "Drag fixture"
        floating.orderFrontRegardless()
        defer { floating.close() }
        try await Task.sleep(for: .milliseconds(80))
        controller.windowDragChanged(.quartz(processIdentifier: ProcessInfo.processInfo.processIdentifier,
                                            windowNumber: UInt32(floating.windowNumber)))
        // AppKit flushes panel ordering when control returns to the run loop.
        try await Task.sleep(for: .milliseconds(30))
        try assertOrdering("drag", dragged: floating)
        floating.orderOut(nil)
        controller.windowDragChanged(nil)
        try await Task.sleep(for: .milliseconds(100))
        try assertOrdering("after drag")
        guard capture else { return }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        // Inspect the actual panel contents even if the session can't capture the desktop.
        for panel in controller.panels {
            let host = try XCTUnwrap(panel.contentView as? ZoneTabHostingView)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)).alphaComponent, 0.01)
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(bitmap)
            let view = Image(nsImage: image).background(Color(red: 0.12, green: 0.55, blue: 0.54))
            try save(render(view, size: host.bounds.size, appearance: .aqua),
                     name: "native-panel-\(host.rootView.snapshot.layout.style.rawValue)")
        }
        let rect = CGRect(x: backdropFrame.minX, y: screen.frame.maxY - backdropFrame.maxY,
                          width: backdropFrame.width, height: backdropFrame.height)
        let capture = try await FixtureWindowCapture.image(windows: [backdrop] + windows + controller.panels,
                                                            on: screen, rect: rect)
        try save(capture, name: "native-fixtures")
    }

    private func snapshot(style: ZoneTabStyle, edge: ZoneTabEdge) -> ZoneTabSnapshot {
        let layout = ZoneTabLayout(zoneFrame: CGRect(x: 0, y: 0, width: 520, height: 340), edge: edge, style: style)
        let items = (0..<3).map { index -> SwitcherItem in
            var item = switcherItem(assignmentID: UUID(), windowID: UInt32(index + 1), zoneID: .main)
            item.appName = ["Xcode", "Terminal", "Safari"][index]
            item.title = ["Zonal", "Tests", "Research"][index]
            item.icon = NSImage(systemSymbolName: ["hammer", "terminal", "globe"][index], accessibilityDescription: nil)
            item.isActive = index == 0
            return item
        }
        return ZoneTabSnapshot(zoneID: .main, edge: edge, layout: layout, items: items, showsClock: true)
    }

    private func render<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        let panel = ZoneTabController.makePanel()
        defer { panel.orderOut(nil) }
        panel.appearance = NSAppearance(named: appearance)
        panel.setFrame(CGRect(origin: .zero, size: size), display: false)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, appearance == .darkAqua ? .dark : .light))
        host.sizingOptions = []
        panel.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func save(_ bitmap: NSBitmapImageRep, name: String) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("\(name).png"))
    }
}

// Illustration only: this does not validate foreign-window shadows or Window Server ordering.
private struct ZoneTabPrototypeIllustration: View {
    var snapshot: ZoneTabSnapshot

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.13, green: 0.6, blue: 0.57)
            tabs
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 22) {
                        HStack(spacing: 7) {
                            ForEach([Color.red, .yellow, .green].indices, id: \.self) { index in
                                Circle().fill([Color.red, .yellow, .green][index]).frame(width: 10, height: 10)
                            }
                            Text("Native window illustration").font(.caption).foregroundStyle(.secondary)
                        }
                        Text("A calmer workspace").font(.title2)
                        ForEach(0..<3) { index in
                            RoundedRectangle(cornerRadius: 3).fill(.secondary.opacity(0.12))
                                .frame(width: CGFloat(240 - index * 35), height: 7)
                        }
                    }
                    .padding(18)
                }
                .shadow(color: .black.opacity(0.25), radius: 9, y: 3)
                .frame(width: snapshot.layout.windowFrame.width, height: snapshot.layout.windowFrame.height)
                .offset(x: snapshot.layout.windowFrame.minX, y: snapshot.layout.windowFrame.minY)
        }
        .frame(width: snapshot.layout.zoneFrame.width, height: snapshot.layout.zoneFrame.height, alignment: .topLeading)
    }

    private var tabs: some View {
        let panel = snapshot.panelFrame()
        return ZoneTabStripView(snapshot: snapshot, focus: { _ in })
            .frame(width: panel.width, height: panel.height)
            .offset(x: panel.minX, y: panel.minY)
    }
}
