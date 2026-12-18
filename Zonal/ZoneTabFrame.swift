import SwiftUI

// Quartz coordinates throughout; the panel includes the tray's transparent shadow margin.
struct ZoneTabFrameGeometry: Equatable {
    static let effectOutset: CGFloat = 12

    var windowFrame: CGRect
    var stripFrame: CGRect
    var panelFrame: CGRect
    var surfaceFrame: CGRect
    let tabPadding: CGFloat

    var localSurfaceFrame: CGRect {
        surfaceFrame.offsetBy(dx: -panelFrame.minX, dy: -panelFrame.minY)
    }

    init(zoneFrame: CGRect, edge: ZoneTabEdge, borderWidth: CGFloat = ZoneTabMetrics.defaultBorderWidth) {
        let borderWidth = ZoneTabMetrics.clampedBorderWidth(borderWidth)
        tabPadding = max(ZoneTabMetrics.minimumPadding, borderWidth)
        surfaceFrame = CGRect(origin: zoneFrame.origin,
                              size: CGSize(width: max(1, zoneFrame.width), height: max(1, zoneFrame.height)))
        // Shadow space belongs outside the visible frame, not between it and the native window.
        panelFrame = surfaceFrame.insetBy(dx: -Self.effectOutset, dy: -Self.effectOutset)
        let innerFrame = surfaceFrame.insetBy(dx: min(borderWidth, (surfaceFrame.width - 1) / 2),
                                              dy: min(borderWidth, (surfaceFrame.height - 1) / 2))
        let extent = edge.isVertical ? surfaceFrame.width : surfaceFrame.height
        let oppositeBorder = edge.isVertical ? innerFrame.minX - surfaceFrame.minX : innerFrame.minY - surfaceFrame.minY
        let thickness = min((edge.isVertical ? 136 : 24) + 2 * tabPadding, max(0, extent - oppositeBorder - 1))
        windowFrame = innerFrame
        // The tab band includes its entire padding; it does not sit inside another border.
        stripFrame = surfaceFrame
        switch edge {
        case .top:
            stripFrame.size.height = thickness
            windowFrame.origin.y = max(innerFrame.minY, stripFrame.maxY)
            windowFrame.size.height = innerFrame.maxY - windowFrame.minY
        case .bottom:
            stripFrame.origin.y = surfaceFrame.maxY - thickness
            stripFrame.size.height = thickness
            windowFrame.size.height = min(innerFrame.maxY, stripFrame.minY) - innerFrame.minY
        case .left:
            stripFrame.size.width = thickness
            windowFrame.origin.x = max(innerFrame.minX, stripFrame.maxX)
            windowFrame.size.width = innerFrame.maxX - windowFrame.minX
        case .right:
            stripFrame.origin.x = surfaceFrame.maxX - thickness
            stripFrame.size.width = thickness
            windowFrame.size.width = min(innerFrame.maxX, stripFrame.minX) - innerFrame.minX
        }
    }
}

// Where a rounded window leaves the frame exposed, let the strip blend into
// the backing and the real window shadow. Keep the center frosted right up to
// the straight edge of the window. No drawing or input extends over the app.
private struct ZoneTabStripCoverage: View {
    let panel: CGRect
    let window: CGRect?
    let radius: CGFloat
    var backingCutout = false

    var body: some View {
        if let window, panel.height > 0 {
            let touchesWindow = panel.maxY >= window.minY
            // A notch can end the panel a few points before the window. In
            // that case the join is exposed across the entire lane.
            let depth = min(panel.height / 2, touchesWindow ? min(12, max(8, radius)) : 6)
            let straight = window.width - 2 * radius
            // Finish restoring the backing before the front starts to fade.
            // Two half-opaque layers would let 25% of the desktop leak through.
            let start = backingCutout ? min(panel.height, depth + 4) : depth
            let end = backingCutout ? depth : 1
            LinearGradient(colors: [.black, .clear],
                startPoint: UnitPoint(x: 0.5, y: 1 - start / panel.height),
                endPoint: UnitPoint(x: 0.5, y: 1 - end / panel.height))
                .overlay {
                    if touchesWindow, straight > 0 {
                        let ramp = min(0.5, max(8, radius) / straight)
                        let clear = backingCutout ? ramp : 0
                        let solid = backingCutout ? min(0.5, ramp + 4 / straight) : ramp
                        LinearGradient(stops: [
                            .init(color: .clear, location: clear),
                            .init(color: .black, location: solid),
                            .init(color: .black, location: 1 - solid),
                            .init(color: .clear, location: 1 - clear)
                        ], startPoint: .leading, endPoint: .trailing)
                        .frame(width: straight)
                        .offset(x: window.midX - panel.midX)
                    }
                }
        } else {
            Color.black
        }
    }
}

// The raised strip owns the top surface. Leave the rounded outline and
// shadow with the backing, even on displays split by a camera cutout.
struct ZoneTabSurfacePartition: ViewModifier {
    let snapshot: ZoneTabSnapshot
    let radius: CGFloat

    func body(content: Content) -> some View {
        let panel = snapshot.panelFrame()
        let window = snapshot.hasFittedWindows && snapshot.layout.style == .frame ? snapshot.layout.windowFrame : nil
        if snapshot.drawsStripSurface {
            content.mask { ZoneTabStripCoverage(panel: panel, window: window, radius: radius) }
        } else if !snapshot.frostedStrips.isEmpty {
            let surface = snapshot.surfaceFrame
            let outerRadius = window == nil ? 10 : radius + snapshot.layout.borderWidth
            content.mask {
                Color.black.overlay(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        ForEach(snapshot.frostedStrips, id: \.self) { strip in
                            ZoneTabStripCoverage(panel: strip, window: window, radius: radius, backingCutout: true)
                                .frame(width: strip.width, height: strip.height)
                                .clipped()
                                .offset(x: strip.minX - surface.minX, y: strip.minY - surface.minY)
                        }
                    }
                    .frame(width: surface.width, height: surface.height, alignment: .topLeading)
                    .clipShape(RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
                    .offset(x: surface.minX - panel.minX, y: surface.minY - panel.minY)
                    // Apply destinationOut to the finished mask, including
                    // both gradients when there's just one flat strip.
                    .compositingGroup()
                    .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
        } else {
            content
        }
    }
}

// Both tab backings draw their shadow inside the transparent hosting panel.
struct ZoneTabSurface: View {
    var surfaceFrame: CGRect
    var cornerRadius: CGFloat
    var borderOpacity: Double
    var isStrip: Bool
    var wallpaper: CGImage? = nil
    var display: CGRect? = nil
    var wallpaperShade: CGRect? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder private func background(_ shape: RoundedRectangle) -> some View {
        if let display {
            // An opaque base keeps the glass independent of app content even
            // during a wallpaper change and when no image is available.
            let dark = colorScheme == .dark
            Color(white: dark ? 0.14 : 0.94)
                .overlay {
                    if let wallpaper, !reduceTransparency {
                        Image(decorative: wallpaper, scale: 1)
                            .resizable()
                            .frame(width: display.width, height: display.height)
                            .offset(x: display.midX - surfaceFrame.midX, y: display.midY - surfaceFrame.midY)
                            .opacity(dark ? 0.32 : 0.40)
                    }
                }
                .clipShape(shape)
        } else {
            shape.fill(.regularMaterial)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let surface = background(shape)
            .overlay {
                if let wallpaperShade, wallpaperShade.intersects(surfaceFrame) {
                    // Reproduce the desktop-level falloff where the rounded panel covers it.
                    LinearGradient(colors: [.black.opacity(ZoneTabMenuBarOrdering.wallpaperShadeOpacity), .clear],
                        startPoint: UnitPoint(x: 0.5, y: (wallpaperShade.minY - surfaceFrame.minY) / surfaceFrame.height),
                        endPoint: UnitPoint(x: 0.5, y: (wallpaperShade.maxY - surfaceFrame.minY) / surfaceFrame.height))
                        .clipShape(shape)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(borderOpacity), lineWidth: 1)
            }
        Group {
            if isStrip {
                surface
            } else {
                surface.shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1)
            }
        }
        .frame(width: surfaceFrame.width, height: surfaceFrame.height)
        .offset(x: surfaceFrame.minX, y: surfaceFrame.minY)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}
