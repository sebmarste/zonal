import AppKit
import ScreenCaptureKit
import SwiftUI

enum NativeMenuPalette {
    case lightInk, darkInk

    var foreground: NSColor { self == .lightInk ? .white : .black }
    var colorScheme: ColorScheme { self == .lightInk ? .dark : .light }

    private static let linearSRGB = (0...255).map { component in
        let value = Double(component) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    static func luminance(red: Int, green: Int, blue: Int) -> Double {
        0.2126 * linearSRGB[red] + 0.7152 * linearSRGB[green] + 0.0722 * linearSRGB[blue]
    }
}

extension EnvironmentValues {
    @Entry var nativeMenuPalette: NativeMenuPalette? = nil
}

@MainActor final class NativeMenuMirror: ObservableObject {
    typealias MenuRead = NativeMenuMirrorDiscovery.MenuRead

    private var reveal: NativeMenuReveal?
    private var nativeMenuApplications: Set<String> = []
    @Published private(set) var items: [CGRect: [NativeMenuMirrorItem]] = [:]
    @Published private(set) var notice: String?
    @Published var sessionPreferences: [String: [NativeMenuItemPreference]] = [:]
    private(set) var lastVisibleCapture = "none"
    private(set) var lastCapturedDisplay: CGRect?
    private var display: CGRect?
    private var rows: [CGRect: CGRect] = [:]
    private var agentPID: pid_t?
    @Published private(set) var profileID: String?
    private var continuity = NativeMenuContinuity()
    private let feedback = NativeMenuNotice()
    private var activationGeneration = 0
    private var cancelAction: (() -> Void)?
    private var observedAt = -Double.infinity
    private var readyAt = -Double.infinity
    private var geometryGeneration = 0
    private var cachedHiddenWindow: SCWindow?
    private var paused = false
    private var sampling = false
    private var activating = false
    // A hover may warm a menu for the next press. Selection is always verified live.
    private static let preparationLifetime: TimeInterval = 2
    private var preparedMenu: (item: NativeMenuMirrorItem, agentPID: pid_t, time: TimeInterval, task: Task<MenuRead, Never>)?
    private(set) var lastMenuAction = "none"

    init(items: [CGRect: [NativeMenuMirrorItem]] = [:]) {
        self.items = items
        lastCapturedDisplay = items.count == 1 ? items.keys.first : nil
    }

    func setNativeMenuApplications(_ bundles: [String]) {
        let next = Set(bundles)
        guard next != nativeMenuApplications else { return }
        nativeMenuApplications = next
        cancelActivation()
    }

    func usesNativeMenu(for item: NativeMenuMirrorItem) -> Bool {
        guard let bundle = item.ownerBundleIdentifier, !bundle.hasPrefix("com.apple.") else { return true }
        return nativeMenuApplications.contains(bundle)
    }

    private func cancelActivation() {
        activationGeneration &+= 1
        cancelAction?()
        cancelAction = nil
        preparedMenu?.task.cancel()
        preparedMenu = nil
        reveal?.end()
    }

    func palette(on display: CGRect) -> NativeMenuPalette? {
        if display == self.display { return continuity.confirmedPalette }
        return clock(on: display)?.glyph?.clockPalette()
    }

    func clock(on display: CGRect) -> NativeMenuMirrorItem? {
        let clocks = items[display]?.filter(\.isNativeClock) ?? []
        return clocks.count == 1 ? clocks.first : nil
    }

    var continuityDiagnostic: String { continuity.continuityDiagnostic }
    var hiddenCaptureDiagnostic: String {
        continuity.hiddenCaptureDiagnostic(items: display.flatMap { items[$0] } ?? [])
    }

    private func holdsHiddenArtwork(at now: TimeInterval) -> Bool {
        // A short reveal must not replace transparent icons with the composited
        // screen (including its highlight, tint and padding). Reserve one second
        // to refresh a prolonged reveal before the normal freshness deadline.
        guard let display, let row = rows[display], !row.isNull else { return false }
        return now - continuity.lastHiddenAt < NativeMenuContinuity.revealHold
    }

    func captureIsDue(at now: TimeInterval) -> Bool {
        guard !paused, let display, agentPID != nil, !sampling, now >= readyAt else { return false }
        let visibleRow = rows[display]
        if let visibleRow, visibleRow.isNull || abs(display.minY - visibleRow.minY) > 1 { return false }
        if holdsHiddenArtwork(at: now) { return false }
        return now - observedAt >= (visibleRow == nil ? NativeMenuContinuity.hiddenInterval : continuity.nextVisibleInterval)
    }

    // A Space transition can briefly leave the status group without a window.
    // Cancel work immediately, but allow a fresh strip to resume on the same host.
    func pause(at now: TimeInterval, discardArtwork: Bool = false) {
        if !paused {
            paused = true
            geometryGeneration &+= 1
            cachedHiddenWindow = nil
            dismissMenu()
        }
        if discardArtwork || now - continuity.lastInventoryAt > NativeMenuContinuity.staleInterval {
            expireArtwork()
        }
    }

    private func dismissMenu() {
        cancelActivation()
        feedback.hide()
        if notice != nil { notice = nil }
        lastMenuAction = "none"
    }

    private func expireArtwork() {
        guard !items.isEmpty else { return }
        let hasSessionPreferences = profileID.flatMap { sessionPreferences[$0] } != nil
        let previous = display.flatMap { items[$0] } ?? []
        continuity.clearArtwork(keeping: hasSessionPreferences ? previous : [])
        lastVisibleCapture = "none"
        items = [:]
        lastCapturedDisplay = nil
    }

    func observe(display: CGRect? = nil, profileID: String? = nil, rows: [CGRect: CGRect], agentPID: pid_t?, now: TimeInterval) {
        let changedHost = self.display != display || self.agentPID != agentPID || self.profileID != profileID
        if paused || changedHost || self.rows != rows {
            paused = false
            continuity.nextVisibleInterval = NativeMenuContinuity.visibleInterval
            cachedHiddenWindow = nil
            observedAt = -.infinity
            readyAt = now + NativeMenuContinuity.settleDelay
            geometryGeneration &+= 1
        }
        if changedHost {
            dismissMenu()
            if !items.isEmpty { items = [:] }
            lastCapturedDisplay = nil
            lastVisibleCapture = "none"
            self.profileID = profileID
            continuity = NativeMenuContinuity()
        } else if !items.isEmpty && now - continuity.lastInventoryAt > NativeMenuContinuity.staleInterval {
            dismissMenu()
            expireArtwork()
        }
        self.display = display
        self.rows = rows
        self.agentPID = agentPID
        if holdsHiddenArtwork(at: now) { lastVisibleCapture = "holding-hidden" }
        guard let display, let agentPID, captureIsDue(at: now) else { return }
        let visibleRow = rows[display]
        if visibleRow == nil { continuity.hiddenCaptureAttempts += 1 }
        observedAt = now
        sampling = true
        let generation = geometryGeneration
        Task { [weak self] in
            defer { self?.sampling = false }
            guard let self, self.geometryGeneration == generation else { return }
            let hiddenWindow = if visibleRow == nil {
                await NativeMenuMirrorCapture.hiddenWindow(on: display, agentPID: agentPID, cached: self.cachedHiddenWindow)
            } else { nil as SCWindow? }
            guard self.geometryGeneration == generation else { return }
            self.cachedHiddenWindow = hiddenWindow
            guard let row = visibleRow ?? hiddenWindow?.frame else {
                self.continuity.hiddenCaptureOutcome = "window-unavailable"
                return
            }
            let stationaryRow = hiddenWindow.flatMap { NativeMenuMirrorCapture.hiddenReferenceBand(for: $0.frame, display: display) }
            let candidates = await Task.detached {
                NativeMenuMirrorDiscovery.inventory(agentPID: agentPID, row: row, stationaryRow: stationaryRow)
            }.value
            guard self.geometryGeneration == generation else { return }
            guard let candidates else {
                if visibleRow == nil { self.continuity.hiddenCaptureOutcome = "inventory-before-unavailable" }
                return
            }
            let preferIsolated = self.continuity.lastHiddenAt.isFinite
            let image = if let hiddenWindow {
                await NativeMenuMirrorCapture.isolatedFrame(of: hiddenWindow, agentPID: agentPID, mustBeHidden: true)
                    .map { NativeMenuMirrorCapture.Sources(isolated: $0) }
            } else {
                await NativeMenuMirrorCapture.capture(display: display, band: row, agentPID: agentPID,
                                                      inventory: candidates, preferIsolated: preferIsolated,
                                                      hiddenWindowID: self.continuity.lastHiddenWindowID)
            }
            guard self.geometryGeneration == generation else { return }
            if visibleRow == nil && image == nil {
                self.cachedHiddenWindow = nil
                self.continuity.hiddenCaptureOutcome = "frame-unavailable"
                return
            }
            let after = if image != nil {
                await Task.detached {
                    NativeMenuMirrorDiscovery.inventory(agentPID: agentPID, row: row, stationaryRow: stationaryRow)
                }.value
            } else { Optional(candidates) }
            guard self.geometryGeneration == generation else { return }
            guard let after, after.band == candidates.band else {
                if visibleRow == nil { self.continuity.hiddenCaptureOutcome = "inventory-after-changed" }
                return
            }
            let offscreen = hiddenWindow != nil
            let glyphs = await Task.detached {
                image?.glyphs(before: candidates, after: after, offscreen: offscreen, preferIsolated: preferIsolated) ?? [:]
            }.value
            let captureTime = ProcessInfo.processInfo.systemUptime
            guard self.geometryGeneration == generation, captureTime - now <= NativeMenuContinuity.staleInterval else { return }
            if !offscreen {
                self.lastVisibleCapture = if preferIsolated && image?.isolated != nil { "isolated-first" }
                    else if image?.onScreen.isEmpty == false { "screen" }
                    else if image?.composited != nil { "filtered" }
                    else if image?.isolated != nil { "isolated" } else { "none" }
            }
            self.publish(before: candidates, after: after, glyphs: glyphs, offscreen: offscreen,
                         now: now, capturedAt: captureTime, hiddenWindowID: hiddenWindow?.windowID)
        }
    }

    func publish(before: NativeMenuMirrorDiscovery.Inventory, after: NativeMenuMirrorDiscovery.Inventory,
                 glyphs: [UUID: NativeMenuMirrorCapture.Glyph], offscreen: Bool, now: TimeInterval, capturedAt: TimeInterval,
                 hiddenWindowID: CGWindowID? = nil) {
        guard !paused, let display, agentPID != nil else { return }
        observedAt = now
        let updated = continuity.update(previous: items[display], before: before, after: after, glyphs: glyphs,
                                        offscreen: offscreen, now: now, capturedAt: capturedAt,
                                        hiddenWindowID: hiddenWindowID)
        guard let updated else { return }
        lastCapturedDisplay = display
        items[display] = updated
    }

    func prepareMenu(for item: NativeMenuMirrorItem) {
        guard !paused, !activating, let pid = agentPID, !usesNativeMenu(for: item) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let preparedMenu, preparedMenu.item.canActivate(item),
           preparedMenu.agentPID == pid, now - preparedMenu.time < Self.preparationLifetime { return }
        preparedMenu?.task.cancel()
        let task = Task.detached { NativeMenuMirrorDiscovery.readMenu(for: item, agentPID: pid) }
        preparedMenu = (item, pid, now, task)
    }

    // Retry discovery only, never a command. Hover prewarming cannot trigger a reveal.
    static func resolveMenu(_ initial: MenuRead, reveal: () async -> Bool,
                            reread: () async -> MenuRead) async -> MenuRead {
        guard case .missingChildren = initial, !Task.isCancelled, await reveal(),
              !Task.isCancelled else { return initial }
        return await reread()
    }

    private func revealHiddenBar(on display: CGRect, generation: Int) async -> Bool {
        guard AXIsProcessTrusted(), rows[display] == nil,
              NativeMenuMirrorCapture.menuRow(on: display) == .absent else { return false }
        if reveal == nil { reveal = NativeMenuReveal() }
        guard reveal?.begin(on: display) == true else { return false }
        for _ in 0..<10 {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return false }
            guard activationGeneration == generation, self.display == display else { return false }
            let row = NativeMenuMirrorCapture.menuRow(on: display)
            if row == .ambiguous { return false }
            if let frame = row.frame, abs(frame.minY - display.minY) <= 1 { return true }
        }
        return false
    }

    private func reportFailure(at anchor: CGRect, uncertain: Bool = false) {
        let message = uncertain
            ? "macOS couldn’t confirm the action. Check the original menu bar item."
            : "Open this item from the macOS menu bar. Move to the top edge to reveal it."
        notice = message
        feedback.show(message, at: anchor)
    }

    func activate(_ item: NativeMenuMirrorItem, anchor: CGRect) {
        guard !paused, !activating else { return }
        feedback.hide()
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        guard agents.count == 1, let pid = agents.first?.processIdentifier, pid == agentPID,
              let display, items[display]?.contains(where: { $0.canActivate(item) }) == true
        else { reportFailure(at: anchor); return }
        prepareMenu(for: item)
        let prepared = usesNativeMenu(for: item) ? nil : preparedMenu?.task
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let cursor = CGEvent(source: nil)?.location
        let generation = activationGeneration
        activating = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.reveal?.end()
                self.activating = false
                self.cancelAction = nil
                self.observedAt = -.infinity
                self.continuity.nextVisibleInterval = NativeMenuContinuity.visibleInterval
                self.preparedMenu = nil
            }
            let result: AXError?
            @MainActor func stillCurrent() -> Bool {
                self.activationGeneration == generation && self.agentPID == pid && self.display == display
                    && NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost
                    && self.items[display]?.contains { $0.canActivate(item) } == true
            }
            let initial = await prepared?.value ?? .native
            guard stillCurrent() else { return }
            let read = await Self.resolveMenu(initial, reveal: {
                await self.revealHiddenBar(on: display, generation: generation) && stillCurrent()
            }, reread: {
                ZonalPerformance.shared.record("menu.revealRetry", pid: item.owner)
                let retry = Task.detached { NativeMenuMirrorDiscovery.readMenu(for: item, agentPID: pid) }
                self.cancelAction = { retry.cancel() }
                return await retry.value
            })
            guard stillCurrent() else { return }
            if let local = read.local {
                var selection: Int?
                self.lastMenuAction = "local displayed (\(local.rows.count) rows)"
                let menu = local.makeMenu { selection = $0 }
                ZoneTabMenuPresentation.popUp(menu, at: CGPoint(x: anchor.minX, y: anchor.minY - 4))
                guard stillCurrent() else { return }
                guard let selection else { self.notice = nil; return }
                let row = local.rows[selection]
                let task = Task.detached { NativeMenuMirrorDiscovery.select(row, in: item, agentPID: pid) }
                self.cancelAction = { task.cancel() }
                result = await task.value
                guard self.activationGeneration == generation else { return }
                self.lastMenuAction = "local selection \(result?.rawValue.description ?? "unavailable")"
            } else {
                let preferShowMenu = if case .showMenu = read { true } else { false }
                let task = Task.detached {
                    NativeMenuMirrorDiscovery.activate(item, agentPID: pid, preferShowMenu: preferShowMenu)
                }
                self.cancelAction = { task.cancel() }
                let attempt = await task.value
                guard self.activationGeneration == generation else { return }
                result = attempt.result
                self.lastMenuAction = "\(attempt.route) action \(result?.rawValue.description ?? "unavailable")"
                if attempt.mayClickNative, let cursor {
                    let point = await Task.detached { NativeMenuMirrorDiscovery.verifiedClickPoint(for: item, agentPID: pid) }.value
                    guard self.activationGeneration == generation else { return }
                    if let point, self.display == display,
                       NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost,
                       NativeMenuMirrorCapture.postNativeClick(at: point, on: display, agentPID: pid,
                                                               ifPointerRemainsAt: cursor) {
                        self.lastMenuAction += " then native click posted"
                        self.notice = nil
                        return
                    }
                    self.lastMenuAction += " then native click unavailable"
                }
            }
            if result == .success {
                self.notice = nil
            } else {
                self.reportFailure(at: anchor, uncertain: result == .cannotComplete || result == .notImplemented)
            }
        }
    }
}
