import AppKit

struct ZoneTabGroupPolicy {
    // A focused full-screen Space only owns its display. Stay hidden everywhere if it cannot be identified.
    static func displaysOutsideFullScreen(_ frame: CGRect?, in snapshot: DisplaySnapshot) -> Set<UInt32> {
        guard let frame else { return [] }
        let matches = snapshot.displays.filter { $0.frame.matchesPlacement(to: frame) }
        guard matches.count == 1, let covered = matches.first else { return [] }
        return Set(snapshot.displays.filter { $0.id != covered.id && !$0.frame.intersects(frame) }.map(\.id))
    }

    // Equal frames only; intersecting rectangles do not imply a shared stack.
    static func owner(for zone: Zone, profile: DisplayProfile,
                      sameArea: (Zone, Zone) -> Bool = {
                          $0.frame == $1.frame && ($0.displayRoleID ?? .workspace) == ($1.displayRoleID ?? .workspace)
                      }) -> Zone? {
        let candidates = profile.zones.filter {
            profile.appearance(for: $0).presentation.isTabbed && sameArea(zone, $0)
        }
        return candidates.first { $0.id == profile.mainZoneID } ?? candidates.first
            ?? (profile.appearance(for: zone).presentation.isTabbed ? zone : nil)
    }
}

// Quartz coordinates: top is minY. Every fitted member shares the same content frame.
struct ZoneTabLayout: Equatable {
    static let menuBarRowHeight: CGFloat = 24

    struct MenuBarSpace: Equatable {
        var displayFrame: CGRect
        var isNotched: Bool
        var band: CGRect
        var tabs: CGRect
        var controls: CGRect?
    }

    var stripFrame: CGRect
    var windowFrame: CGRect
    var style: ZoneTabStyle
    var zoneFrame: CGRect

    var borderWidth: CGFloat
    var tabPadding: CGFloat
    var menuBarSpace: MenuBarSpace?

    init(zoneFrame: CGRect, edge: ZoneTabEdge, style: ZoneTabStyle = .frame,
         borderWidth: CGFloat = ZoneTabMetrics.defaultBorderWidth,
         topOf display: DisplaySnapshot.Display? = nil) {
        self.style = style
        self.zoneFrame = zoneFrame
        self.borderWidth = ZoneTabMetrics.clampedBorderWidth(borderWidth)
        switch style {
        case .shelf:
            let geometry = ZoneTabShelfGeometry(zoneFrame: zoneFrame, edge: edge)
            windowFrame = geometry.windowFrame
            stripFrame = geometry.stripFrame
            tabPadding = ZoneTabMetrics.minimumPadding
        case .frame:
            let geometry = ZoneTabFrameGeometry(zoneFrame: zoneFrame, edge: edge, borderWidth: self.borderWidth)
            windowFrame = geometry.windowFrame
            stripFrame = geometry.stripFrame
            tabPadding = geometry.tabPadding
        }
        guard edge == .top, let display, display.menuBarAutoHides == true,
              let menuBarHeight = display.menuBarHeight else { return }
        let notchDepth = display.notchDepth ?? 0
        let notched = notchDepth > 0
        let height = notched ? notchDepth : max(menuBarHeight, 32)
        // Carry the layout's top spacing into reclaimed space on flat displays.
        let topSpacing = notched ? 0 : max(0, zoneFrame.minY - display.placementFrame.minY)
        let band = CGRect(x: zoneFrame.minX, y: display.frame.minY + topSpacing, width: zoneFrame.width, height: height)
        let available = (notched ? display.notchAreas ?? [] : [band]).compactMap { area -> CGRect? in
            let frame = band.intersection(area)
            return frame.width >= 96 && frame.height >= 28 ? frame : nil
        }.sorted { $0.minX < $1.minX }
        guard let tabArea = available.first else { return }
        let controlArea = available.dropFirst().first {
            min(tabArea.maxY, $0.maxY) - max(tabArea.minY, $0.minY) >= 28
        }
        // Both AppKit hosts use the same vertical lane, even if the safe areas are offset.
        let laneTop = max(tabArea.minY, controlArea?.minY ?? tabArea.minY)
        let laneBottom = min(tabArea.maxY, controlArea?.maxY ?? tabArea.maxY)
        let stripHeight = notched ? laneBottom - laneTop : min(laneBottom - laneTop, 32)
        let stripY = laneBottom - stripHeight
        func strip(in area: CGRect) -> CGRect {
            CGRect(x: area.minX, y: stripY, width: area.width, height: stripHeight)
        }
        let backingTop = notched ? min(tabArea.minY, controlArea?.minY ?? tabArea.minY) : stripY
        let backingBottom = max(tabArea.maxY, controlArea?.maxY ?? tabArea.maxY)
        let windowTop: CGFloat
        if notched && style == .frame {
            // The notch band already reserves height above the window for the tabs and frame.
            let minimumFrameBottom = backingTop + Self.menuBarRowHeight + self.borderWidth
            windowTop = max(zoneFrame.minY, backingBottom, minimumFrameBottom)
        } else {
            let gap: CGFloat = style == .shelf ? 4 : 0
            let zoneTop = zoneFrame.minY + (style == .frame ? self.borderWidth : 0)
            windowTop = max(zoneTop, backingBottom + gap)
        }
        guard windowTop <= windowFrame.minY else { return }
        windowFrame = CGRect(x: windowFrame.minX, y: windowTop, width: windowFrame.width,
                             height: windowFrame.maxY - windowTop)
        menuBarSpace = MenuBarSpace(displayFrame: display.frame, isNotched: notched,
            band: CGRect(x: band.minX, y: backingTop, width: band.width, height: backingBottom - backingTop),
            tabs: strip(in: tabArea), controls: controlArea.map { strip(in: $0) })
    }

    func panelFrame(edge: ZoneTabEdge) -> CGRect {
        switch style {
        case .shelf: ZoneTabShelfGeometry(zoneFrame: zoneFrame, edge: edge).panelFrame
        case .frame: ZoneTabFrameGeometry(zoneFrame: zoneFrame, edge: edge, borderWidth: borderWidth).panelFrame
        }
    }

}

struct ZoneTabSnapshot: Equatable {
    enum Part: Hashable {
        case standard, backing, menuBarTabs, menuBarControls

        var isInMenuBar: Bool { self == .menuBarTabs || self == .menuBarControls }
    }

    var zoneID: ZoneID
    var edge: ZoneTabEdge
    var layout: ZoneTabLayout
    var items: [SwitcherItem]
    var showsNames = true
    var outlineStyle = WindowOutlineStyle()
    var hasFittedWindows = true
    var otherZoneItems: [SwitcherItem] = []
    var stackItems: [SwitcherItem] = []
    var fittedWindowIDs: Set<LiveWindowID> = []
    var showsClock = false
    var systemControls: SystemControlSettings? = nil
    var moveDestinations: [Zone] = []
    var sizeActions: [UUID: ZoneTabAction] = [:]
    var part: Part = .standard
    // The backing must leave the material to the primary strips wherever they draw.
    // Copies in verified native menu gaps never own a strip-wide surface.
    private(set) var frostedStrips: [CGRect] = []
    var menuBarGap: CGRect? = nil
    var menuBarGapIndex = 0
    var yieldsToNativeMenu = false
    var duplicatesPrimaryInput = false
    private(set) var topInputOutset: CGFloat = 0
    var hostsStatusItems = false
    var statusDisplayFrame: CGRect?
    var mirrorDisplay: CGRect? { statusDisplayFrame ?? layout.menuBarSpace?.displayFrame }
    var showsNativeMenuItems = false
    var nativeMenuPaletteEnabled = false
    var nativeMenuWallpaperShade: CGRect?
    var wallpaper: CGImage?
    var nativeMenuItemPreferences: [NativeMenuItemPreference] = []
    var nativeMenuBundleIDs: [String] = []
    var nativeMenuProfileID = ""

    var orderingItems: [SwitcherItem] { stackItems.isEmpty ? items : stackItems }
    var controlItems: [SystemControlItem] {
        guard let systemControls, systemControls.isEnabled, !systemControls.items.isEmpty else { return [] }
        return systemControls.visibleItems(hasBattery: SystemControlMonitor.hasInternalBattery)
    }

    var backingSurface: CGRect? { part.isInMenuBar ? nil : surfaceFrame }

    // Both notch lanes and the frame share the same outer curve. Gap copies must
    // leave the native menu visible between their individual controls.
    var drawsStripSurface: Bool { part.isInMenuBar && menuBarGap == nil }

    var surfaceFrame: CGRect {
        let framesWindow = hasFittedWindows && layout.style == .frame
        if let space = layout.menuBarSpace {
            // The notch divides the controls, but the material is one zone-wide surface.
            return framesWindow ? space.band.union(layout.zoneFrame) : space.band
        }
        if framesWindow {
            return ZoneTabFrameGeometry(zoneFrame: layout.zoneFrame, edge: edge,
                                        borderWidth: layout.borderWidth).surfaceFrame
        }
        return layout.stripFrame
    }

    // Parts ordered below the stack must agree on intervening windows, even
    // when they touch only the shadow margin.
    var backingPanelFrame: CGRect {
        surfaceFrame.insetBy(dx: -ZoneTabShelfGeometry.effectOutset, dy: -ZoneTabShelfGeometry.effectOutset)
    }

    func panelFrame() -> CGRect {
        if let menuBarGap { return menuBarGap }
        if part.isInMenuBar, let space = layout.menuBarSpace {
            // The input reaches the safe edge. Keep the drawn row centered and respect zone spacing.
            let strip = layout.stripFrame
            let lane = [space.tabs, space.controls].compactMap { $0 }.first { $0.minX == strip.minX }
            let top = max(space.displayFrame.minY, min(strip.minY, lane?.minY ?? strip.minY)) - topInputOutset
            return CGRect(x: strip.minX, y: top, width: strip.width, height: strip.maxY - top)
        }
        return backingPanelFrame
    }

    func reachingScreenEdge(in topology: DisplaySnapshot) -> Self {
        // WindowServer skips the first point of a transparent panel even when that row is painted.
        // Put that point offscreen, never over a higher display, a notch or intentional spacing.
        guard part == .menuBarTabs, menuBarGap == nil, let display = layout.menuBarSpace?.displayFrame,
              panelFrame().minY == display.minY, topology.displays.contains(where: { $0.frame == display })
        else { return self }
        let strip = layout.stripFrame
        let extra = CGRect(x: strip.minX, y: display.minY - 1, width: strip.width, height: 1)
        guard !topology.displays.contains(where: { $0.frame.intersects(extra) }) else { return self }
        var result = self
        result.topInputOutset = extra.height
        return result
    }

    func partsAroundNativeMenu(row: CGRect, occupied: [CGRect]?) -> [Self] {
        let footprint = panelFrame()
        guard !row.isNull, row.intersects(footprint) else { return [self] }
        // The native row is above the ordinary panel. Leave its uncovered pixels live during a slide.
        var primary = self
        let buttons = layout.stripFrame.insetBy(dx: 0, dy: layout.tabPadding)
        primary.yieldsToNativeMenu = row.contains(buttons)
        guard let occupied, !occupied.isEmpty else { return [primary] }
        let gaps = ZoneTabMenuBarGeometry.gaps(in: footprint, occupied: occupied)
            .filter { $0.width >= ZoneTabLayout.menuBarRowHeight }
        return [primary] + gaps.enumerated().map { index, gap in
            var part = self
            part.menuBarGap = gap
            part.menuBarGapIndex = index + 1
            part.duplicatesPrimaryInput = !primary.yieldsToNativeMenu
            return part
        }
    }

    func presentationParts() -> [Self] {
        guard let space = layout.menuBarSpace else { return [self] }
        var tabs = self
        if !space.isNotched {
            tabs.layout.stripFrame = space.tabs
            tabs.layout.tabPadding = (space.tabs.height - ZoneTabLayout.menuBarRowHeight) / 2
            // Lift only the strip. The backing still belongs behind the fitted windows.
            var backing = tabs
            backing.part = .backing
            tabs.part = .menuBarTabs
            backing.frostedStrips = [tabs.panelFrame()]
            return [backing, tabs]
        }
        let bandBottom = hasFittedWindows && layout.style == .frame ? layout.windowFrame.minY : space.band.maxY
        func alignedStrip(in area: CGRect) -> CGRect {
            let halfRow = ZoneTabLayout.menuBarRowHeight / 2
            // Center on the visible band above the native window, clamped to the notch's safe area.
            let center = min(area.maxY - halfRow, max(area.minY + halfRow, (space.band.minY + bandBottom) / 2))
            let halfHeight = min(16, floor(min(center - area.minY, area.maxY - center)))
            return CGRect(x: area.minX, y: center - halfHeight, width: area.width, height: 2 * halfHeight)
        }
        let controls = showsNativeMenuItems || showsClock || !controlItems.isEmpty
        let tabArea = if !controls, let other = space.controls, other.width > space.tabs.width { other } else { space.tabs }
        tabs.part = .menuBarTabs
        tabs.layout.stripFrame = alignedStrip(in: tabArea)
        tabs.layout.tabPadding = (tabs.layout.stripFrame.height - ZoneTabLayout.menuBarRowHeight) / 2
        var backing = self
        backing.part = .backing
        var result = [backing]
        if let frame = space.controls, controls {
            var controls = tabs
            controls.part = .menuBarControls
            controls.layout.stripFrame = alignedStrip(in: frame)
            tabs.showsClock = false
            tabs.systemControls = nil
            tabs.showsNativeMenuItems = false
            result.append(controls)
        }
        result.append(tabs)
        result[0].frostedStrips = result.dropFirst().map { $0.panelFrame() }
        return result
    }

}
