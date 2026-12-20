import AppKit
import SwiftUI

private struct ZoneTabInputSurface: NSViewRepresentable {
    @Environment(\.nativeMenuPalette) private var palette
    var blendsWithSharedBacking: Bool

    func makeNSView(context: Context) -> ZoneTabInputView {
        let view = ZoneTabInputView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: ZoneTabInputView, context: Context) {
        // A separate input panel needs a nonzero alpha for WindowServer hit testing.
        // Leave the visible tint to the single material behind it.
        let opacity = blendsWithSharedBacking ? 1.0 / 255 : 0.08
        let tint: NSColor = switch palette {
        case .lightInk: .black
        case .darkInk: .white
        case nil: .windowBackgroundColor
        }
        view.layer?.backgroundColor = tint.withAlphaComponent(opacity).cgColor
    }
}

final class ZoneTabInputView: NSView {
    weak var scrollTarget: NSView?
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func scrollWheel(with event: NSEvent) {
        if let scrollTarget { scrollTarget.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }
}

struct ZoneTabStripView: View {
    var snapshot: ZoneTabSnapshot
    var focus: (UUID) -> Void
    var cornerRadius: CGFloat = 16
    var performAction: (UUID, ZoneTabAction) -> Void = { _, _ in }
    var configureMenu: (UUID, NSMenu) -> Void = { _, _ in }
    var beginPress: ((UUID, NSEvent, ZoneTabAction?) -> Void)?
    var menuBarScrollOffsets: ZoneTabMenuBarScrollOffsets? = nil
    var nativeMenuMirror: NativeMenuMirror? = nil
    @State private var notchScrollEdges = ZoneTabScrollEdges()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var usesNotchLayout: Bool {
        snapshot.part.isInMenuBar && snapshot.layout.menuBarSpace?.isNotched == true
    }
    private var menuBarGap: ZoneTabMenuBarGap? {
        guard let gap = snapshot.menuBarGap else { return nil }
        let strip = snapshot.layout.stripFrame
        return ZoneTabMenuBarGap(range: (gap.minX - strip.minX)...(gap.maxX - strip.minX),
            display: snapshot.layout.menuBarSpace?.displayFrame.offsetBy(dx: -strip.minX, dy: -strip.minY),
            wallpaper: snapshot.wallpaper,
            shade: snapshot.nativeMenuWallpaperShade?.offsetBy(dx: -strip.minX, dy: -strip.minY))
    }

    var body: some View {
        if let nativeMenuMirror, let display = snapshot.mirrorDisplay,
           snapshot.nativeMenuPaletteEnabled || (snapshot.showsNativeMenuItems && snapshot.showsClock) {
            NativeMenuContent(mirror: nativeMenuMirror) { mirror in
                let palette = snapshot.nativeMenuPaletteEnabled ? mirror.palette(on: display) : nil
                let clock = snapshot.showsNativeMenuItems && snapshot.showsClock ? mirror.clock(on: display) : nil
                let preferences = mirror.effectivePreferences(snapshot.nativeMenuItemPreferences, profileID: snapshot.nativeMenuProfileID)
                let clockIsVisible = clock.map { item in
                    NativeMenuMirror.orderedItems(mirror.items[display] ?? [], preferences: preferences).contains { $0.id == item.id }
                } ?? (!snapshot.showsNativeMenuItems || !NativeMenuMirrorItem.hidesFallback(preferences) {
                    $0 == NativeMenuMirrorItem.clockIdentifier
                })
                return strip(palette: palette, nativeClock: clockIsVisible ? clock : nil, showsClock: snapshot.showsClock && clockIsVisible)
            }
        } else {
            strip(palette: nil, nativeClock: nil, showsClock: snapshot.showsClock)
        }
    }

    private func strip(palette: NativeMenuPalette?, nativeClock: NativeMenuMirrorItem?, showsClock: Bool) -> some View {
        let panel = snapshot.panelFrame()
        let strip = snapshot.layout.stripFrame.offsetBy(dx: -panel.minX, dy: -panel.minY)
        return ZStack(alignment: .topLeading) {
            if snapshot.backingSurface != nil || snapshot.drawsStripSurface {
                let framesWindow = snapshot.layout.style == .frame && snapshot.hasFittedWindows
                ZoneTabSurface(surfaceFrame: snapshot.surfaceFrame.offsetBy(dx: -panel.minX, dy: -panel.minY),
                    cornerRadius: framesWindow ? cornerRadius + snapshot.layout.borderWidth : 10,
                    borderOpacity: framesWindow ? 0.65 : 0.7,
                    isStrip: snapshot.drawsStripSurface,
                    wallpaper: snapshot.wallpaper,
                    display: snapshot.layout.menuBarSpace?.displayFrame.offsetBy(dx: -panel.minX, dy: -panel.minY),
                    wallpaperShade: snapshot.nativeMenuWallpaperShade?.offsetBy(dx: -panel.minX, dy: -panel.minY))
                    .frame(width: panel.width, height: panel.height, alignment: .topLeading)
                    .clipped()
                    .modifier(ZoneTabSurfacePartition(snapshot: snapshot, radius: cornerRadius))
            }
            if snapshot.part != .backing {
                if snapshot.menuBarGap == nil {
                    let inputTop = snapshot.part == .menuBarTabs ? 0 : strip.minY
                    ZoneTabInputSurface(blendsWithSharedBacking: snapshot.part.isInMenuBar)
                        .frame(width: strip.width, height: strip.maxY - inputTop)
                        .offset(x: strip.minX, y: inputTop)
                }
                tabContent(nativeClock: nativeClock, showsClock: showsClock)
                    .coordinateSpace(.named(ZoneTabMenuGapVisibility.coordinateSpace))
                    .clipped()
                    .offset(x: strip.minX, y: strip.minY)
            }
        }
        .frame(width: panel.width, height: panel.height, alignment: .topLeading)
        .environment(\.nativeMenuPalette, palette)
        .environment(\.colorScheme, palette?.colorScheme ?? colorScheme)
        .clipped()
        .accessibilityHidden(snapshot.yieldsToNativeMenu || snapshot.duplicatesPrimaryInput)
    }

    @ViewBuilder private func tabContent(nativeClock: NativeMenuMirrorItem?, showsClock: Bool) -> some View {
        if showsClock {
            TimelineView(.everyMinute) { context in tabContent(at: context.date, nativeClock: nativeClock) }
        } else {
            tabContent(at: nil, nativeClock: nil)
        }
    }

    private func tabContent(at date: Date?, nativeClock: NativeMenuMirrorItem?) -> some View {
        GeometryReader { geometry in
            let controls = snapshot.controlItems
            let controlsOnly = snapshot.part == .menuBarControls
            let width = geometry.size.width
            let mirrored = snapshot.showsNativeMenuItems ? nativeMenuMirror : nil
            // Keep the 24 pt zone icon, four-point separator and one usable tab ahead of the clock.
            let minimumTabs: CGFloat = controlsOnly ? 0 : 52
            let hasStatus = !controls.isEmpty || mirrored != nil
            let overflow = hasStatus || date != nil ? SystemControlLayout.overflowWidth : 0
            let spacing = min(mirrored == nil ? 6 : NativeMenuMirrorStrip.itemSpacing,
                              max(0, width - minimumTabs - overflow))
            let statusBudget = max(0, width - minimumTabs - spacing)
            let clockBudget = statusBudget - (hasStatus ? overflow + spacing : 0)
            let compactClock = date.map { clockWidth(for: $0, compact: false) > clockBudget } ?? false
            let labelWidth = date.map { clockWidth(for: $0, compact: compactClock) } ?? 0
            let showClock = date != nil && labelWidth <= clockBudget
            let capturedClock = showClock ? nativeClock : nil
            let remaining = statusBudget - (showClock ? labelWidth + (capturedClock == nil ? spacing : 0) : 0)
            let controlsWidth = max(SystemControlLayout.overflowWidth, min(200, remaining))
            Group {
                if snapshot.edge.isVertical {
                    VStack(spacing: 4) {
                        if let date { clock(at: date, compact: false).frame(maxWidth: .infinity, alignment: .trailing) }
                        if let mirrored, let display = snapshot.mirrorDisplay {
                            NativeMenuMirrorStrip(mirror: mirrored, display: display, availableWidth: 28,
                                liveClock: date != nil, liveControls: controls,
                                preferences: snapshot.nativeMenuItemPreferences, profileID: snapshot.nativeMenuProfileID, overflowOnly: true)
                        } else if !controls.isEmpty {
                            SystemControlStrip(items: controls, availableWidth: 28, vertical: true)
                        }
                        tabsArea
                    }
                } else {
                    HStack(spacing: spacing) {
                        if controlsOnly { Spacer(minLength: 0) } else { tabsArea }
                        if let mirrored, let display = snapshot.mirrorDisplay {
                            NativeMenuMirrorStrip(mirror: mirrored, display: display,
                                availableWidth: max(0, remaining),
                                liveClock: showClock, liveControls: controls,
                                preferences: snapshot.nativeMenuItemPreferences, profileID: snapshot.nativeMenuProfileID,
                                nativeClock: capturedClock, compactClock: compactClock,
                                overflowDate: !showClock && nativeClock == nil ? date : nil)
                                .environment(\.zoneTabMenuBarGap, menuBarGap)
                                .layoutPriority(1)
                        } else if !controls.isEmpty || (!showClock && date != nil) {
                            SystemControlStrip(items: controls, availableWidth: controlsWidth, vertical: false,
                                               overflowDate: showClock ? nil : date)
                                .environment(\.zoneTabMenuBarGap, menuBarGap)
                                .layoutPriority(1)
                        }
                        if showClock, capturedClock == nil, let date {
                            clock(at: date, compact: compactClock)
                        }
                    }
                    .frame(height: usesNotchLayout ? ZoneTabLayout.menuBarRowHeight : nil)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .padding(.vertical, snapshot.layout.tabPadding)
        .padding(.horizontal, horizontalPadding)
        .frame(width: snapshot.layout.stripFrame.width, height: snapshot.layout.stripFrame.height,
               alignment: snapshot.edge.isVertical ? .bottom : .trailing)
    }

    private var horizontalPadding: CGFloat {
        let normal = usesNotchLayout ? 10 : snapshot.layout.tabPadding
        guard snapshot.part == .menuBarTabs else { return normal }
        return min(normal, max(0, (snapshot.layout.stripFrame.width - 52 - SystemControlLayout.overflowWidth) / 2))
    }

    private func clockWidth(for date: Date, compact: Bool) -> CGFloat {
        return (ZoneTabClockLabel.text(for: date, compact: compact) as NSString)
            .size(withAttributes: [.font: SystemControlImages.font]).width + 6
    }

    private func clock(at date: Date, compact: Bool) -> some View {
        ZoneTabClockLabel(date: date, stacked: snapshot.edge.isVertical, compact: compact)
            .fixedSize()
            .padding(.horizontal, snapshot.showsNativeMenuItems && !snapshot.edge.isVertical ? 0 : 3)
            .frame(height: snapshot.edge.isVertical ? 36 : ZoneTabLayout.menuBarRowHeight)
            .help(date.formatted(date: .complete, time: .omitted))
            .layoutPriority(1)
            .modifier(ZoneTabMenuGapVisibility(gap: menuBarGap))
    }

    private var tabsArea: some View {
        GeometryReader { geometry in
            tabsArea(available: snapshot.edge.isVertical ? geometry.size.height : geometry.size.width)
        }
    }

    private func tabsArea(available: CGFloat) -> some View {
        Group {
            if usesNotchLayout {
                notchTabs
            } else if snapshot.otherZoneItems.isEmpty {
                ownSection
            } else if snapshot.edge.isVertical {
                VStack(spacing: 4) {
                    if !snapshot.items.isEmpty {
                        ownSection
                        Divider().frame(height: 1)
                    }
                    otherTabs.frame(height: otherExtent(available: available))
                }
            } else {
                HStack(spacing: 4) {
                    if !snapshot.items.isEmpty { ownSection }
                    if otherExtent(available: available) > 0 {
                        if !snapshot.items.isEmpty { Divider().frame(width: 1, height: 16).opacity(menuBarGap == nil ? 1 : 0) }
                        otherTabs.frame(width: otherExtent(available: available))
                    }
                }
            }
        }
        .frame(width: snapshot.edge.isVertical ? nil : available,
               height: snapshot.edge.isVertical ? available : nil)
    }

    private var notchTabs: some View {
        HStack(spacing: 4) {
            if let item = snapshot.items.first { zoneIcon(item).frame(width: 24) }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        tabs(snapshot.items, showZoneName: false)
                        if !snapshot.items.isEmpty && !snapshot.otherZoneItems.isEmpty {
                            Divider().frame(width: 1, height: 16).opacity(menuBarGap == nil ? 1 : 0)
                        }
                        tabs(snapshot.otherZoneItems, showZoneName: true)
                    }
                    .frame(height: 24)
                }
                .onScrollGeometryChange(for: ZoneTabScrollEdges.self) { geometry in
                    ZoneTabScrollEdges(visible: geometry.visibleRect, contentWidth: geometry.contentSize.width)
                } action: { _, edges in
                    notchScrollEdges = edges
                }
                .modifier(menuBarScroll(.own))
                .onChange(of: snapshot.items.first?.assignmentID) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .leading) }
                }
                .mask {
                    HStack(spacing: 0) {
                        notchFade(.leading, visible: notchScrollEdges.leading)
                        Color.black
                        notchFade(.trailing, visible: notchScrollEdges.trailing)
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: notchScrollEdges)
                }
            }
        }
    }

    private func notchFade(_ edge: HorizontalEdge, visible: Bool) -> some View {
        LinearGradient(colors: [.clear, .black],
                       startPoint: edge == .leading ? .leading : .trailing,
                       endPoint: edge == .leading ? .trailing : .leading)
            .background(Color.black.opacity(visible ? 0 : 1))
            .frame(width: 24)
    }

    private func otherExtent(available: CGFloat) -> CGFloat {
        let available = max(0, available)
        let tabExtent: CGFloat = snapshot.edge.isVertical ? 24 : (snapshot.showsNames ? 156 : 48)
        let minimum: CGFloat = snapshot.edge.isVertical ? 0 : 52
        let ownReserve = snapshot.items.isEmpty ? 0 : max(minimum, min(tabExtent, max(0, (available - 9) / 2))) + 9
        return min(CGFloat(snapshot.otherZoneItems.count) * (tabExtent + 4) - 4, max(0, available - ownReserve))
    }

    private var ownSection: some View {
        Group {
            if snapshot.edge.isVertical {
                VStack(spacing: 4) {
                    if let item = snapshot.items.first { zoneIcon(item).frame(height: 24) }
                    ownTabs
                }
            } else {
                HStack(spacing: 4) {
                    if let item = snapshot.items.first { zoneIcon(item).frame(width: 24) }
                    ownTabs
                }
            }
        }
    }

    private func zoneIcon(_ item: SwitcherItem) -> some View {
        ZoneIconView(frame: item.zoneFrame ?? .full)
            .frame(width: 20, height: 14)
            .help(item.zoneName)
            .accessibilityHidden(menuBarGap != nil)
            .accessibilityLabel("\(item.zoneName) zone")
            .opacity(menuBarGap == nil ? 1 : 0)
    }

    private var ownTabs: some View {
        ScrollViewReader { proxy in
            ScrollView(snapshot.edge.isVertical ? .vertical : .horizontal) {
                if snapshot.edge.isVertical {
                    VStack(spacing: 4) { tabs(snapshot.items, showZoneName: false) }
                } else {
                    HStack(spacing: 4) { tabs(snapshot.items, showZoneName: false) }
                }
            }
            .scrollIndicators(.hidden)
            .modifier(menuBarScroll(.own))
            .onChange(of: snapshot.items.first?.assignmentID) { _, id in
                if let id { proxy.scrollTo(id, anchor: .topLeading) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var otherTabs: some View {
        ScrollView(snapshot.edge.isVertical ? .vertical : .horizontal) {
            if snapshot.edge.isVertical {
                VStack(spacing: 4) { tabs(snapshot.otherZoneItems, showZoneName: true) }
            } else {
                HStack(spacing: 4) { tabs(snapshot.otherZoneItems, showZoneName: true) }
            }
        }
        .scrollIndicators(.hidden)
        .modifier(menuBarScroll(.other))
    }

    private func menuBarScroll(_ lane: ZoneTabMenuBarScrollOffsets.Lane) -> ZoneTabMenuBarScroll {
        ZoneTabMenuBarScroll(shared: menuBarScrollOffsets, lane: lane, primary: snapshot.menuBarGapIndex == 0)
    }

    private func tabs(_ items: [SwitcherItem], showZoneName: Bool) -> some View {
        ForEach(items, id: \.assignmentID) { item in
            HStack(spacing: 4) {
                if showZoneName { zoneIcon(item) }
                ZoneTabButton(item: item, showZoneName: showZoneName, showsNames: snapshot.showsNames, focus: focus,
                              destinations: snapshot.moveDestinations, sizeAction: snapshot.sizeActions[item.assignmentID],
                              performAction: performAction, configureMenu: configureMenu, beginPress: beginPress,
                              usesNotchLayout: usesNotchLayout)
            }
                .id(item.assignmentID)
                .frame(width: snapshot.edge.isVertical ? nil : (snapshot.showsNames ? 156 : (showZoneName ? 48 : 24)),
                       height: 24)
                .frame(maxWidth: snapshot.edge.isVertical ? .infinity : nil)
                .background(item.isActive ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4))
                // Keep the whole tab in the transparent panel's native input region.
                .background(Color.white.opacity(usesNotchLayout ? 0.08 : 0.22),
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .help("\(item.zoneName) · \(item.appName) — \(item.title ?? item.appName)")
                .modifier(ZoneTabMenuGapVisibility(gap: menuBarGap, isTab: true))
        }
    }
}

// In strip coordinates. The original controls remain below the native row.
// Give each verified copy its own slice of the same opaque backdrop so that
// translucent glyph edges are composited once, even over a transparent bar.
struct ZoneTabMenuBarGap {
    let range: ClosedRange<CGFloat>
    let display: CGRect?
    let wallpaper: CGImage?
    let shade: CGRect?

    @MainActor func background(for bounds: CGRect) -> ZoneTabSurface? {
        guard let display else { return nil }
        let dx = -bounds.minX
        let dy = -bounds.minY
        return ZoneTabSurface(surfaceFrame: CGRect(origin: .zero, size: bounds.size), cornerRadius: 4,
            borderOpacity: 0, isStrip: true, wallpaper: wallpaper,
            display: display.offsetBy(dx: dx, dy: dy), wallpaperShade: shade?.offsetBy(dx: dx, dy: dy))
    }
}

@MainActor final class ZoneTabMenuBarScrollOffsets: ObservableObject {
    enum Lane { case own, other }
    @Published var offsets: [Lane: CGFloat] = [:]
}

private struct ZoneTabMenuBarScroll: ViewModifier {
    var shared: ZoneTabMenuBarScrollOffsets?
    var lane: ZoneTabMenuBarScrollOffsets.Lane
    var primary: Bool
    @State private var position = ScrollPosition()
    @State private var currentX: CGFloat = 0
    @State private var scrolling = false

    func body(content: Content) -> some View {
        if let shared {
            content.scrollPosition($position)
                .onScrollPhaseChange { _, phase in scrolling = phase == .interacting || phase == .decelerating }
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    max(0, min(geometry.contentOffset.x, geometry.contentSize.width - geometry.containerSize.width))
                } action: { _, x in
                    currentX = x
                    if (primary || scrolling) && abs(x - (shared.offsets[lane] ?? 0)) > 0.5 {
                        shared.offsets[lane] = x
                    }
                }
                .onReceive(shared.$offsets) { offsets in
                    let x = offsets[lane] ?? 0
                    if !scrolling && abs(x - currentX) > 0.5 { position.scrollTo(x: x) }
                }
        } else {
            content
        }
    }
}

struct ZoneTabMenuGapVisibility: ViewModifier {
    nonisolated static let coordinateSpace = "Zonal tab strip"
    var gap: ZoneTabMenuBarGap?
    var isTab = false
    @State private var bounds: CGRect = .zero

    func body(content: Content) -> some View {
        if let gap {
            let fits = bounds.width > 0 && gap.range.lowerBound <= bounds.minX && bounds.maxX <= gap.range.upperBound
            // Only complete controls draw above the native row. Leave every other pixel transparent.
            content.background { if fits { gap.background(for: bounds) } }
                .background(Color.black.opacity(1.0 / 255)) // Keep the rectangular hit area at rounded corners.
                .onGeometryChange(for: CGRect.self) { proxy in
                    if isTab, let viewport = proxy.bounds(of: .scrollView(axis: .horizontal)),
                       viewport.minX > 0 || viewport.maxX < proxy.size.width { return .zero }
                    return proxy.frame(in: .named(Self.coordinateSpace))
                } action: { bounds = $0 }
                .opacity(fits ? 1 : 0)
                .allowsHitTesting(fits)
                .accessibilityHidden(!fits)
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    @Entry var zoneTabMenuBarGap: ZoneTabMenuBarGap? = nil
}

struct ZoneTabScrollEdges: Equatable {
    var leading = false
    var trailing = false

    init(visible: CGRect = .zero, contentWidth: CGFloat = 0) {
        leading = visible.minX > 0.5
        trailing = visible.maxX < contentWidth - 0.5
    }
}
