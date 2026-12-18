import AppKit
import CoreImage
import ImageIO

// Only the desktop image file is an input. A screen or window capture could
// include app content, the native menu, other Spaces or Zonal's own panels.
struct ZoneTabWallpaper: Equatable, Sendable {
    let url: URL
    var scaling: NSImageScaling = .scaleProportionallyUpOrDown
    var clips = false
    var fill: CGColor = CGColor(gray: 0.5, alpha: 1)

    @MainActor static func current(for display: CGRect) -> Self? {
        let screens = NSScreen.screens.filter { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayBounds(id.uint32Value) == display
        }
        guard screens.count == 1, let screen = screens.first,
              let url = NSWorkspace.shared.desktopImageURL(for: screen), url.isFileURL else { return nil }
        let options = NSWorkspace.shared.desktopImageOptions(for: screen)
        var source = Self(url: url)
        if let value = options?[.imageScaling] as? NSNumber, let scaling = NSImageScaling(rawValue: value.uintValue) {
            source.scaling = scaling
        }
        source.clips = (options?[.allowClipping] as? NSNumber)?.boolValue ?? false
        if let color = (options?[.fillColor] as? NSColor)?.usingColorSpace(.sRGB) {
            source.fill = color.withAlphaComponent(1).cgColor
        }
        return source
    }

    func placement(image: CGSize, display: CGSize) -> CGRect {
        let x = display.width / image.width, y = display.height / image.height
        let scale: CGFloat
        switch scaling {
        case .scaleAxesIndependently: return CGRect(origin: .zero, size: display)
        case .scaleNone: scale = 1
        case .scaleProportionallyDown: scale = min(1, x, y)
        default: scale = clips ? max(x, y) : min(x, y)
        }
        let width = image.width * scale, height = image.height * scale
        return CGRect(x: (display.width - width) / 2, y: (display.height - height) / 2, width: width, height: height)
    }

    // Blur once in display coordinates before slicing into zones. A low
    // resolution image is sufficient for a 24-point blur, even on Retina.
    func blurred(for display: CGSize) -> CGImage? {
        guard display.width > 0, display.height > 0, url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = info[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        let rotated = (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let original = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let scale = min(0.125, 1024 / max(display.width, display.height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(ceil(display.width * scale)), height: Int(ceil(display.height * scale)),
                  bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.scaleBy(x: CGFloat(context.width) / display.width, y: CGFloat(context.height) / display.height)
        context.setFillColor(fill)
        context.fill(CGRect(origin: .zero, size: display))
        context.draw(thumbnail, in: placement(image: original, display: display))
        guard let image = context.makeImage() else { return nil }
        let input = CIImage(cgImage: image)
        let frost = input.clampedToExtent().applyingGaussianBlur(sigma: 24 * scale)
        return CIContext().createCGImage(frost, from: input.extent, format: .RGBA8, colorSpace: space)
    }
}

@MainActor
final class ZoneTabWallpaperCache {
    private struct Entry: Sendable {
        let source: ZoneTabWallpaper
        let modified: Date?
        let image: CGImage?
        let failures: Int
        let retryAt: TimeInterval

        // A transient read failure must not permanently poison a file's cache entry.
        // Retry on the next poll, backing off to one decode per minute for broken files.
        static func load(_ source: ZoneTabWallpaper, size: CGSize, modified: Date?, previous: Entry?,
                         now: TimeInterval) -> Entry {
            var failures = 0
            if let previous, previous.source == source, previous.modified == modified {
                if previous.image != nil || now < previous.retryAt { return previous }
                failures = previous.failures
            }
            let image = source.blurred(for: size)
            let delay = min(60, 5 * exp2(Double(failures)))
            return Entry(source: source, modified: modified, image: image,
                         failures: image == nil ? min(4, failures + 1) : 0, retryAt: now + delay)
        }
    }
    private var entries: [CGRect: Entry] = [:]
    private var displays = Set<CGRect>()
    private(set) var shades: [CGRect: CGRect] = [:]
    private var shadeMissingSince: [CGRect: TimeInterval] = [:]
    private var nextCheck = -Double.infinity
    private var task: Task<Void, Never>?
    private let source: @MainActor (CGRect) -> ZoneTabWallpaper?

    init(source: @escaping @MainActor (CGRect) -> ZoneTabWallpaper? = ZoneTabWallpaper.current) {
        self.source = source
    }

    subscript(display: CGRect) -> CGImage? { entries[display]?.image }

    // The desktop shade can disappear behind the menu or return a few
    // frames after it slides away. Only a settled desktop can revoke it.
    func updateShades(visible: [ZoneTabVisibleWindow]?, now: TimeInterval) {
        let ordering = ZoneTabMenuBarOrdering()
        for display in displays {
            guard let visible, ordering.row(on: display, visible: visible) == .absent else {
                shadeMissingSince[display] = nil
                continue
            }
            if let shade = ordering.wallpaperShade(on: display, visible: visible) {
                shades[display] = shade
                shadeMissingSince[display] = nil
            } else if shades[display] != nil {
                let since = shadeMissingSince[display, default: now]
                shadeMissingSince[display] = since
                if now - since >= 0.5 {
                    shades[display] = nil
                    shadeMissingSince[display] = nil
                }
            }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        entries.removeAll()
        displays.removeAll()
        shades.removeAll()
        shadeMissingSince.removeAll()
        nextCheck = -Double.infinity
    }

    func refresh(displays requested: Set<CGRect>, now: TimeInterval, changed: @escaping () -> Void) {
        if displays != requested {
            reset()
            displays = requested
        }
        guard !requested.isEmpty, task == nil, now >= nextCheck else { return }
        nextCheck = now + 5
        // Defer the workspace query until the current input/layout pass has finished.
        task = Task { [weak self, source, entries] in
            guard !Task.isCancelled else { return }
            let sources = requested.compactMap { frame in source(frame).map { (frame, $0) } }
            let next = await Task.detached(priority: .utility) {
                var result: [CGRect: Entry] = [:]
                for (frame, wallpaper) in sources {
                    let modified = (try? FileManager.default.attributesOfItem(atPath: wallpaper.url.path)[.modificationDate]) as? Date
                    result[frame] = Entry.load(wallpaper, size: frame.size, modified: modified,
                                               previous: entries[frame], now: now)
                }
                return result
            }.value
            // A Space change or suspension can invalidate a decode in flight.
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.entries = next
            if requested.contains(where: { entries[$0]?.image !== next[$0]?.image }) { changed() }
        }
    }
}
