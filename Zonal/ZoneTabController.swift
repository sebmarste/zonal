import AppKit
import ApplicationServices
import OSLog
import SwiftUI

@MainActor
final class ZoneTabController: NSObject {
    private static let logger = Logger(subsystem: "com.sebmarste.zonal", category: "Tabs")
    private(set) var visibilityState = "not-evaluated"
    private var visibilityTransitions: [String] = []
    private struct Presentation {
        var panel: ZoneTabPanel
        var host: ZoneTabHostingView
        var snapshot: ZoneTabSnapshot
        var target: OutlineWindowKey
        var cornerRadius: CGFloat
        var lastConfirmedAt: TimeInterval
        var placement: ZoneTabPanelPlacement
    }
    private struct PresentationKey: Hashable {
        var zone: ZoneID
        var part: ZoneTabSnapshot.Part
        var gapIndex = 0
    }
    private let snapshots: () -> [ZoneTabSnapshot]
    private let focus: (UUID) -> Void
    private let performAction: (UUID, ZoneTabAction) -> Void
    private let configureMenu: (UUID, NSMenu) -> Void
    private let prepareDrag: (UUID) -> ZoneTabDragPlan?
    private let radiusQuery: (UInt32) -> CGFloat?
    private let isSuspended: () -> Bool
    static var supportsNativeMenuMirroring: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    let nativeMenuMirror = supportsNativeMenuMirroring ? NativeMenuMirror() : nil
    private var nativeMirrorDisplay: CGRect?
    private var nativeMirrorProfileID: String?
    private let menuBarGeometryQuery: @Sendable (ZoneTabMenuBarGeometry) -> ZoneTabMenuBarGeometry.Readings
    private let visibleWindowQuery: () -> [ZoneTabVisibleWindow]?
    private let uptime: () -> TimeInterval
    private let displaySnapshotQuery: () -> DisplaySnapshot
    private let wallpapers: ZoneTabWallpaperCache
    private var displaySnapshot: DisplaySnapshot?
    private var spaceObserver: NSObjectProtocol?
    private var cornerRadii: [OutlineWindowKey: CGFloat] = [:]
    // Read target levels without subscribing to another global notification stream.
    private let windowServer = OutlineWindowServer()
    private var presentations: [PresentationKey: Presentation] = [:]
    private(set) var refreshCount: UInt64 = 0
    private(set) var geometryRefreshCount: UInt64 = 0
    private(set) var placementRepairCount: UInt64 = 0
    private var projectedParts: [ZoneTabSnapshot] = []
    private var needsContentRefresh = false
    private(set) var contentUpdateCount: UInt64 = 0
    private(set) var layoutCount: UInt64 = 0
    private var radiusReadAt: [OutlineWindowKey: TimeInterval] = [:]
    private var timer: Timer?
    private var menuBarTimer: Timer?
    private var menuBarSampleAt: TimeInterval = 0
    private var lastMenuBarPointer: CGPoint?
    private var sampledDisplays = Set<CGRect>()
    private var primaryTop: CGFloat = 0
    private var menuBarProjectionNeedsRefresh = false
    private let menuBarGeometryQueue = DispatchQueue(label: "Zonal native menu geometry", qos: .userInitiated)
    private var menuBarGeometry: ZoneTabMenuBarGeometry?
    private var menuBarReadState: [CGRect: String] = [:]
    private var ambiguousMenuRows = Set<CGRect>()
    private var menuBarGeometryGeneration: UInt64 = 0
    private var menuBarRowGeneration: [CGRect: UInt64] = [:]
    private var menuBarReadPending = false
    private var menuBarReadAt = -Double.infinity
    private var menuBarFramesAt: [CGRect: TimeInterval] = [:]
    private var previousMenuBarFrames: [CGRect: [CGRect]] = [:]
    private var occupiedMenuBarFrames: [CGRect: [CGRect]] = [:]
    private var displayLink: CADisplayLink?
    private var draggedWindowID: LiveWindowID?

    init(snapshots: @escaping () -> [ZoneTabSnapshot], focus: @escaping (UUID) -> Void,
         performAction: @escaping (UUID, ZoneTabAction) -> Void = { _, _ in },
         configureMenu: @escaping (UUID, NSMenu) -> Void = { _, _ in },
         prepareDrag: @escaping (UUID) -> ZoneTabDragPlan? = { _ in nil },
         radiusQuery: ((UInt32) -> CGFloat?)? = nil,
         wallpapers: ZoneTabWallpaperCache = ZoneTabWallpaperCache(),
         isSuspended: @escaping () -> Bool = { false },
         menuBarGeometryQuery: @escaping @Sendable (ZoneTabMenuBarGeometry) -> ZoneTabMenuBarGeometry.Readings = { $0.readOccupiedFrames() },
         visibleWindowQuery: @escaping () -> [ZoneTabVisibleWindow]? = {
             guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return nil }
             return ZoneTabController.visibleWindows(rows).filter {
                 $0.level > ZoneTabMenuBarOrdering.wallpaperShadeLevel
                     || ($0.level == ZoneTabMenuBarOrdering.wallpaperShadeLevel && $0.ownerName == "Window Server")
             }
         }, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         displaySnapshotQuery: @escaping () -> DisplaySnapshot = { MacDisplaySnapshotProvider().currentSnapshot() }) {
        self.snapshots = snapshots
        self.focus = focus
        self.performAction = performAction
        self.configureMenu = configureMenu
        self.prepareDrag = prepareDrag
        self.wallpapers = wallpapers
        self.isSuspended = isSuspended
        self.menuBarGeometryQuery = menuBarGeometryQuery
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
        refresh()
        let matches = presentations.values.flatMap { presentation in
            presentation.panel.clickableControls(of: ZoneTabNativeButton.self).filter(filter)
        }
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
        nativeMenuMirror?.observe(rows: [:], agentPID: nil, now: uptime())
        cornerRadii.removeAll()
        radiusReadAt.removeAll()
    }

    func windowDragChanged(_ id: LiveWindowID?) { draggedWindowID = id; refresh() }

    // Coalesce geometry notifications; focus and mouse-down still refresh immediately.
    func requestRefresh() {
        needsContentRefresh = true
        requestGeometryRefresh()
    }

    func requestGeometryRefresh() {
        guard let displayLink else { refresh(using: visibleWindowQuery, geometryOnly: true); return }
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
        refresh(using: visibleWindowQuery, geometryOnly: true)
    }

    func hide(reason: String = "hidden") {
        projectedParts.removeAll()
        wallpapers.reset()
        nativeMirrorDisplay = nil
        interaction.cancel()
        invalidateMenuBarGeometry()
        nativeMenuMirror?.pause(at: uptime())
        displayLink?.isPaused = true
        for presentation in presentations.values { presentation.panel.orderOut(nil) }
        presentations.removeAll()
        updateMenuBarTimer()
        recordVisibility(reason: reason)
    }

    func detailedDiagnosticLines() -> [String] {
        let visible = presentations.values.filter { $0.panel.isVisible }.map(\.snapshot)
        let palettes = Set(visible.filter(\.nativeMenuPaletteEnabled).compactMap(\.mirrorDisplay))
            .compactMap { nativeMenuMirror?.palette(on: $0) }
        let light = palettes.filter { $0 == .lightInk }.count
        let dark = palettes.filter { $0 == .darkInk }.count
        let shades = visible.filter { $0.backingSurface != nil && $0.nativeMenuWallpaperShade != nil }.count
        let captured = nativeMenuMirror?.items.values.flatMap { $0 }.compactMap(\.glyph) ?? []
        let nativeControls = presentations.values.flatMap { $0.panel.clickableControls(of: SystemControlNativeButton.self) }
            .filter(\.usesNativeArtwork).flatMap(\.items).map(\.rawValue)
        let routing = Set(menuBarReadState.keys).union(ambiguousMenuRows).map { display in
            let state = ambiguousMenuRows.contains(display) ? "ambiguous" : menuBarReadState[display] ?? "pending"
            return "(\(Int(display.minX)),\(Int(display.minY)))=\(state)"
        }.sorted().joined(separator: " ")
        return ["Tab work: refreshes=\(refreshCount) geometryOnly=\(geometryRefreshCount) repairs=\(placementRepairCount) contentUpdates=\(contentUpdateCount) layouts=\(layoutCount) panels=\(presentations.count) hostLayouts=\(presentations.values.reduce(0) { $0 + $1.host.layoutPassCount }) fallbackInterval=1",
                "Tab visibility: \(visibilityState)",
                "Native menu routing: \(routing.isEmpty ? "no active row" : routing)",
                "Native menu appearance: lightInk=\(light) darkInk=\(dark) desktopShade=\(shades) captures=\(captured.count)",
                "Tab wallpaper: strips=\(visible.filter(\.drawsStripSurface).count) ready=\(visible.filter { $0.drawsStripSurface && $0.wallpaper != nil }.count)",
                "Native menu visible capture: \(nativeMenuMirror?.lastVisibleCapture ?? "none")",
                "Native menu continuity: \(nativeMenuMirror?.continuityDiagnostic ?? "none")",
                "Native menu hidden capture: \(nativeMenuMirror?.hiddenCaptureDiagnostic ?? "none")",
                "Native menu last action: \(nativeMenuMirror?.lastMenuAction ?? "none")",
                "Native system artwork: \(Array(Set(nativeControls)).sorted().joined(separator: ", "))"]
            + visibilityTransitions.map { "tab.visibility \($0)" }
    }

    private func recordVisibility(reason: String, models: Int = 0, sampledWindows: Int = -1) {
        let state = "reason=\(reason) models=\(models) panels=\(presentations.count) shown=\(presentations.values.filter { $0.panel.isVisible }.count) sampledWindows=\(sampledWindows)"
        guard state != visibilityState else { return }
        visibilityState = state
        visibilityTransitions.append("uptime=\(Int(uptime())) \(state)")
        if visibilityTransitions.count > 12 { visibilityTransitions.removeFirst() }
        Self.logger.info("Tab visibility: \(state, privacy: .public)")
    }

    func refresh() { refresh(using: visibleWindowQuery) }

    private func refresh(using query: () -> [ZoneTabVisibleWindow]?, geometryOnly: Bool = false) {
        let start = ProcessInfo.processInfo.systemUptime
        let initialGeometryCount = geometryRefreshCount
        refreshCount &+= 1
        defer {
            ZonalPerformance.shared.record(initialGeometryCount == geometryRefreshCount ? "tabs.refresh" : "tabs.geometry",
                                           duration: ProcessInfo.processInfo.systemUptime - start)
            // Follow native stacking at display cadence while a window is dragged.
            if !isSuspended(), !presentations.isEmpty,
               draggedWindowID != nil {
                displayLink?.isPaused = false
            }
        }
        if isSuspended() {
            projectedParts.removeAll()
            wallpapers.reset()
            interaction.cancel()
            invalidateMenuBarGeometry()
            nativeMenuMirror?.pause(at: uptime(), discardArtwork: true)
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
        // Only geometry and ordering callbacks can reuse this projection. Inventory,
        // profile, focus, Space and drag boundaries still rebuild it synchronously.
        if geometryOnly && !needsContentRefresh && !projectedParts.isEmpty {
            geometryRefreshCount &+= 1
        } else {
            needsContentRefresh = false
            let profileModels = snapshots().map { model in
                var model = model
                if nativeMenuMirror == nil || model.mirrorDisplay == nil {
                    model.showsNativeMenuItems = false
                    model.nativeMenuPaletteEnabled = false
                }
                return model
            }
            let mirrorHost = profileModels.first { $0.showsNativeMenuItems }
            nativeMirrorDisplay = mirrorHost?.mirrorDisplay
            nativeMirrorProfileID = profileModels.first?.nativeMenuProfileID
            nativeMenuMirror?.setNativeMenuApplications(mirrorHost?.nativeMenuBundleIDs ?? [])
            projectedParts = profileModels.flatMap { $0.presentationParts() }
        }
        let baseModels = projectedParts
        guard !baseModels.isEmpty else { hide(reason: "no-models"); return }
        let now = uptime()
        menuBarSampleAt = now
        let sample = query()
        menuBarProjectionNeedsRefresh = sample == nil && (menuBarProjectionNeedsRefresh || menuBarGeometry != nil)
        let visible = sample ?? []
        let dragged = draggedWindow(in: visible)
        let menuDisplays = menuBarDisplays(for: baseModels)
        wallpapers.refresh(displays: menuDisplays, now: now) { [weak self] in self?.requestRefresh() }
        updateMenuBarGeometry(on: menuDisplays, visible: sample, now: now)
        wallpapers.updateShades(visible: sample, now: now)
        let models = baseModels.flatMap { model -> [ZoneTabSnapshot] in
            var model = model
            guard let display = model.layout.menuBarSpace?.displayFrame else { return [model] }
            model.wallpaper = wallpapers[display]
            model.nativeMenuWallpaperShade = wallpapers.shades[display]
            guard model.part.isInMenuBar, let row = menuBarGeometry?.rows[display] else { return [model] }
            return model.partsAroundNativeMenu(row: row, occupied: occupiedMenuBarFrames[display])
        }.map { $0.reachingScreenEdge(in: topology) }
        let visibleKeys = Set(visible.map(\.key) + models.flatMap { $0.orderingItems.compactMap { item in
            guard let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return nil }
            return OutlineWindowKey(pid: pid, number: number)
        } })
        cornerRadii = cornerRadii.filter { visibleKeys.contains($0.key) }
        radiusReadAt = radiusReadAt.filter { visibleKeys.contains($0.key) }
        let ignored = ignoredPanelIDs
        var retained = Set<PresentationKey>()
        var reorderedBackings = Set<ZoneID>()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for model in models {
            guard model.layout.stripFrame.width >= 8, model.layout.stripFrame.height >= 8 else { continue }
            let key = PresentationKey(zone: model.zoneID, part: model.part, gapIndex: model.menuBarGapIndex)
            let previous = presentations[key]
            guard let target = ZoneTabVisibilityPolicy().target(for: model, visible: visible, draggedWindowID: draggedWindowID) else {
                if let previous, sample == nil || (previous.snapshot.menuBarGap == model.menuBarGap
                   && previous.snapshot.yieldsToNativeMenu == model.yieldsToNativeMenu),
                   ZoneTabContinuityPolicy().canRetain(previous: previous.snapshot, current: model,
                    target: previous.target, visible: visible.filter { !ignored.contains($0.key.number) }, lastConfirmedAt: previous.lastConfirmedAt, now: now) {
                    if sample == nil, previous.snapshot.menuBarGap != nil {
                        yieldUnverifiedMenuBarGap(previous)
                    }
                    retained.insert(key)
                }
                continue
            }
            retained.insert(key)
            let seam = ZoneTabVisibilityPolicy().foremostFittedWindow(for: model, visible: visible, excluding: dragged?.key)
                ?? visible.first { $0.key == target }
            let seamKey = seam?.key ?? target
            let radius = cornerRadius(for: seamKey, fallback: previous?.cornerRadius ?? 16)
            let footprint = ZoneTabPanelPlacement.aligned(model.panelFrame(), insideMenuGap: model.menuBarGap != nil)
            let frame = WindowOutlineCoordinatePolicy().appKitFrame(for: footprint, mainScreenFrame: mainScreen.frame)
            var placement = previous?.placement ?? ZoneTabPanelPlacement()
            let observed = previous.flatMap { previous in
                visible.first { $0.key.pid == getpid() && Int($0.key.number) == previous.panel.windowNumber }?.frame
            }
            let repair = placement.needsReplacement(target: footprint, observed: observed)
            if repair {
                previous?.panel.orderOut(nil)
                placementRepairCount &+= 1
                ZonalPerformance.shared.record("tabs.placementRepair")
            }
            let panel = repair ? Self.makePanel() : previous?.panel ?? Self.makePanel()
            let contentChanged = previous?.snapshot != model || previous?.cornerRadius != radius
            let host: ZoneTabHostingView
            if let previous, !contentChanged {
                host = previous.host
            } else {
                let scrollOffsets = model.part.isInMenuBar
                    ? (presentations[PresentationKey(zone: model.zoneID, part: model.part)]?.host.rootView.menuBarScrollOffsets ?? ZoneTabMenuBarScrollOffsets())
                    : nil
                let view = ZoneTabStripView(snapshot: model, focus: focus, cornerRadius: radius, performAction: performAction, configureMenu: configureMenu,
                    beginPress: { [weak self] id, event, action in self?.beginPress(id, event: event, sizeAction: action) },
                    menuBarScrollOffsets: scrollOffsets, nativeMenuMirror: nativeMenuMirror)
                if let previous {
                    host = previous.host
                    host.rootView = view
                } else {
                    host = ZoneTabHostingView(rootView: view)
                    host.sizingOptions = []
                    host.wantsLayer = true
                    host.layer?.backgroundColor = NSColor.clear.cgColor
                }
                contentUpdateCount &+= 1
            }
            let frameChanged = panel.frame != frame
            if panel.stripHost !== host { panel.contentView = host }
            if frameChanged { panel.setFrame(frame, display: true, animate: false) }
            if frameChanged || contentChanged {
                host.layoutSubtreeIfNeeded()
                layoutCount &+= 1
            }
            let didOrder = orderPanel(panel, for: model, target: target, dragged: dragged, visible: visible,
                ignored: ignored, backingReordered: reorderedBackings.contains(model.zoneID))
            if didOrder, model.part == .backing {
                reorderedBackings.insert(model.zoneID)
            }
            presentations[key] = Presentation(panel: panel, host: host, snapshot: model, target: target,
                                             cornerRadius: radius, lastConfirmedAt: now, placement: placement)
        }
        for id in Array(presentations.keys) where !retained.contains(id) {
            presentations.removeValue(forKey: id)?.panel.orderOut(nil)
        }
        CATransaction.commit()
        primaryTop = mainScreen.frame.maxY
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

    private func menuBarDisplays(for snapshots: [ZoneTabSnapshot]) -> Set<CGRect> {
        Set(snapshots.compactMap { snapshot in
            snapshot.part.isInMenuBar ? snapshot.layout.menuBarSpace?.displayFrame : nil
        })
    }

    @discardableResult
    private func orderPanel(_ panel: NSPanel, for snapshot: ZoneTabSnapshot, target: OutlineWindowKey,
                            dragged: ZoneTabVisibleWindow?, visible: [ZoneTabVisibleWindow], ignored: Set<UInt32>,
                            backingReordered: Bool = false) -> Bool {
        // A normal-level strip stays beneath the native reveal even above a fitted window.
        let ignoresMouseEvents = snapshot.part == .backing || snapshot.yieldsToNativeMenu
        if panel.ignoresMouseEvents != ignoresMouseEvents { panel.ignoresMouseEvents = ignoresMouseEvents }
        let level = !snapshot.yieldsToNativeMenu && snapshot.menuBarGap != nil ? ZoneTabMenuBarOrdering.gapLevel : nil
        let policy = ZoneTabVisibilityPolicy()
        let anchor: OutlineWindowKey
        let ordering: NSWindow.OrderingMode
        switch policy.panelOrder(for: snapshot, visible: visible, target: target, dragged: dragged,
                                 ignoredWindowIDs: ignored, menuBarLevel: level) {
        case .raised(let level):
            guard panel.level.rawValue != level || !panel.isVisible else { return false }
            panel.level = NSWindow.Level(rawValue: level)
            panel.orderFrontRegardless()
            return true
        case .above(let fitted):
            guard !panel.isVisible || !policy.stripIsCorrect(for: snapshot, panelID: UInt32(panel.windowNumber),
                anchor: fitted, visible: visible, ignoredWindowIDs: ignored, dragged: dragged?.key)
            else { return false }
            anchor = fitted
            ordering = .above
        case .below(let lowerAnchor):
            anchor = lowerAnchor
            ordering = .below
            let backing = presentations[PresentationKey(zone: snapshot.zoneID, part: .backing)]?.panel
            let needsToClearBacking = snapshot.part.isInMenuBar
                && (backingReordered || Self.appearsAbove(backing, panel: panel, in: visible))
            guard needsToClearBacking || !panel.isVisible || !policy.backingIsCorrect(for: snapshot,
                panelID: UInt32(panel.windowNumber), anchor: anchor, visible: visible, ignoredWindowIDs: ignored)
            else { return false }
        }
        if !windowServer.order(panel: panel, relativeTo: anchor.number, ordering: ordering) {
            panel.level = windowServer.level(for: anchor.number) ?? .normal
            panel.order(ordering, relativeTo: Int(anchor.number))
        }
        return true
    }

    private func yieldUnverifiedMenuBarGap(_ strip: Presentation) {
        var snapshot = strip.snapshot
        snapshot.yieldsToNativeMenu = true
        orderPanel(strip.panel, for: snapshot, target: strip.target, dragged: nil, visible: [], ignored: [])
    }

    private func updateMenuBarTimer() {
        let needed = !isSuspended() && presentations.values.contains {
            $0.snapshot.part.isInMenuBar || $0.snapshot.showsNativeMenuItems
        }
        sampledDisplays = needed ? menuBarDisplays(for: presentations.values.map(\.snapshot)) : []
        let interval = MenuBarSampling.tick(sharesNativeRow: !sampledDisplays.isEmpty)
        if needed && timer != nil {
            guard menuBarTimer?.timeInterval != interval else { return }
            menuBarTimer?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.refreshMenuBarLevels() }
            }
            RunLoop.main.add(timer, forMode: .common)
            menuBarTimer = timer
        } else if !needed {
            menuBarTimer?.invalidate()
            menuBarTimer = nil
            lastMenuBarPointer = nil
        }
    }

    private func refreshMenuBarLevels() {
        guard !isSuspended() else { return }
        let displays = sampledDisplays
        guard !displays.isEmpty || nativeMirrorDisplay != nil else { return }
        // Avoid rebuilding strip arrays, screen topology and coordinate transforms
        // on idle ticks. Presentation changes refresh the display set above.
        let mouse = displays.isEmpty ? CGPoint.zero : NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: primaryTop - mouse.y)
        let nearTop = displays.contains { $0.contains(point) && point.y - $0.minY < 48 }
        let now = uptime()
        let sliding = menuBarGeometry?.rows.contains { display, row in
            !row.isNull && abs(row.minY - display.minY) > 1
        } == true
        // Keep fast sampling for movement, including a reversal halfway through a reveal.
        let approaching = nearTop && lastMenuBarPointer != point
        lastMenuBarPointer = nearTop ? point : nil
        let interval = MenuBarSampling.interval(approaching: approaching, sliding: sliding,
                                                nearTop: nearTop, visible: menuBarGeometry != nil)
        guard nativeMenuMirror?.captureIsDue(at: now) == true || now - menuBarSampleAt >= interval else { return }
        menuBarSampleAt = now
        let strips = presentations.values.filter { $0.snapshot.part.isInMenuBar }
        guard let visible = visibleWindowQuery() else {
            if menuBarGeometry != nil {
                menuBarProjectionNeedsRefresh = true
                for strip in strips where strip.snapshot.menuBarGap != nil { yieldUnverifiedMenuBarGap(strip) }
            }
            updateMenuBarGeometry(on: displays, visible: nil, now: now)
            return
        }
        let previousRows = menuBarGeometry?.rows
        let previousFrames = occupiedMenuBarFrames
        updateMenuBarGeometry(on: displays, visible: visible, now: now)
        if menuBarProjectionNeedsRefresh || previousRows != menuBarGeometry?.rows || previousFrames != occupiedMenuBarFrames {
            refresh(using: { visible })
            return
        }
        let dragged = draggedWindow(in: visible)
        let ignored = ignoredPanelIDs
        let policy = ZoneTabVisibilityPolicy()
        for strip in strips {
            let target = policy.target(for: strip.snapshot, visible: visible, draggedWindowID: draggedWindowID) ?? strip.target
            orderPanel(strip.panel, for: strip.snapshot, target: target, dragged: dragged, visible: visible,
                       ignored: ignored)
        }
    }

    private func invalidateMenuBarGeometry() {
        menuBarGeometry = nil
        menuBarReadState = [:]
        ambiguousMenuRows = []
        menuBarRowGeneration = [:]
        menuBarFramesAt = [:]
        menuBarGeometryGeneration &+= 1
        menuBarReadAt = -.infinity
        previousMenuBarFrames = [:]
        occupiedMenuBarFrames = [:]
    }

    private func updateMenuBarGeometry(on displays: Set<CGRect>, visible: [ZoneTabVisibleWindow]?, now: TimeInterval) {
        let ordering = ZoneTabMenuBarOrdering()
        // A failed Quartz query proves neither an absent menu nor a changed host.
        func sampledRow(on display: CGRect) -> ZoneTabMenuBarOrdering.Row {
            visible.map { ordering.row(on: display, visible: $0) } ?? .ambiguous
        }
        var rows: [CGRect: CGRect] = [:]
        var statusOnly = Set<CGRect>()
        var ambiguous = Set<CGRect>()
        for display in displays {
            let row = sampledRow(on: display)
            if row == .ambiguous { ambiguous.insert(display) }
            guard let frame = row.frame, !frame.isNull else { continue }
            rows[display] = frame
            if case .status = row { statusOnly.insert(display) }
        }
        let agents = rows.isEmpty && nativeMirrorDisplay == nil
            ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        let agentPID = agents.count == 1 ? agents.first?.processIdentifier : nil
        var captureRows: [CGRect: CGRect] = [:]
        if let display = nativeMirrorDisplay {
            captureRows[display] = sampledRow(on: display).frame
        }
        if nativeMirrorDisplay == nil, nativeMirrorProfileID == nativeMenuMirror?.profileID,
           !projectedParts.contains(where: \.hostsStatusItems) {
            nativeMenuMirror?.pause(at: now)
        } else {
            nativeMenuMirror?.observe(display: nativeMirrorDisplay, profileID: nativeMirrorProfileID, rows: captureRows,
                                      agentPID: nativeMirrorDisplay == nil ? nil : agentPID, now: now)
        }
        guard !rows.isEmpty else {
            if menuBarGeometry != nil { invalidateMenuBarGeometry() }
            ambiguousMenuRows = ambiguous
            return
        }
        ambiguousMenuRows = ambiguous
        let geometry = ZoneTabMenuBarGeometry(appPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                             agentPID: agentPID, rows: rows, statusOnly: statusOnly)
        // Each screen has its own confirmation history. A reveal on B cannot revoke A's verified gaps.
        for display in Set(menuBarRowGeneration.keys).union(rows.keys) {
            if menuBarGeometry.map({ geometry.hasSameHorizontalLayout(as: $0, on: display) }) != true {
                menuBarGeometryGeneration &+= 1
                menuBarRowGeneration[display] = rows[display] == nil ? nil : menuBarGeometryGeneration
                menuBarFramesAt[display] = nil
                menuBarReadState[display] = rows[display] == nil ? nil : "pending"
                menuBarReadAt = -.infinity
            }
            if now - (menuBarFramesAt[display] ?? -.infinity) > MenuBarSampling.occupiedLifetime {
                if previousMenuBarFrames[display] != nil && rows[display] != nil { menuBarReadState[display] = "expired" }
                previousMenuBarFrames[display] = nil
                occupiedMenuBarFrames[display] = nil
            }
        }
        menuBarGeometry = geometry
        guard !menuBarReadPending, now - menuBarReadAt >= MenuBarSampling.occupiedReadInterval,
              rows.contains(where: { abs($0.value.minY - $0.key.minY) <= 1 }) else { return }
        menuBarReadAt = now
        menuBarReadPending = true
        let generations = menuBarRowGeneration
        menuBarGeometryQueue.async { [weak self, query = menuBarGeometryQuery] in
            let frames = autoreleasepool { query(geometry) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.menuBarReadPending = false
                let before = self.occupiedMenuBarFrames
                let finishedAt = self.uptime()
                for (display, row) in geometry.rows where abs(row.minY - display.minY) <= 1 {
                    guard self.menuBarRowGeneration[display] == generations[display],
                          self.menuBarGeometry?.rows[display] == row else { continue }
                    // Require two fresh matching reads. Revoke a gap on the first failure or reflow.
                    let fresh: [CGRect]?
                    switch frames[display] {
                    case .success(let occupied) where !occupied.isEmpty && finishedAt - now <= MenuBarSampling.occupiedLifetime:
                        fresh = occupied
                        self.menuBarReadState[display] = "confirming"
                    case .failure(let reason):
                        fresh = nil
                        self.menuBarReadState[display] = reason.rawValue
                    default:
                        fresh = nil
                        self.menuBarReadState[display] = "unavailable"
                    }
                    let recent = finishedAt - (self.menuBarFramesAt[display] ?? -.infinity) <= MenuBarSampling.occupiedLifetime
                    self.occupiedMenuBarFrames[display] = recent && fresh == self.previousMenuBarFrames[display] ? fresh : nil
                    if self.occupiedMenuBarFrames[display] != nil { self.menuBarReadState[display] = "verified" }
                    self.previousMenuBarFrames[display] = fresh
                    self.menuBarFramesAt[display] = now
                }
                if before != self.occupiedMenuBarFrames { self.refresh() }
            }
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

    static func makePanel() -> ZoneTabPanel {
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
