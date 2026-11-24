import AppKit
import OSLog
import SwiftUI

struct ZoneTabGroupPolicy {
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

    var orderingItems: [SwitcherItem] { stackItems.isEmpty ? items : stackItems }
    var controlItems: [SystemControlItem] {
        guard let systemControls, systemControls.isEnabled, !systemControls.items.isEmpty else { return [] }
        return systemControls.visibleItems(hasBattery: SystemControlMonitor.hasInternalBattery)
    }

    var backingSurface: CGRect? {
        if part.isInMenuBar { return nil }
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

    func panelFrame() -> CGRect {
        (backingSurface ?? layout.stripFrame).insetBy(dx: -ZoneTabShelfGeometry.effectOutset,
                                                      dy: -ZoneTabShelfGeometry.effectOutset)
    }

    func presentationParts() -> [Self] {
        guard let space = layout.menuBarSpace else { return [self] }
        var tabs = self
        if !space.isNotched {
            tabs.layout.stripFrame = space.tabs
            tabs.layout.tabPadding = (space.tabs.height - ZoneTabLayout.menuBarRowHeight) / 2
            return [tabs]
        }
        let bandBottom = hasFittedWindows && layout.style == .frame ? layout.windowFrame.minY : space.band.maxY
        func alignedStrip(in area: CGRect) -> CGRect {
            let halfRow = ZoneTabLayout.menuBarRowHeight / 2
            // Center on the visible band above the native window, clamped to the notch's safe area.
            let center = min(area.maxY - halfRow, max(area.minY + halfRow, (space.band.minY + bandBottom) / 2))
            let halfHeight = min(16, floor(min(center - area.minY, area.maxY - center)))
            return CGRect(x: area.minX, y: center - halfHeight, width: area.width, height: 2 * halfHeight)
        }
        let controls = showsClock || !controlItems.isEmpty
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
            result.append(controls)
        }
        result.append(tabs)
        return result
    }

}

struct ZoneTabVisibleWindow {
    var key: OutlineWindowKey
    var frame: CGRect
    var level: Int = 0
    var ownerName: String? = nil
}

struct ZoneTabMenuBarOrdering {
    func raisedLevel(on displayFrame: CGRect, visible: [ZoneTabVisibleWindow]) -> Int? {
        let mainMenu = Int(CGWindowLevelForKey(.mainMenuWindow))
        let status = Int(CGWindowLevelForKey(.statusWindow))
        var stripLevel: Int?
        for window in visible {
            let frame = window.frame
            guard frame.width >= displayFrame.width * 0.9,
                  frame.intersection(displayFrame).width >= displayFrame.width * 0.9,
                  frame.height > 0, frame.height < 100,
                  frame.minY <= displayFrame.minY + 2, frame.maxY > displayFrame.minY else { continue }
            if window.level == mainMenu { return nil }
            if window.ownerName == "MenuBarAgent", window.level == status {
                stripLevel = status + 1
            }
        }
        return stripLevel
    }
}

// Keep backings beneath native windows and their shadows.
struct ZoneTabVisibilityPolicy {
    enum PanelOrder: Equatable {
        case raised(Int)
        case below(OutlineWindowKey)
    }

    func panelOrder(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                    target: OutlineWindowKey, dragged: ZoneTabVisibleWindow?,
                    ignoredWindowIDs: Set<UInt32>, menuBarLevel: Int?) -> PanelOrder {
        if let menuBarLevel, dragged?.frame.intersects(snapshot.panelFrame()) != true {
            return .raised(menuBarLevel)
        }
        return .below(backingTarget(for: snapshot, visible: visible, target: target,
                                    dragged: dragged?.key, ignoredWindowIDs: ignoredWindowIDs))
    }

    func members(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow]) -> [ZoneTabVisibleWindow] {
        let keys = Set(snapshot.orderingItems.compactMap { item -> OutlineWindowKey? in
            guard let pid = item.identity.processIdentifier, let id = item.identity.cgWindowID else { return nil }
            return OutlineWindowKey(pid: pid, number: id)
        })
        return visible.filter { keys.contains($0.key) && $0.frame.intersects(snapshot.layout.stripFrame.union(snapshot.layout.windowFrame)) }
    }

    func foremostFittedWindow(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                             excluding key: OutlineWindowKey? = nil) -> ZoneTabVisibleWindow? {
        guard snapshot.hasFittedWindows else { return nil }
        return members(for: snapshot, visible: visible).first { member in
            guard member.key != key else { return false }
            if snapshot.fittedWindowIDs.isEmpty {
                return member.frame.matchesPlacement(to: snapshot.layout.windowFrame)
            }
            return snapshot.fittedWindowIDs.contains(.quartz(processIdentifier: member.key.pid, windowNumber: member.key.number))
        }
    }

    func target(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                draggedWindowID: LiveWindowID? = nil) -> OutlineWindowKey? {
        let members = members(for: snapshot, visible: visible)
        if let key = members.first?.key { return key }
        // Keep the source bar alive when its last member is dragged beyond the zone.
        guard let draggedWindowID,
              let item = snapshot.orderingItems.first(where: { item in
                  guard let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return false }
                  return .quartz(processIdentifier: pid, windowNumber: number) == draggedWindowID
              }), let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return nil }
        let key = OutlineWindowKey(pid: pid, number: number)
        return visible.contains { $0.key == key } ? key : nil
    }

    private func backingMembers(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow]) -> Set<OutlineWindowKey> {
        Set(members(for: snapshot, visible: visible).filter { member in
            snapshot.layout.style != .frame || (snapshot.fittedWindowIDs.isEmpty
                ? member.frame.matchesPlacement(to: snapshot.layout.windowFrame)
                : snapshot.fittedWindowIDs.contains(.quartz(processIdentifier: member.key.pid,
                                                            windowNumber: member.key.number)))
        }.map(\.key))
    }

    func backingIsCorrect(for snapshot: ZoneTabSnapshot, panelID: UInt32,
                          anchor: OutlineWindowKey, visible: [ZoneTabVisibleWindow],
                          ignoredWindowIDs: Set<UInt32>) -> Bool {
        guard let anchorIndex = visible.firstIndex(where: { $0.key == anchor }),
              let panelIndex = visible.firstIndex(where: { $0.key.number == panelID }),
              panelIndex > anchorIndex,
              visible[panelIndex].level == visible[anchorIndex].level else { return false }
        let members = backingMembers(for: snapshot, visible: visible)
        // Raising another fitted member leaves the backing safely below both windows.
        // Keep it there instead of weaving it through their native shadows. An unrelated
        // overlapping window still requires repair so it cannot obscure the active tabs.
        return visible[(anchorIndex + 1)..<panelIndex].allSatisfy {
            ignoredWindowIDs.contains($0.key.number) || members.contains($0.key)
                || !$0.frame.intersects(snapshot.panelFrame())
        }
    }

    func backingTarget(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                       target: OutlineWindowKey, dragged: OutlineWindowKey?,
                       ignoredWindowIDs: Set<UInt32> = []) -> OutlineWindowKey {
        // An opaque tray must never rise above the stationary fitted window, even
        // when a custom-position member or an unrelated dragged window is foremost.
        var anchor = snapshot.layout.style == .frame
            ? foremostFittedWindow(for: snapshot, visible: visible, excluding: dragged)?.key ?? target
            : target
        if let index = visible.firstIndex(where: { $0.key == anchor }) {
            let members = backingMembers(for: snapshot, visible: visible)
            for row in visible.dropFirst(index + 1) {
                if ignoredWindowIDs.contains(row.key.number) || !row.frame.intersects(snapshot.panelFrame()) { continue }
                guard members.contains(row.key), row.level == visible[index].level else { break }
                anchor = row.key
            }
        }
        guard let dragged,
              let anchorIndex = visible.firstIndex(where: { $0.key == anchor }),
              let draggedIndex = visible.firstIndex(where: { $0.key == dragged }) else { return anchor }
        return anchorIndex > draggedIndex ? anchor : dragged
    }
}

struct ZoneTabContinuityPolicy {
    // Bridge a missed native sample, without keeping stale backings indefinitely.
    var graceInterval: TimeInterval = 0.5

    func canRetain(previous: ZoneTabSnapshot, current: ZoneTabSnapshot, target: OutlineWindowKey,
                   visible: [ZoneTabVisibleWindow], lastConfirmedAt: TimeInterval, now: TimeInterval) -> Bool {
        guard now >= lastConfirmedAt, now - lastConfirmedAt <= graceInterval,
              previous.zoneID == current.zoneID, previous.edge == current.edge,
              previous.layout == current.layout, previous.hasFittedWindows == current.hasFittedWindows,
              previous.fittedWindowIDs == current.fittedWindowIDs,
              Set(previous.orderingItems.map(\.assignmentID)) == Set(current.orderingItems.map(\.assignmentID)),
              previous.orderingItems.allSatisfy({ item in
                  current.orderingItems.contains { $0.assignmentID == item.assignmentID
                      && $0.identity.processIdentifier == item.identity.processIdentifier
                      && $0.identity.cgWindowID == item.identity.cgWindowID }
              }) else { return false }
        let footprint = current.hasFittedWindows ? current.panelFrame() : current.layout.stripFrame
        // Fresh movement or an intersecting native surface makes the old backing unsafe.
        return !visible.contains { $0.key == target || $0.frame.intersects(footprint) }
    }
}

@MainActor
final class ZoneTabController: NSObject {
    private static let logger = Logger(subsystem: "com.sebmarste.zonal", category: "Tabs")
    private(set) var visibilityState = "not-evaluated"
    private var visibilityTransitions: [String] = []
    private struct Presentation {
        var panel: NSPanel
        var host: ZoneTabHostingView
        var snapshot: ZoneTabSnapshot
        var target: OutlineWindowKey
        var cornerRadius: CGFloat
        var lastConfirmedAt: TimeInterval
    }
    private struct PresentationKey: Hashable {
        var zone: ZoneID
        var part: ZoneTabSnapshot.Part
    }
    private let snapshots: () -> [ZoneTabSnapshot]
    private let focus: (UUID) -> Void
    private let performAction: (UUID, ZoneTabAction) -> Void
    private let configureMenu: (UUID, NSMenu) -> Void
    private let prepareDrag: (UUID) -> ZoneTabDragPlan?
    private let radiusQuery: (UInt32) -> CGFloat?
    private let isSuspended: () -> Bool
    private let visibleWindowQuery: () -> [ZoneTabVisibleWindow]?
    private let uptime: () -> TimeInterval
    private let displaySnapshotQuery: () -> DisplaySnapshot
    private var displaySnapshot: DisplaySnapshot?
    private var spaceObserver: NSObjectProtocol?
    private var cornerRadii: [OutlineWindowKey: CGFloat] = [:]
    // Read target levels without subscribing to another global notification stream.
    private let windowServer = OutlineWindowServer()
    private var presentations: [PresentationKey: Presentation] = [:]
    private(set) var refreshCount: UInt64 = 0
    private(set) var contentUpdateCount: UInt64 = 0
    private(set) var layoutCount: UInt64 = 0
    private var radiusReadAt: [OutlineWindowKey: TimeInterval] = [:]
    private var timer: Timer?
    private var menuBarTimer: Timer?
    private var menuBarSampleAt: TimeInterval = 0
    private var displayLink: CADisplayLink?
    private var draggedWindowID: LiveWindowID?

    init(snapshots: @escaping () -> [ZoneTabSnapshot], focus: @escaping (UUID) -> Void,
         performAction: @escaping (UUID, ZoneTabAction) -> Void = { _, _ in },
         configureMenu: @escaping (UUID, NSMenu) -> Void = { _, _ in },
         prepareDrag: @escaping (UUID) -> ZoneTabDragPlan? = { _ in nil },
         radiusQuery: ((UInt32) -> CGFloat?)? = nil,
         isSuspended: @escaping () -> Bool = { false },
         visibleWindowQuery: @escaping () -> [ZoneTabVisibleWindow]? = {
             guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
             return ZoneTabController.visibleWindows(rows)
         }, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         displaySnapshotQuery: @escaping () -> DisplaySnapshot = { MacDisplaySnapshotProvider().currentSnapshot() }) {
        self.snapshots = snapshots
        self.focus = focus
        self.performAction = performAction
        self.configureMenu = configureMenu
        self.prepareDrag = prepareDrag
        self.isSuspended = isSuspended
        self.visibleWindowQuery = visibleWindowQuery
        self.uptime = uptime
        self.displaySnapshotQuery = displaySnapshotQuery
        let reader = WindowCornerRadiusReader()
        self.radiusQuery = radiusQuery ?? { reader.radius(for: $0) }
        super.init()
    }

    func openContextMenu(assignmentID: UUID) -> Bool {
        openTabMenu { $0.assignmentID == assignmentID }
    }

    func openFocusedContextMenu() -> Bool {
        openTabMenu { $0.isActiveTab }
    }

    private func openTabMenu(matching filter: (ZoneTabNativeButton) -> Bool) -> Bool {
        func buttons(_ view: NSView) -> [ZoneTabNativeButton] {
            if let button = view as? ZoneTabNativeButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        refresh()
        let matches = presentations.values.filter { $0.panel.isVisible }.flatMap { buttons($0.host) }.filter(filter)
        guard matches.count == 1, let button = matches.first, let anchor = button.contextMenuAnchor() else { return false }
        button.showContextMenu(at: anchor)
        return true
    }

    private let dragOverlay = HotZoneOverlayController()
    private var pendingDragPreview: DispatchWorkItem?
    lazy var interaction = ZoneTabInteractionController(focus: focus, performAction: performAction,
        prepareDrag: prepareDrag, preview: { [weak self] plan, point in self?.updateDragPreview(plan, point: point) })

    private func updateDragPreview(_ plan: ZoneTabDragPlan?, point: CGPoint?) {
        pendingDragPreview?.cancel()
        pendingDragPreview = nil
        guard let plan, let point else { dragOverlay.hide(); return }
        // Coalesce rendering outside the mouse event tap so SwiftUI cannot stall input delivery.
        let update = DispatchWorkItem { [weak self] in
            guard let self, self.interaction.isActive, let main = NSScreen.screens.first,
                  let first = plan.displays.displays.first else { return }
            let bounds = plan.displays.displays.dropFirst().reduce(first.frame) { $0.union($1.frame) }
            self.dragOverlay.show(targets: plan.overlayTargets(at: point), coordinateDisplayFrame: bounds,
                windowFrame: WindowOutlineCoordinatePolicy().appKitFrame(for: bounds, mainScreenFrame: main.frame))
        }
        pendingDragPreview = update
        DispatchQueue.main.async(execute: update)
    }

    private func beginPress(_ id: UUID, event: NSEvent, sizeAction: ZoneTabAction?) {
        guard !isSuspended(), let main = NSScreen.screens.first else { return }
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        interaction.press(id: id, point: CGPoint(x: point.x, y: main.frame.maxY - point.y),
                          timestamp: event.timestamp, clickCount: event.clickCount, sizeAction: sizeAction)
    }

    var panels: [NSPanel] { presentations.values.map(\.panel) }

    func start() {
        guard timer == nil else { return }
        configureDisplayLink()
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide(reason: "space-change") }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard self != nil else { timer.invalidate(); return }
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer?.tolerance = 0.2
        refresh()
    }

    func stop(reason: String = "stopped") {
        timer?.invalidate()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        displaySnapshot = nil
        hide(reason: reason)
        cornerRadii.removeAll()
        radiusReadAt.removeAll()
    }

    func windowDragChanged(_ id: LiveWindowID?) { draggedWindowID = id; refresh() }

    // Coalesce geometry notifications; focus and mouse-down still refresh immediately.
    func requestRefresh() {
        guard let displayLink else { refresh(); return }
        displayLink.isPaused = false
    }

    private func configureDisplayLink() {
        displayLink?.invalidate()
        displayLink = NSScreen.main?.displayLink(target: self, selector: #selector(displayFrame(_:)))
        displayLink?.isPaused = true
        displayLink?.add(to: .main, forMode: .common)
    }

    @objc private func displayFrame(_ sender: CADisplayLink) {
        displayLink?.isPaused = true
        refresh()
    }

    func hide(reason: String = "hidden") {
        interaction.cancel()
        displayLink?.isPaused = true
        for presentation in presentations.values { presentation.panel.orderOut(nil) }
        presentations.removeAll()
        updateMenuBarTimer()
        recordVisibility(reason: reason)
    }

    func detailedDiagnosticLines() -> [String] {
        ["Tab work: refreshes=\(refreshCount) contentUpdates=\(contentUpdateCount) layouts=\(layoutCount) panels=\(presentations.count) hostLayouts=\(presentations.values.reduce(0) { $0 + $1.host.layoutPassCount }) fallbackInterval=1",
         "Tab visibility: \(visibilityState)"] + visibilityTransitions.map { "tab.visibility \($0)" }
    }

    private func recordVisibility(reason: String, models: Int = 0, sampledWindows: Int = -1) {
        let state = "reason=\(reason) models=\(models) panels=\(presentations.count) shown=\(presentations.values.filter { $0.panel.isVisible }.count) sampledWindows=\(sampledWindows)"
        guard state != visibilityState else { return }
        visibilityState = state
        visibilityTransitions.append("uptime=\(Int(uptime())) \(state)")
        if visibilityTransitions.count > 12 { visibilityTransitions.removeFirst() }
        Self.logger.info("Tab visibility: \(state, privacy: .public)")
    }

    func refresh() {
        refreshCount &+= 1
        defer {
            // Follow native stacking at display cadence while a window is dragged.
            if !isSuspended(), !presentations.isEmpty,
               draggedWindowID != nil {
                displayLink?.isPaused = false
            }
        }
        if isSuspended() {
            interaction.cancel()
            // Keep the host and its geometry, but never show tabs over the lock screen.
            for presentation in presentations.values { presentation.panel.orderOut(nil) }
            updateMenuBarTimer()
            recordVisibility(reason: "session-suspended")
            return
        }
        guard let mainScreen = NSScreen.screens.first else { hide(reason: "no-screen"); return }
        let topology = displaySnapshotQuery()
        if let displaySnapshot, displaySnapshot != topology {
            hide(reason: "display-change")
            if timer != nil { configureDisplayLink() }
        }
        displaySnapshot = topology
        let models = snapshots().flatMap { $0.presentationParts() }
        guard !models.isEmpty else { hide(reason: "no-models"); return }
        let now = uptime()
        menuBarSampleAt = now
        let sample = visibleWindowQuery()
        let visible = sample ?? []
        let dragged = draggedWindow(in: visible)
        let menuBarLevels = menuBarLevels(for: models, visible: visible)
        let visibleKeys = Set(visible.map(\.key) + models.flatMap { $0.orderingItems.compactMap { item in
            guard let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return nil }
            return OutlineWindowKey(pid: pid, number: number)
        } })
        cornerRadii = cornerRadii.filter { visibleKeys.contains($0.key) }
        radiusReadAt = radiusReadAt.filter { visibleKeys.contains($0.key) }
        let ignored = ignoredPanelIDs
        var retained = Set<PresentationKey>()
        var reorderedBackings = Set<ZoneID>()
        for model in models {
            guard model.layout.stripFrame.width >= 8, model.layout.stripFrame.height >= 8 else { continue }
            let key = PresentationKey(zone: model.zoneID, part: model.part)
            let previous = presentations[key]
            guard let target = ZoneTabVisibilityPolicy().target(for: model, visible: visible, draggedWindowID: draggedWindowID) else {
                if let previous, ZoneTabContinuityPolicy().canRetain(previous: previous.snapshot, current: model,
                    target: previous.target, visible: visible.filter { !ignored.contains($0.key.number) }, lastConfirmedAt: previous.lastConfirmedAt, now: now) {
                    retained.insert(key)
                }
                continue
            }
            retained.insert(key)
            let seam = ZoneTabVisibilityPolicy().foremostFittedWindow(for: model, visible: visible, excluding: dragged?.key)
                ?? visible.first { $0.key == target }
            let seamKey = seam?.key ?? target
            let radius = cornerRadius(for: seamKey, fallback: previous?.cornerRadius ?? 16)
            let footprint = model.panelFrame()
            let frame = WindowOutlineCoordinatePolicy().appKitFrame(for: footprint, mainScreenFrame: mainScreen.frame)
            let panel = previous?.panel ?? Self.makePanel()
            panel.ignoresMouseEvents = model.part == .backing
            let view = ZoneTabStripView(snapshot: model, focus: focus, cornerRadius: radius, performAction: performAction, configureMenu: configureMenu,
                beginPress: { [weak self] id, event, action in self?.beginPress(id, event: event, sizeAction: action) })
            let host = previous?.host ?? ZoneTabHostingView(rootView: view)
            let contentChanged = previous?.snapshot != model || previous?.cornerRadius != radius
            if previous == nil {
                host.sizingOptions = []
                host.wantsLayer = true
                host.layer?.backgroundColor = NSColor.clear.cgColor
            } else if contentChanged {
                host.rootView = view
            }
            if contentChanged { contentUpdateCount &+= 1 }
            let frameChanged = panel.frame != frame
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if panel.contentView !== host { panel.contentView = host }
            if frameChanged { panel.setFrame(frame, display: true, animate: false) }
            if frameChanged || contentChanged {
                host.layoutSubtreeIfNeeded()
                layoutCount &+= 1
            }
            let didOrder = orderPanel(panel, for: model, target: target, dragged: dragged, visible: visible,
                ignored: ignored, menuBarLevels: menuBarLevels, backingReordered: reorderedBackings.contains(model.zoneID))
            if didOrder, model.part == .backing {
                reorderedBackings.insert(model.zoneID)
            }
            CATransaction.commit()
            presentations[key] = Presentation(panel: panel, host: host, snapshot: model, target: target, cornerRadius: radius, lastConfirmedAt: now)
        }
        for id in Array(presentations.keys) where !retained.contains(id) {
            presentations.removeValue(forKey: id)?.panel.orderOut(nil)
        }
        updateMenuBarTimer()
        recordVisibility(reason: presentations.values.contains { $0.panel.isVisible } ? "presented" : "no-visible-target",
                         models: models.count, sampledWindows: sample?.count ?? -1)
    }

    private static func appearsAbove(_ backing: NSPanel?, panel: NSPanel, in visible: [ZoneTabVisibleWindow]) -> Bool {
        guard let backing, let backingIndex = visible.firstIndex(where: { Int($0.key.number) == backing.windowNumber }),
              let stripIndex = visible.firstIndex(where: { Int($0.key.number) == panel.windowNumber }) else { return false }
        return backingIndex < stripIndex
    }

    private var ignoredPanelIDs: Set<UInt32> {
        Set(NSApp.windows.filter { $0 is ZoneTabPanel || $0 is ActiveWindowOutlinePanel }
            .compactMap { UInt32(exactly: $0.windowNumber) })
    }

    private func draggedWindow(in visible: [ZoneTabVisibleWindow]) -> ZoneTabVisibleWindow? {
        guard let draggedWindowID else { return nil }
        return visible.first { .quartz(processIdentifier: $0.key.pid, windowNumber: $0.key.number) == draggedWindowID }
    }

    private func menuBarLevels(for snapshots: [ZoneTabSnapshot], visible: [ZoneTabVisibleWindow]) -> [CGRect: Int] {
        let displays = Set(snapshots.compactMap { snapshot -> CGRect? in
            guard snapshot.part.isInMenuBar, let space = snapshot.layout.menuBarSpace, space.isNotched else { return nil }
            return space.displayFrame
        })
        return Dictionary(uniqueKeysWithValues: displays.compactMap { display in
            ZoneTabMenuBarOrdering().raisedLevel(on: display, visible: visible).map { (display, $0) }
        })
    }

    @discardableResult
    private func orderPanel(_ panel: NSPanel, for snapshot: ZoneTabSnapshot, target: OutlineWindowKey,
                            dragged: ZoneTabVisibleWindow?, visible: [ZoneTabVisibleWindow], ignored: Set<UInt32>,
                            menuBarLevels: [CGRect: Int], backingReordered: Bool = false) -> Bool {
        let level = snapshot.part.isInMenuBar
            ? snapshot.layout.menuBarSpace.flatMap { menuBarLevels[$0.displayFrame] } : nil
        let policy = ZoneTabVisibilityPolicy()
        switch policy.panelOrder(for: snapshot, visible: visible, target: target, dragged: dragged,
                                 ignoredWindowIDs: ignored, menuBarLevel: level) {
        case .raised(let level):
            guard panel.level.rawValue != level || !panel.isVisible else { return false }
            panel.level = NSWindow.Level(rawValue: level)
            panel.orderFrontRegardless()
        case .below(let anchor):
            let backing = presentations[PresentationKey(zone: snapshot.zoneID, part: .backing)]?.panel
            let needsToClearBacking = snapshot.part.isInMenuBar
                && (backingReordered || Self.appearsAbove(backing, panel: panel, in: visible))
            guard needsToClearBacking || !panel.isVisible || !policy.backingIsCorrect(for: snapshot,
                panelID: UInt32(panel.windowNumber), anchor: anchor, visible: visible, ignoredWindowIDs: ignored)
            else { return false }
            // Same-level ordering lets native windows and shadows cover the entire backing.
            if !windowServer.order(panel: panel, relativeTo: anchor.number, ordering: .below) {
                panel.level = windowServer.level(for: anchor.number) ?? .normal
                panel.order(.below, relativeTo: Int(anchor.number))
            }
        }
        return true
    }

    private func updateMenuBarTimer() {
        let needed = !isSuspended() && presentations.values.contains {
            $0.snapshot.part.isInMenuBar && $0.snapshot.layout.menuBarSpace?.isNotched == true
        }
        if needed && timer != nil && menuBarTimer == nil {
            let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.refreshMenuBarLevels() }
            }
            RunLoop.main.add(timer, forMode: .common)
            menuBarTimer = timer
        } else if !needed {
            menuBarTimer?.invalidate()
            menuBarTimer = nil
        }
    }

    private func refreshMenuBarLevels() {
        guard !isSuspended(), let main = NSScreen.screens.first else { return }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: main.frame.maxY - mouse.y)
        let strips = presentations.values.filter {
            $0.panel.isVisible && $0.snapshot.part.isInMenuBar && $0.snapshot.layout.menuBarSpace?.isNotched == true
        }
        let nearTop = strips.contains {
            guard let display = $0.snapshot.layout.menuBarSpace?.displayFrame else { return false }
            return display.contains(point) && point.y - display.minY < 48
        }
        let now = uptime()
        guard !strips.isEmpty, now - menuBarSampleAt >= (nearTop ? 0.035 : 0.35) else { return }
        menuBarSampleAt = now
        guard let visible = visibleWindowQuery() else { return }
        let dragged = draggedWindow(in: visible)
        let ignored = ignoredPanelIDs
        let levels = menuBarLevels(for: strips.map(\.snapshot), visible: visible)
        let policy = ZoneTabVisibilityPolicy()
        for strip in strips {
            let target = policy.target(for: strip.snapshot, visible: visible, draggedWindowID: draggedWindowID) ?? strip.target
            orderPanel(strip.panel, for: strip.snapshot, target: target, dragged: dragged, visible: visible,
                       ignored: ignored, menuBarLevels: levels)
        }
    }

    func cornerRadius(for key: OutlineWindowKey, fallback: CGFloat = 16) -> CGFloat {
        let now = uptime()
        if let readAt = radiusReadAt[key], (0..<1).contains(now - readAt), let radius = cornerRadii[key] {
            return radius
        }
        radiusReadAt[key] = now
        // Zero is transient while Window Server rebuilds a rounded window's shape.
        if let radius = radiusQuery(key.number), radius.isFinite, radius > 0, radius <= 128 {
            cornerRadii[key] = radius
        }
        return cornerRadii[key] ?? fallback
    }

    static func visibleWindows(_ rows: [[String: Any]]) -> [ZoneTabVisibleWindow] {
        rows.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? UInt32,
                  let pid = row[kCGWindowOwnerPID as String] as? Int32,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return ZoneTabVisibleWindow(key: OutlineWindowKey(pid: pid, number: id), frame: frame,
                                        level: row[kCGWindowLayer as String] as? Int ?? 0,
                                        ownerName: row[kCGWindowOwnerName as String] as? String)
        }
    }

    static func makePanel() -> NSPanel {
        let panel = ZoneTabPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        return panel
    }
}

final class ZoneTabHostingView: NSHostingView<ZoneTabStripView> {
    private(set) var layoutPassCount = 0
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var ancestor: NSView? = hit
        while let view = ancestor {
            if view is ZoneTabNativeButton || view is SystemControlNativeButton || view is ZoneTabClockField { return hit }
            if view === self { break }
            ancestor = view.superview
        }
        func inputSurface(in view: NSView) -> ZoneTabInputView? {
            if let input = view as? ZoneTabInputView { return input }
            for child in view.subviews {
                if let input = inputSurface(in: child) { return input }
            }
            return nil
        }
        // SwiftUI containers otherwise allow ordering before sendEvent can suppress it.
        guard let input = inputSurface(in: self), input.bounds.contains(input.convert(point, from: superview)) else { return hit }
        input.scrollTarget = hit === input ? nil : hit
        return input
    }

    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func layout() {
        layoutPassCount += 1
        super.layout()
    }
}

final class ZoneTabPanel: NSPanel {
    var makeBackgroundMenu: () -> NSMenu = {
        StatusItemController.shared.makeExtendedMenu(snapshot: AppContainer.shared.currentStatusMenuSnapshot())
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // The visible surface is already inside its zone; allow its transparent shadow margin across screen edges.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown { NSApp.preventWindowOrdering() }
        if event.type == .rightMouseDown,
           let menu = backgroundMenu(at: event.locationInWindow) {
            let point = convertPoint(toScreen: event.locationInWindow)
            ZoneTabMenuPresentation.popUp(menu, at: point)
            return
        }
        super.sendEvent(event)
    }

    func backgroundMenu(at point: NSPoint) -> NSMenu? {
        guard let host = contentView as? NSHostingView<ZoneTabStripView> else { return nil }
        let snapshot = host.rootView.snapshot
        guard snapshot.part != .backing else { return nil }
        let footprint = snapshot.panelFrame()
        let strip = snapshot.layout.stripFrame.offsetBy(dx: -footprint.minX, dy: -footprint.minY)
        let localPoint = host.convert(point, from: nil)
        guard strip.contains(localPoint) else { return nil }
        // Child controls own their menus. Empty scroll-view space and zone icons use the shared menu.
        var hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        while let view = hit {
            if view is ZoneTabNativeButton || view is SystemControlNativeButton || view is ZoneTabClockField { return nil }
            if view === host { break }
            hit = view.superview
        }
        return makeBackgroundMenu()
    }
}

enum ZoneTabMenuPresentation {
    static func popUp(_ menu: NSMenu, at screenPoint: CGPoint) {
        NSApp.preventWindowOrdering()
        // A view-relative popup lets AppKit raise its full backing panel along with the menu.
        menu.popUp(positioning: nil, at: screenPoint, in: nil)
    }
}

private struct ZoneTabInputSurface: NSViewRepresentable {
    var blendsWithSharedBacking: Bool

    func makeNSView(context: Context) -> ZoneTabInputView {
        let view = ZoneTabInputView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: ZoneTabInputView, context: Context) {
        // Keep a native hit region without visibly splitting the notch backing again.
        let opacity = blendsWithSharedBacking ? 0.02 : 0.08
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(opacity).cgColor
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
    @State private var notchScrollEdges = ZoneTabScrollEdges()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var usesNotchLayout: Bool {
        snapshot.part.isInMenuBar && snapshot.layout.menuBarSpace?.isNotched == true
    }

    var body: some View {
        let panel = snapshot.panelFrame()
        let strip = snapshot.layout.stripFrame.offsetBy(dx: -panel.minX, dy: -panel.minY)
        ZStack(alignment: .topLeading) {
            if let surface = snapshot.backingSurface {
                let framesWindow = snapshot.layout.style == .frame && snapshot.hasFittedWindows
                ZoneTabSurface(surfaceFrame: surface.offsetBy(dx: -panel.minX, dy: -panel.minY),
                    cornerRadius: framesWindow ? cornerRadius + snapshot.layout.borderWidth : 10,
                    borderOpacity: framesWindow ? 0.65 : 0.7)
            }
            if snapshot.part != .backing {
                ZoneTabInputSurface(blendsWithSharedBacking: usesNotchLayout)
                    .frame(width: strip.width, height: strip.height)
                    .offset(x: strip.minX, y: strip.minY)
                tabContent
                    .clipped()
                    .offset(x: strip.minX, y: strip.minY)
            }
        }
        .frame(width: panel.width, height: panel.height, alignment: .topLeading)
    }

    @ViewBuilder private var tabContent: some View {
        if snapshot.showsClock {
            TimelineView(.everyMinute) { context in tabContent(at: context.date) }
        } else {
            tabContent(at: nil)
        }
    }

    private func tabContent(at date: Date?) -> some View {
        GeometryReader { geometry in
            let controls = snapshot.controlItems
            let controlsOnly = snapshot.part == .menuBarControls
            let width = geometry.size.width
            let fullClockWidth = date.map { clockWidth(for: $0, compact: false) } ?? 0
            let clockReserve: CGFloat = controls.isEmpty ? 6 : (controlsOnly ? 12 : 84) + SystemControlLayout.overflowWidth
            let compactClock = !snapshot.edge.isVertical && width < fullClockWidth + clockReserve
            let labelWidth = compactClock ? date.map { clockWidth(for: $0, compact: true) } ?? 0 : fullClockWidth
            let showClock = snapshot.edge.isVertical || width >= labelWidth + clockReserve
            let reserve: CGFloat = controlsOnly ? (date != nil && showClock ? 12 : 6) : 84
            let controlsWidth = max(SystemControlLayout.overflowWidth, min(200, width - (showClock ? labelWidth : 0) - reserve))
            Group {
                if snapshot.edge.isVertical {
                    VStack(spacing: 4) {
                        if let date { clock(at: date, compact: false).frame(maxWidth: .infinity, alignment: .trailing) }
                        if !controls.isEmpty {
                            SystemControlStrip(items: controls, availableWidth: 28, vertical: true)
                        }
                        tabsArea
                    }
                } else {
                    HStack(spacing: 6) {
                        if controlsOnly { Spacer(minLength: 0) } else { tabsArea }
                        if !controls.isEmpty {
                            SystemControlStrip(items: controls, availableWidth: controlsWidth, vertical: false)
                                .layoutPriority(1)
                        }
                        if let date, showClock { clock(at: date, compact: compactClock) }
                    }
                    .frame(height: usesNotchLayout ? 24 : nil)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .padding(.vertical, snapshot.layout.tabPadding)
        .padding(.horizontal, usesNotchLayout ? 10 : snapshot.layout.tabPadding)
        .frame(width: snapshot.layout.stripFrame.width, height: snapshot.layout.stripFrame.height,
               alignment: snapshot.edge.isVertical ? .bottom : .trailing)
    }

    private func clockWidth(for date: Date, compact: Bool) -> CGFloat {
        return (ZoneTabClockLabel.text(for: date, compact: compact) as NSString)
            .size(withAttributes: [.font: SystemControlImages.font]).width + 6
    }

    private func clock(at date: Date, compact: Bool) -> some View {
        ZoneTabClockLabel(date: date, stacked: snapshot.edge.isVertical, compact: compact)
            .fixedSize()
            .padding(.horizontal, 3)
            .frame(height: snapshot.edge.isVertical ? 36 : 24)
            .help(date.formatted(date: .complete, time: .omitted))
            .layoutPriority(1)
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
                    if !snapshot.items.isEmpty {
                        ownSection
                        Divider().frame(width: 1, height: 16)
                    }
                    otherTabs.frame(width: otherExtent(available: available))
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
                            Divider().frame(width: 1, height: 16)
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
        let ownReserve = snapshot.items.isEmpty ? 0 : min(tabExtent, max(0, (available - 9) / 2)) + 9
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
            .accessibilityHidden(false)
            .accessibilityLabel("\(item.zoneName) zone")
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
        }
    }

}

struct ZoneTabScrollEdges: Equatable {
    var leading = false
    var trailing = false

    init(visible: CGRect = .zero, contentWidth: CGFloat = 0) {
        leading = visible.minX > 0.5
        trailing = visible.maxX < contentWidth - 0.5
    }
}

// Absorb clock clicks without asking the non-activating panel for keyboard focus.
final class ZoneTabClockField: NSTextField {
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func rightMouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func otherMouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}

struct ZoneTabClockLabel: NSViewRepresentable {
    var date: Date
    var stacked = false
    var compact = false

    static func text(for date: Date, stacked: Bool = false, compact: Bool = false,
                     locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEE MMM d")
        let day = formatter.string(from: date)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return compact ? formatter.string(from: date) : day + (stacked ? "\n" : "  ") + formatter.string(from: date)
    }

    func makeNSView(context: Context) -> NSTextField {
        let label = ZoneTabClockField(labelWithString: "")
        label.font = SystemControlImages.font
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setAccessibilityIdentifier("main-stack-clock")
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        label.maximumNumberOfLines = stacked ? 2 : 1
        label.usesSingleLineMode = !stacked
        label.stringValue = Self.text(for: date, stacked: stacked, compact: compact)
        label.setAccessibilityLabel("Date and time")
        label.setAccessibilityValue(label.stringValue)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

private struct ZoneTabButton: NSViewRepresentable {
    static var labelFont: NSFont { .systemFont(ofSize: 13, weight: .medium) }

    static func windowTitle(for item: SwitcherItem) -> String {
        item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.appName
    }

    var item: SwitcherItem
    var showZoneName: Bool
    var showsNames: Bool
    var focus: (UUID) -> Void

    var destinations: [Zone]
    var sizeAction: ZoneTabAction?
    var performAction: (UUID, ZoneTabAction) -> Void
    var configureMenu: (UUID, NSMenu) -> Void
    var beginPress: ((UUID, NSEvent, ZoneTabAction?) -> Void)?
    var usesNotchLayout: Bool

    func makeNSView(context: Context) -> ZoneTabNativeButton {
        let button = ZoneTabNativeButton()
        button.cell = ZoneTabButtonCell()
        button.isBordered = false
        button.contentTintColor = .labelColor
        button.wantsLayer = true
        button.layer?.masksToBounds = true
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        button.font = Self.labelFont
        button.imagePosition = .imageLeft
        button.imageScaling = .scaleNone
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ZoneTabNativeButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 146, height: proposal.height ?? 24)
    }

    func updateNSView(_ button: ZoneTabNativeButton, context: Context) {
        (button.cell as? ZoneTabButtonCell)?.usesNotchLayout = usesNotchLayout
        button.isActiveTab = item.isFocused
        button.assignmentID = item.assignmentID
        button.focus = focus
        button.zoneID = item.zoneID
        button.destinations = destinations
        button.performAction = performAction
        button.configureMenu = configureMenu
        button.sizeAction = sizeAction
        button.beginPress = beginPress
        let title = Self.windowTitle(for: item)
        let label = showZoneName ? "\(item.zoneName) · \(title)" : title
        let displayedLabel = showsNames ? label : ""
        if button.title != displayedLabel { button.title = displayedLabel }
        button.imagePosition = showsNames ? .imageLeft : .imageOnly
        button.alignment = showsNames ? .left : .center
        if button.sourceIcon !== item.icon || button.image == nil {
            button.sourceIcon = item.icon
            let icon = (item.icon?.copy() as? NSImage) ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
            button.image = icon.map { source in
                // Match the switcher's full-height icon crop, cached until the source changes.
                NSImage(size: CGSize(width: 24, height: 24), flipped: false) { bounds in
                    source.draw(in: bounds.insetBy(dx: -bounds.width * 0.09, dy: -bounds.height * 0.09))
                    return true
                }
            }
        }
        button.toolTip = "\(item.zoneName) · \(item.appName) — \(title)"
        button.setAccessibilityLabel("\(item.zoneName), \(item.appName), \(title)")
        button.setAccessibilityValue(item.isActive ? "Selected" : "")
    }
}

// NSButtonCell adds its own image inset; tab icons should touch the item edge.
final class ZoneTabButtonCell: NSButtonCell {
    var usesNotchLayout = false

    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let adjustment: CGFloat = usesNotchLayout ? (controlView.isFlipped ? -0.75 : 0.75) : 0
        let textFrame = CGRect(x: controlView.bounds.minX + 30, y: frame.minY + adjustment,
                               width: max(0, controlView.bounds.width - 36), height: frame.height)
        return super.drawTitle(title, withFrame: textFrame, in: controlView)
    }


    override func drawImage(_ image: NSImage, withFrame frame: NSRect, in controlView: NSView) {
        image.draw(in: CGRect(x: controlView.bounds.minX, y: controlView.bounds.midY - 12, width: 24, height: 24),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// Commit the exact target at mouse-down; an MRU redraw during mouse-up cannot select its neighbor.
final class ZoneTabNativeButton: NSButton {
    var isActiveTab = false
    var sourceIcon: NSImage?
    var assignmentID: UUID?
    var focus: ((UUID) -> Void)?
    var zoneID: ZoneID?
    var destinations: [Zone] = []
    var sizeAction: ZoneTabAction?
    var performAction: ((UUID, ZoneTabAction) -> Void)?
    var configureMenu: ((UUID, NSMenu) -> Void)?
    var beginPress: ((UUID, NSEvent, ZoneTabAction?) -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        if let assignmentID {
            if let beginPress { beginPress(assignmentID, event, sizeAction) }
            else if event.clickCount == 2, let sizeAction { performAction?(assignmentID, sizeAction) }
            else { focus?(assignmentID) }
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        guard let window else { return }
        showContextMenu(at: window.convertPoint(toScreen: event.locationInWindow), inputUptime: event.timestamp)
    }

    func contextMenuAnchor() -> CGPoint? {
        guard let window else { return nil }
        if !visibleRect.isEmpty {
            return window.convertPoint(toScreen: convert(CGPoint(x: visibleRect.midX, y: visibleRect.midY), to: nil))
        }
        guard let viewport = enclosingScrollView?.contentView, !viewport.visibleRect.isEmpty else { return nil }
        let point = CGPoint(x: viewport.visibleRect.midX, y: viewport.visibleRect.midY)
        return window.convertPoint(toScreen: viewport.convert(point, to: nil))
    }

    func showContextMenu(at point: CGPoint, inputUptime: Double? = nil) {
        let start = inputUptime ?? ProcessInfo.processInfo.systemUptime
        guard let menu = makeContextMenu() else { return }
        if let session = menu.delegate as? TabContextMenuSession {
            session.openingUptime = start
            session.record(.menuConstruction, since: start)
            let visibleFrame = window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            session.prepare { session.present(at: point, visibleFrame: visibleFrame) }
        } else { menu.popUp(positioning: nil, at: point, in: nil) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { makeContextMenu() }
    private func makeContextMenu() -> NSMenu? {
        guard let assignmentID else { return nil }
        let menu = NSMenu()
        for zone in destinations where zone.id != zoneID {
            let performAction = self.performAction
            let item = ZoneTabMenuItem(title: "Move to \(ZoneNameResolver().name(for: zone.id, in: destinations))") {
                performAction?(assignmentID, .move(zone.id))
            }
            let renderer = ImageRenderer(content: ZoneIconView(frame: zone.frame, fill: .primary)
                .frame(width: 20, height: 14))
            renderer.scale = 2
            item.image = renderer.nsImage
            item.image?.isTemplate = true
            menu.addItem(item)
        }
        if let sizeAction {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let performAction = self.performAction
            let fit = sizeAction == .fit
            let item = ZoneTabMenuItem(title: fit ? ZoneTabAction.fit.title : ZoneTabAction.restoreCustom.title) {
                performAction?(assignmentID, sizeAction)
            }
            item.image = NSImage(systemSymbolName: fit ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                                 accessibilityDescription: nil)
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let performAction = self.performAction
        let close = ZoneTabMenuItem(title: ZoneTabAction.close.title) { performAction?(assignmentID, .close) }
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        menu.addItem(close)
        configureMenu?(assignmentID, menu)
        return menu
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let assignmentID, let focus else { return false }
        focus(assignmentID)
        return true
    }
}

// Keep the selected window and action alive even if the tab redraws while the menu is open.
final class ZoneTabMenuItem: NSMenuItem {
    var displayedShortcut = ""
    private let actionHandler: () -> Void

    init(title: String, actionHandler: @escaping () -> Void) {
        self.actionHandler = actionHandler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc func invoke() { actionHandler() }
}

// Preserve the original mouse-down target through MRU redraws and AppKit's second click.
@MainActor
final class ZoneTabInteractionController {
    private struct Press {
        var id: UUID
        var point: CGPoint
        var timestamp: TimeInterval
        var sizeAction: ZoneTabAction?
        var dragged = false
        var plan: ZoneTabDragPlan?
    }
    private let focus: (UUID) -> Void
    private let performAction: (UUID, ZoneTabAction) -> Void
    private let prepareDrag: (UUID) -> ZoneTabDragPlan?
    private let preview: (ZoneTabDragPlan?, CGPoint?) -> Void
    private var pressed: Press?
    private var lastClick: Press?
    var isActive: Bool { pressed != nil }

    init(focus: @escaping (UUID) -> Void, performAction: @escaping (UUID, ZoneTabAction) -> Void,
         prepareDrag: @escaping (UUID) -> ZoneTabDragPlan?,
         preview: @escaping (ZoneTabDragPlan?, CGPoint?) -> Void) {
        self.focus = focus; self.performAction = performAction
        self.prepareDrag = prepareDrag; self.preview = preview
    }

    func press(id: UUID, point: CGPoint, timestamp: TimeInterval, clickCount: Int, sizeAction: ZoneTabAction?) {
        pressed = nil
        preview(nil, nil)
        if clickCount == 2, let original = lastClick,
           timestamp >= original.timestamp, timestamp - original.timestamp <= NSEvent.doubleClickInterval,
           hypot(point.x - original.point.x, point.y - original.point.y) <= 5 {
            lastClick = nil
            if let action = original.sizeAction { performAction(original.id, action) }
            else { focus(original.id) }
            return
        }
        let press = Press(id: id, point: point, timestamp: timestamp, sizeAction: sizeAction)
        pressed = press
        lastClick = press
        focus(id)
    }

    @discardableResult
    func pointer(_ type: CGEventType, at point: CGPoint) -> Bool {
        guard var press = pressed, type == .leftMouseDragged || type == .leftMouseUp else { return false }
        if type == .leftMouseDragged {
            if !press.dragged, hypot(point.x - press.point.x, point.y - press.point.y) >= 5 {
                press.dragged = true
                press.plan = prepareDrag(press.id)
                lastClick = nil
            }
            pressed = press
            if let plan = press.plan { preview(plan, point) }
        } else {
            pressed = nil
            preview(nil, nil)
            // A profile, display, geometry or identity change invalidates the captured preview.
            if let plan = press.plan, prepareDrag(press.id) == plan, let zone = plan.destination(at: point) {
                performAction(press.id, .move(zone))
            }
        }
        return true
    }

    @discardableResult
    func cancel() -> Bool {
        let active = isActive
        pressed = nil; lastClick = nil
        preview(nil, nil)
        return active
    }
}
