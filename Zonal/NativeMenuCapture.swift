import AppKit
import ScreenCaptureKit

enum NativeMenuMirrorCapture {
    struct Glyph {
        let image: CGImage
        let size: CGSize
        var inkColumns: Range<Int>? = nil

        var artworkWidth: CGFloat {
            inkColumns.map { size.width * CGFloat($0.count) / CGFloat(image.width) } ?? size.width
        }

        var artworkImage: CGImage {
            guard let inkColumns, inkColumns.count < image.width else { return image }
            return image.cropping(to: CGRect(x: inkColumns.lowerBound, y: 0, width: inkColumns.count, height: image.height)) ?? image
        }

        func matchesImage(_ other: Self) -> Bool {
            guard size == other.size, image.width == other.image.width, image.height == other.image.height else { return false }
            if image === other.image { return true }
            guard let bytes = image.dataProvider?.data else { return false }
            return bytes == other.image.dataProvider?.data
        }

        func positioned(in slot: CGRect, pixels: CGRect, contentPixels: CGRect) -> Self? {
            let left = Int(contentPixels.minX - pixels.minX)
            let width = Int(pixels.width)
            guard left >= 0, left + image.width <= width else { return nil }
            if left == 0, width == image.width, size.width == slot.width { return self }
            guard let canvas = NativeMenuMirrorCapture.bitmap(width: width, height: image.height) else { return nil }
            canvas.draw(image, in: CGRect(x: left, y: 0, width: image.width, height: image.height))
            guard let padded = canvas.makeImage() else { return nil }
            let columns = inkColumns.map { ($0.lowerBound + left)..<($0.upperBound + left) }
            return Glyph(image: padded, size: CGSize(width: slot.width, height: size.height), inkColumns: columns)
        }

        func clockPalette() -> NativeMenuPalette? {
            guard let context = NativeMenuMirrorCapture.bitmap(width: image.width, height: image.height),
                  let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            var light = 0, dark = 0, samples = 0
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let pixel = data + y * context.bytesPerRow + x * 4
                    let alpha = Int(pixel[3])
                    guard alpha >= 192 else { continue }
                    func component(_ index: Int) -> Int { min(255, Int(pixel[index]) * 255 / alpha) }
                    let luminance = NativeMenuPalette.luminance(red: component(0), green: component(1), blue: component(2))
                    samples += 1
                    if luminance >= 0.58 { light += 1 }
                    if luminance <= 0.20 { dark += 1 }
                }
            }
            guard samples >= 8 else { return nil }
            if light * 4 >= samples * 3 { return .lightInk }
            if dark * 4 >= samples * 3 { return .darkInk }
            return nil
        }
    }

    struct Sources {
        var isolated: Frame?
        var composited: Frame? = nil
        var onScreen: [Frame] = []
        // Keyed by the first inventory's IDs. A second AX read must still
        // verify the identity, bounds and absence of occlusion before use.
        var prepared: [UUID: Glyph] = [:]

        mutating func missingFrames(in inventory: NativeMenuMirrorDiscovery.Inventory) -> [CGRect] {
            prepared.removeAll(keepingCapacity: true)
            for item in inventory.items where inventory.hasClearCrop(for: item) {
                prepared[item.id] = isolated?.icon(for: item.captureBounds, exactSlot: item.nativeCaptureBounds != nil,
                                                    slot: item.frame)
            }
            return inventory.items.compactMap { prepared[$0.id] == nil ? $0.frame : nil }
        }

        // A slot must still identify the same item on both sides of the asynchronous capture.
        func glyphs(before: NativeMenuMirrorDiscovery.Inventory, after: NativeMenuMirrorDiscovery.Inventory,
                    offscreen: Bool, preferIsolated: Bool = false) -> [UUID: Glyph] {
            var glyphs = [UUID: Glyph]()
            for candidate in after.items {
                let matches = before.items.filter(candidate.matches)
                // A moving sibling can contaminate any source, including the
                // compositor fallback. Reject overlaps on both sides of capture.
                guard matches.count == 1, let original = matches.first,
                      before.hasClearCrop(for: original), after.hasClearCrop(for: candidate) else { continue }
                // Once we have an offscreen source, keep reading that same transparent
                // layer during a reveal. Never use an ambiguous isolated crop.
                if !offscreen, preferIsolated,
                   let glyph = prepared[original.id] ?? isolated?.icon(
                       for: candidate.captureBounds, exactSlot: candidate.nativeCaptureBounds != nil, slot: candidate.frame
                   ) {
                    glyphs[candidate.id] = glyph
                    continue
                }
                glyphs[candidate.id] = icon(for: candidate.captureBounds, relativeTo: offscreen ? after.band : nil,
                    exactSlot: candidate.nativeCaptureBounds != nil, slot: candidate.frame, offscreen: offscreen)
            }
            return glyphs
        }

        func icon(for bounds: CGRect, relativeTo reference: CGRect? = nil, exactSlot: Bool = false,
                  slot: CGRect? = nil, offscreen: Bool = false) -> Glyph? {
            if !offscreen {
                let visibleBounds = slot ?? bounds
                if let actual = onScreen.first(where: { $0.band.contains(visibleBounds) })?.icon(for: visibleBounds) {
                    return actual
                }
            }
            return isolated?.icon(for: bounds, relativeTo: reference, exactSlot: exactSlot, slot: slot)
                ?? composited?.icon(for: slot ?? bounds)
        }
    }

    struct Frame {
        let image: CGImage
        let band: CGRect
        let isolated: Bool

        func icon(for bounds: CGRect, relativeTo reference: CGRect? = nil, exactSlot: Bool = false,
                  slot: CGRect? = nil) -> Glyph? {
            let dx = reference.map { band.minX - $0.minX } ?? 0
            let dy = reference.map { band.minY - $0.minY } ?? 0
            let frame = bounds.offsetBy(dx: dx, dy: dy)
            let glyph = NativeMenuMirrorCapture.icon(from: image, frame: frame, band: band, isolated: isolated,
                                                     exactSlot: exactSlot)
            guard let slot, slot != bounds else { return glyph }
            let imageSize = CGSize(width: image.width, height: image.height)
            guard slot.contains(bounds),
                  let contentPixels = NativeMenuMirrorCapture.pixelRect(for: frame, in: band, size: imageSize) else { return nil }
            // A wrapper can extend past the band by a point. Only its validated button is read back.
            let slotPixels = NativeMenuMirrorCapture.alignedPixelRect(for: slot.offsetBy(dx: dx, dy: dy), in: band, size: imageSize)
            return glyph?.positioned(in: slot, pixels: slotPixels, contentPixels: contentPixels)
        }
    }

    static func hiddenReferenceBand(for frame: CGRect, display: CGRect) -> CGRect? {
        guard frame.height > 0, frame.height < 100,
              frame.intersection(CGRect(x: display.minX, y: frame.minY, width: display.width, height: frame.height)).width >= display.width * 0.9,
              frame.minY >= display.minY - 2 * frame.height, frame.minY <= display.minY + 2 else { return nil }
        return frame.offsetBy(dx: 0, dy: display.minY - frame.minY)
    }

    @MainActor static func hiddenWindow(on display: CGRect, agentPID: pid_t, cached: SCWindow?) async -> SCWindow? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        if let cached, hiddenReferenceBand(for: cached.frame, display: display) != nil,
           matchesWindowServer(cached, agentPID: agentPID, mustBeHidden: true) { return cached }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        else { return nil }
        let windows = content.windows.filter {
            $0.owningApplication?.processID == agentPID && !$0.isOnScreen
                && hiddenReferenceBand(for: $0.frame, display: display) != nil
        }
        let named = windows.filter { $0.title?.lowercased().replacingOccurrences(of: " ", with: "") == "menubar" }
        let candidates = named.isEmpty ? windows : named
        guard candidates.count == 1, let window = candidates.first,
              matchesWindowServer(window, agentPID: agentPID, mustBeHidden: true) else { return nil }
        return window
    }

    @MainActor static func isolatedFrame(of window: SCWindow, agentPID: pid_t, mustBeHidden: Bool = false) async -> Frame? {
        guard matchesWindowServer(window, agentPID: agentPID, mustBeHidden: mustBeHidden) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard filter.contentRect.size == window.frame.size,
              let configuration = configuration(for: window.frame, filter: filter) else { return nil }
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = mustBeHidden
        configuration.shouldBeOpaque = false
        configuration.backgroundColor = CGColor.clear
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration),
              image.width == configuration.width, image.height == configuration.height,
              matchesWindowServer(window, agentPID: agentPID, mustBeHidden: mustBeHidden) else { return nil }
        return Frame(image: image, band: window.frame, isolated: true)
    }

    private static func matchesWindowServer(_ window: SCWindow, agentPID: pid_t, mustBeHidden: Bool) -> Bool {
        // The single-window query omits a hidden MenuBarAgent window even when the all-window list contains it.
        let entries = CGWindowListCopyWindowInfo(mustBeHidden ? .optionAll : .optionIncludingWindow,
                                                mustBeHidden ? kCGNullWindowID : window.windowID) as? [[String: Any]] ?? []
        return matchesWindowServer(id: window.windowID, frame: window.frame, agentPID: agentPID,
                                   mustBeHidden: mustBeHidden, entries: entries)
    }

    static func matchesWindowServer(id: CGWindowID, frame: CGRect, agentPID: pid_t, mustBeHidden: Bool,
                                    entries: [[String: Any]]) -> Bool {
        let matches = entries.filter { $0[kCGWindowNumber as String] as? CGWindowID == id }
        guard matches.count == 1, let entry = matches.first,
              entry[kCGWindowOwnerPID as String] as? pid_t == agentPID,
              let bounds = entry[kCGWindowBounds as String] as? [String: Any],
              !mustBeHidden || entry[kCGWindowIsOnscreen as String] as? Bool != true
        else { return false }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary) == frame
    }

    static func pixelRect(for item: CGRect, in band: CGRect, size: CGSize) -> CGRect? {
        guard !item.isEmpty, !band.isEmpty, band.contains(item), size.width > 0, size.height > 0 else { return nil }
        let rect = alignedPixelRect(for: item, in: band, size: size)
        return CGRect(origin: .zero, size: size).contains(rect) ? rect : nil
    }

    private static func alignedPixelRect(for item: CGRect, in band: CGRect, size: CGSize) -> CGRect {
        let scaleX = size.width / band.width, scaleY = size.height / band.height
        return CGRect(x: (item.minX - band.minX) * scaleX, y: (item.minY - band.minY) * scaleY,
                          width: item.width * scaleX, height: item.height * scaleY).integral
    }

    static func visibleRegions(for itemFrames: [CGRect], in band: CGRect, agentPID: pid_t,
                               windows: [ZoneTabVisibleWindow]) -> [CGRect] {
        func isClear(_ region: CGRect) -> Bool {
            canSampleVisibleRegion(region, band: band, agentPID: agentPID, windows: windows)
        }
        var regions: [CGRect] = []
        for item in itemFrames.sorted(by: { $0.minX < $1.minX }) where !item.isEmpty && band.contains(item) {
            let frame = item.integral.intersection(band)
            guard isClear(frame) else { continue }
            if let last = regions.last, isClear(last.union(frame)) {
                regions[regions.count - 1] = last.union(frame)
            } else {
                regions.append(frame)
            }
        }
        return regions
    }

    static func canSampleVisibleRegion(_ region: CGRect, band: CGRect, agentPID: pid_t,
                                       windows: [ZoneTabVisibleWindow]) -> Bool {
        let main = Int(CGWindowLevelForKey(.mainMenuWindow))
        let status = Int(CGWindowLevelForKey(.statusWindow))
        func isMenuRow(_ window: ZoneTabVisibleWindow) -> Bool {
            guard window.frame == band else { return false }
            return (window.key.pid == agentPID && (window.level == main || window.level == status))
                || (window.ownerName == "Window Server" && window.level == main)
        }
        // Quartz returns on-screen windows from front to back.
        guard let bar = windows.lastIndex(where: isMenuRow) else { return false }
        return !windows[..<bar].contains { window in
            let nativeOverlay = window.key.pid == agentPID && band.contains(window.frame)
                && (window.level == main || window.level == status)
            return !isMenuRow(window) && !nativeOverlay && window.frame.intersects(region)
        }
    }

    static func canClickNativeItem(at point: CGPoint, on display: CGRect, agentPID: pid_t,
                                   windows: [ZoneTabVisibleWindow]) -> Bool {
        let ordering = ZoneTabMenuBarOrdering()
        let region = CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        guard display.contains(region),
              let band = ordering.row(on: display, visible: windows).frame, !band.isNull,
              abs(band.minY - display.minY) <= 2, band.contains(region) else { return false }
        return canSampleVisibleRegion(region, band: band, agentPID: agentPID, windows: windows)
    }

    @MainActor static func postNativeClick(at point: CGPoint, on display: CGRect, agentPID: pid_t,
                                           ifPointerRemainsAt origin: CGPoint) -> Bool {
        guard CGPreflightPostEventAccess(), let cursor = CGEvent(source: nil)?.location,
              hypot(cursor.x - origin.x, cursor.y - origin.y) <= 3,
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              !CGEventSource.buttonState(.combinedSessionState, button: .right),
              canClickNativeItem(at: point, on: display, agentPID: agentPID, windows: onScreenWindows()),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { return false }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    @MainActor private static func onScreenFrame(display: CGRect, band: CGRect, region: CGRect, agentPID: pid_t) async -> Frame? {
        func isUnobstructed() -> Bool {
            canSampleVisibleRegion(region, band: band, agentPID: agentPID, windows: onScreenWindows())
        }
        guard display.contains(region), isUnobstructed() else { return nil }
        let config = SCScreenshotConfiguration()
        config.showsCursor = false
        guard let output = try? await SCScreenshotManager.captureScreenshot(rect: region, configuration: config),
              let image = output.sdrImage, isUnobstructed() else { return nil }
        let scale = CGFloat(image.width) / region.width
        guard abs(CGFloat(image.height) - region.height * scale) <= 1 else { return nil }
        return Frame(image: image, band: region, isolated: false)
    }

    @MainActor private static func onScreenWindows() -> [ZoneTabVisibleWindow] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return ZoneTabController.visibleWindows(rows)
    }

    @MainActor static func menuRow(on display: CGRect) -> ZoneTabMenuBarOrdering.Row {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]], !rows.isEmpty else { return .ambiguous }
        return ZoneTabMenuBarOrdering().row(on: display, visible: ZoneTabController.visibleWindows(rows))
    }

    @MainActor static func capture(display: CGRect, band: CGRect, agentPID: pid_t,
                                   inventory: NativeMenuMirrorDiscovery.Inventory, preferIsolated: Bool,
                                   hiddenWindowID: CGWindowID?) async -> Sources? {
        guard CGPreflightScreenCaptureAccess(), display.contains(band),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let menu = content.windows.filter {
            $0.owningApplication?.processID == agentPID
                && ($0.windowID == hiddenWindowID || $0.title?.lowercased().replacingOccurrences(of: " ", with: "") == "menubar")
                && band.insetBy(dx: -1, dy: -1).contains($0.frame)
                && $0.frame.insetBy(dx: -1, dy: -1).contains(band)
        }
        var sources = Sources(isolated: nil)
        var itemFrames = inventory.items.map(\.frame)
        if preferIsolated, menu.count == 1, let window = menu.first,
           let frame = await isolatedFrame(of: window, agentPID: agentPID) {
            (sources, itemFrames) = await Task.detached {
                var result = Sources(isolated: frame)
                let missing = result.missingFrames(in: inventory)
                return (result, missing)
            }.value
            ZonalPerformance.shared.record("menu.visibleFallback", detail: "slots=\(itemFrames.count)/\(inventory.items.count)")
            if itemFrames.isEmpty { return sources }
        }
        let regions = visibleRegions(for: itemFrames, in: band, agentPID: agentPID, windows: onScreenWindows())
        for region in regions {
            if let actual = await onScreenFrame(display: display, band: band, region: region, agentPID: agentPID) {
                sources.onScreen.append(actual)
            }
        }
        if !preferIsolated, menu.count == 1, let window = menu.first {
            sources.isolated = await isolatedFrame(of: window, agentPID: agentPID)
        }
        if sources.isolated != nil && !sources.onScreen.isEmpty { return sources }
        guard let screen = content.displays.first(where: { CGDisplayBounds($0.displayID) == display }) else { return sources }
        // The visible compositor may carry colors absent in the independent window.
        let exclusions = content.windows.filter { window in
            let candidate = window.frame
            return !band.insetBy(dx: -1, dy: -1).contains(candidate)
                || candidate.width < band.width * 0.9
        }
        let filter = SCContentFilter(display: screen, excludingWindows: exclusions)
        filter.includeMenuBar = true
        guard let configuration = configuration(for: band, filter: filter) else { return sources }
        configuration.sourceRect = band.offsetBy(dx: -display.minX, dy: -display.minY)
        if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
            sources.composited = Frame(image: image, band: band, isolated: false)
        }
        return sources
    }

    private static func configuration(for area: CGRect, filter: SCContentFilter) -> SCStreamConfiguration? {
        let scale = CGFloat(filter.pointPixelScale)
        guard scale.isFinite, scale > 0 else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int((area.width * scale).rounded())
        config.height = Int((area.height * scale).rounded())
        config.showsCursor = false
        config.capturesAudio = false
        return config
    }

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    static func icon(from image: CGImage, frame: CGRect, band: CGRect, isolated: Bool = false,
                     exactSlot: Bool = false) -> Glyph? {
        guard let rect = pixelRect(for: frame, in: band, size: CGSize(width: image.width, height: image.height)),
              let crop = image.cropping(to: rect), crop.width > 2,
              let context = bitmap(width: crop.width, height: crop.height),
              let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))

        let rows = 0..<crop.height
        func hasInk(_ y: Int, atLeast threshold: UInt8) -> Bool {
            (0..<crop.width).contains { data[y * context.bytesPerRow + $0 * 4 + 3] >= threshold }
        }
        let sides = rows.flatMap { y in
            [data[y * context.bytesPerRow + 3], data[y * context.bytesPerRow + (crop.width - 1) * 4 + 3]]
        }
        let clearMargins = (sides.max() ?? 0) < 48
        let transparentSlot = exactSlot && rows.contains { y in
            (0..<crop.width).contains { data[y * context.bytesPerRow + $0 * 4 + 3] < 16 }
        }
        if isolated && !exactSlot && (sides.min() ?? 255) < 16 && !clearMargins { return nil }
        let keepsOriginal = isolated && (clearMargins || transparentSlot)
        if !keepsOriginal {
            // A screen capture includes the bar behind the item. Remove that backing without recoloring the artwork.
            func sample(_ pixel: UnsafeMutablePointer<UInt8>) -> [Int] { (0..<4).map { Int(pixel[$0]) } }
            func agrees(_ first: [Int], _ second: [Int]) -> Bool {
                first[3] >= 230 && second[3] >= 230 && (0..<3).allSatisfy { abs(first[$0] - second[$0]) <= 36 }
            }
            let top = (0..<crop.width).map { sample(data + $0 * 4) }
            let bottom = (0..<crop.width).map { sample(data + (crop.height - 1) * context.bytesPerRow + $0 * 4) }
            for y in rows {
                let left = data + y * context.bytesPerRow
                let leading = sample(left), trailing = sample(left + (crop.width - 1) * 4)
                let agreesHorizontally = agrees(leading, trailing)
                let atTop = Double(y) / Double(max(1, crop.height - 1))
                for x in 0..<crop.width {
                    let pixel = left + x * 4
                    let fraction = Double(x) / Double(crop.width - 1)
                    var horizontalDifference = 0, verticalDifference = 0, marginDifference = 0
                    for channel in 0..<3 {
                        let horizontal = leading[channel] + Int(Double(trailing[channel] - leading[channel]) * fraction)
                        let vertical = top[x][channel] + Int(Double(bottom[x][channel] - top[x][channel]) * atTop)
                        let value = Int(pixel[channel])
                        horizontalDifference = max(horizontalDifference, abs(value - horizontal))
                        verticalDifference = max(verticalDifference, abs(value - vertical))
                        marginDifference = max(marginDifference, abs(horizontal - vertical))
                    }
                    // A colored badge may reach both sides of its slot. Use the clear margins above and below it.
                    let difference: Int
                    if agrees(top[x], bottom[x]) && (!agreesHorizontally || marginDifference > 36) {
                        difference = verticalDifference
                    } else if agreesHorizontally {
                        difference = horizontalDifference
                    } else {
                        return nil
                    }
                    let alpha = min(Int(pixel[3]), max(0, difference - 7) * 255 / 20)
                    for channel in 0..<3 {
                        pixel[channel] = UInt8(Int(pixel[channel]) * alpha / max(1, Int(pixel[3])))
                    }
                    pixel[3] = UInt8(alpha)
                }
            }
        }
        guard let firstEdge = rows.first(where: { hasInk($0, atLeast: 16) }),
              let lastEdge = rows.last(where: { hasInk($0, atLeast: 16) }) else { return nil }
        let firstCore = rows.first(where: { hasInk($0, atLeast: 64) }) ?? firstEdge
        let lastCore = rows.last(where: { hasInk($0, atLeast: 64) }) ?? lastEdge
        let fringe = firstEdge < firstCore || lastEdge > lastCore ? min(1, firstCore, crop.height - 1 - lastCore) : 0
        let height = lastCore - firstCore + 1 + 2 * fringe
        guard let normalized = context.makeImage()?.cropping(to: CGRect(x: 0, y: firstCore - fringe, width: crop.width, height: height))
        else { return nil }
        // Keep the full slot for capture matching. Space only the visible artwork when drawing the strip.
        var firstColumn = crop.width
        var lastColumn = -1
        for y in (firstCore - fringe)..<(firstCore - fringe + height) {
            let row = data + y * context.bytesPerRow
            for x in 0..<crop.width where row[x * 4 + 3] >= 16 {
                firstColumn = min(firstColumn, x)
                lastColumn = max(lastColumn, x)
            }
        }
        return Glyph(image: normalized, size: CGSize(width: frame.width, height: CGFloat(height) * band.height / CGFloat(image.height)),
                     inkColumns: firstColumn..<(lastColumn + 1))
    }

}
