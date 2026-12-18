import AppKit
import ApplicationServices

/// The Accessibility reference identifies the real item, independent of its position in the bar.
struct NativeMenuMirrorTarget: @unchecked Sendable {
    let element: AXUIElement
    let owner: pid_t
    let action: String

    static func applicationMatch(for target: Self?, identifier: String?, among candidates: [(Self, String?)]) -> Self? {
        let exact = target.map { target in candidates.filter { CFEqual($0.0.element, target.element) && $0.0.owner == target.owner } } ?? []
        if !exact.isEmpty { return exact.count == 1 ? exact[0].0 : nil }
        if let identifier {
            let matches = candidates.filter { $0.1 == identifier }
            if !matches.isEmpty { return matches.count == 1 ? matches[0].0 : nil }
        }
        return nil
    }
}

struct NativeMenuMirrorItem: Identifiable, @unchecked Sendable {
    var id: UUID
    let slot: AXUIElement
    let frame: CGRect
    let target: NativeMenuMirrorTarget?
    let owner: pid_t?
    let label: String
    var preferenceID = "Native menu item"
    var nativeIdentifier: String? = nil
    // Only the captured inventory can prove that a later identifier match
    // would not silently retarget a vanished sibling. Exact AX matches still work.
    var identifierForAction: String? = nil
    var ownerBundleIdentifier: String? = nil
    var glyph: NativeMenuMirrorCapture.Glyph? = nil
    var reservedWidth: CGFloat? = nil
    var reservedColumns: Range<Int>?
    var captureBounds: CGRect { nativeCaptureBounds ?? frame }
    var nativeCaptureBounds: CGRect? = nil

    var width: CGFloat { reservedWidth ?? (glyph?.size.width ?? max(ZoneTabLayout.menuBarRowHeight, frame.width)) }
    var presentationGlyph: NativeMenuMirrorCapture.Glyph? {
        guard var glyph else { return nil }
        glyph.inkColumns = reservedColumns ?? glyph.inkColumns
        return glyph
    }
    @MainActor var artworkWidth: CGFloat { presentationGlyph?.artworkWidth ?? icon()?.size.width ?? width }
    @MainActor var buttonWidth: CGFloat { max(ZoneTabLayout.menuBarRowHeight, artworkWidth) }

    func reusingSlot(from previous: Self?, capture: NativeMenuMirrorCapture.Glyph?) -> Self {
        var result = self
        result.id = previous?.id ?? id
        result.reservedWidth = capture?.size.width ?? previous?.width
        if let capture, previous?.glyph?.matchesImage(capture) != true {
            result.glyph = capture
        } else {
            result.glyph = previous?.glyph
        }
        // Keep the crop anchored in slot coordinates when a graph or side badge changes.
        // A new slot width or backing scale establishes a new pixel grid.
        if let glyph = result.glyph {
            var columns = glyph.inkColumns ?? 0..<glyph.image.width
            if let previous, let prior = previous.presentationGlyph,
               prior.size.width == glyph.size.width, prior.image.width == glyph.image.width {
                let old = prior.inkColumns ?? 0..<prior.image.width
                columns = min(old.lowerBound, columns.lowerBound)..<max(old.upperBound, columns.upperBound)
            }
            result.reservedColumns = columns
        }
        return result
    }

    private static let appleStatusOwners: Set<String> = ["MenuBarAgent", "com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"]
    static let clockIdentifier = "com.apple.menuextra.clock"

    static func appleIdentifier(in preferenceID: String) -> String? {
        let parts = preferenceID.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, appleStatusOwners.contains(String(parts[0])) else { return nil }
        return String(parts[1])
    }

    static func hidesFallback(_ preferences: [NativeMenuItemPreference], matching identifier: (String) -> Bool) -> Bool {
        preferences.contains { !$0.isVisible && (appleIdentifier(in: $0.id).map(identifier) ?? false) }
    }

    var systemControl: SystemControlItem? {
        guard let nativeIdentifier, Self.appleIdentifier(in: preferenceID) == nativeIdentifier else { return nil }
        return Self.systemControl(for: nativeIdentifier)
    }

    static func systemControl(for nativeIdentifier: String) -> SystemControlItem? {
        switch nativeIdentifier {
        case "com.apple.menuextra.battery": return .battery
        case "com.apple.menuextra.bluetooth": return .bluetooth
        case "com.apple.menuextra.wifi", "com.apple.menuextra.airport": return .network
        case "com.apple.menuextra.sound", "com.apple.menuextra.volume": return .volume
        default: return nil
        }
    }

    var isNativeClock: Bool { nativeIdentifier == Self.clockIdentifier && Self.appleIdentifier(in: preferenceID) == Self.clockIdentifier }

    static func artwork(in items: [Self], matching predicate: (Self) -> Bool) -> Self? {
        let matches = items.filter(predicate)
        guard matches.count == 1, matches[0].glyph != nil else { return nil }
        return matches[0]
    }

    func matches(_ other: Self) -> Bool {
        frame == other.frame && captureBounds == other.captureBounds && hasSameIdentity(as: other)
    }

    func hasSameIdentity(as other: Self) -> Bool {
        guard owner == other.owner, ownerBundleIdentifier == other.ownerBundleIdentifier,
              nativeIdentifier == other.nativeIdentifier, CFEqual(slot, other.slot) else { return false }
        switch (target, other.target) {
        case (nil, nil): return label == other.label
        case let (left?, right?): return left.owner == right.owner && CFEqual(left.element, right.element)
        default: return false
        }
    }

    func hasSameStableIdentifier(as other: Self) -> Bool {
        nativeIdentifier != nil && nativeIdentifier == other.nativeIdentifier
            && owner == other.owner && preferenceID == other.preferenceID
    }

    func canActivate(_ other: Self) -> Bool {
        id == other.id && identifierForAction == other.identifierForAction && hasSameIdentity(as: other)
    }

    func hasSameTarget(as other: Self) -> Bool {
        owner == other.owner && nativeIdentifier == other.nativeIdentifier && matchesTarget(other.target)
    }

    func matchesTarget(_ candidate: NativeMenuMirrorTarget?) -> Bool {
        guard let target, let candidate else { return false }
        return target.owner == candidate.owner && CFEqual(target.element, candidate.element)
    }

    @MainActor func icon() -> NSImage? {
        guard let glyph = presentationGlyph else {
            return SystemControlImages.statusImage(symbol: systemControl?.symbol ?? "menubar.rectangle")
        }
        let image = NSImage(cgImage: glyph.artworkImage, size: CGSize(width: glyph.artworkWidth, height: glyph.size.height))
        image.isTemplate = false
        return image
    }
}

enum NativeMenuMirrorDiscovery {
    struct Inventory: Sendable {
        let band: CGRect
        let items: [NativeMenuMirrorItem]
        let unresolvedSlots: [NativeMenuMirrorItem]

        func hasClearCrop(for item: NativeMenuMirrorItem) -> Bool {
            !items.contains { $0.id != item.id && $0.frame.intersects(item.captureBounds) }
                && !unresolvedSlots.contains { !$0.frame.isEmpty && $0.frame.intersects(item.captureBounds) }
        }

        init(band: CGRect, items: [NativeMenuMirrorItem], unresolvedSlots: [NativeMenuMirrorItem]) {
            self.band = band
            self.unresolvedSlots = unresolvedSlots
            let all = items + unresolvedSlots
            self.items = items.map { item in
                var captured = item
                captured.identifierForAction = nil
                if let identifier = item.nativeIdentifier, let owner = item.owner,
                   !all.contains(where: {
                       $0.id != item.id && ($0.owner == owner || $0.owner == nil) &&
                           ($0.nativeIdentifier == identifier || $0.nativeIdentifier == nil)
                   }) {
                    captured.identifierForAction = identifier
                }
                return captured
            }
        }
    }

    static func inventory(agentPID: pid_t, row: CGRect, stationaryRow: CGRect? = nil) -> Inventory? {
        guard AXIsProcessTrusted(), !row.isNull else { return nil }
        let bands = stationaryRow == row ? [row] : [row] + (stationaryRow.map { [$0] } ?? [])
        let bars = windows(agentPID: agentPID).compactMap { window -> (AXUIElement, CGRect)? in
            guard let bounds = ZoneTabMenuBarGeometry.frame(of: window) else { return nil }
            let candidates = bands.filter { $0.contains(CGPoint(x: bounds.midX, y: bounds.midY)) }
            let aligned = candidates.filter { abs($0.minY - bounds.minY) <= 1 }
            guard let band = (aligned.count == 1 ? aligned.first : nil) ?? (candidates.count == 1 ? candidates.first : nil)
            else { return nil }
            return (window, band)
        }
        guard bars.count == 1, let (bar, band) = bars.first,
              let slots = commandAttribute(bar, kAXChildrenAttribute) as? [AXUIElement], !slots.isEmpty else { return nil }
        var items: [NativeMenuMirrorItem] = []
        var unresolved: [NativeMenuMirrorItem] = []
        for slot in slots {
            // Unknown geometry could cover any slot. A confirmed zero-sized wrapper contributes no pixels.
            guard let bounds = ZoneTabMenuBarGeometry.frame(of: slot, allowingEmpty: true) else { return nil }
            let target = itemTarget(in: slot, depth: 0)
            let element = target?.element ?? slot
            let identifier = identifier(of: element) ?? identifier(of: slot)
            let owner = if let target, identifier != nil || target.owner != agentPID { target.owner }
                else { foreignOwner(in: slot, agentPID: agentPID, depth: 0) ?? target?.owner }
            if owner == ProcessInfo.processInfo.processIdentifier { continue }
            let application = owner.flatMap { NSRunningApplication(processIdentifier: $0) }
            let label = (identifier == nil && owner != agentPID ? application?.localizedName : nil)
                ?? label(of: element) ?? application?.localizedName ?? "Native menu item"
            let bundle = application?.bundleIdentifier
            let key = [bundle ?? "MenuBarAgent", identifier ?? label].joined(separator: "|")
            var crop: CGRect?
            if let target {
                if let targetFrame = ZoneTabMenuBarGeometry.frame(of: target.element),
                   bounds.insetBy(dx: -1, dy: -1).contains(targetFrame) {
                    let intersection = bounds.intersection(targetFrame)
                    if intersection.width >= 8 && intersection.height >= 8 { crop = intersection }
                }
                if crop == nil && stationaryRow != nil { crop = .null }
            }
            let item = NativeMenuMirrorItem(id: UUID(), slot: slot, frame: bounds, target: target, owner: owner,
                                             label: label, preferenceID: key, nativeIdentifier: identifier,
                                             ownerBundleIdentifier: owner == agentPID ? nil : bundle,
                                             nativeCaptureBounds: crop)
            if bounds.isEmpty || !band.insetBy(dx: -1, dy: -1).contains(bounds) {
                unresolved.append(item)
            } else {
                items.append(item)
            }
        }
        return Inventory(band: band, items: items.sorted { $0.frame.minX < $1.frame.minX }, unresolvedSlots: unresolved)
    }

    static func liveTarget(for item: NativeMenuMirrorItem, agentPID: pid_t) -> NativeMenuMirrorTarget? {
        if let bundle = item.ownerBundleIdentifier, let owner = item.owner {
            guard NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == bundle else { return nil }
            if owner != agentPID, let previous = item.target, previous.owner == owner,
               let app = applicationActions(owner: owner),
               let exact = NativeMenuMirrorTarget.applicationMatch(for: previous, identifier: nil,
                   among: app) { return exact }
        }
        let bars = windows(agentPID: agentPID)
        let slotLists = bars.compactMap { commandAttribute($0, kAXChildrenAttribute) as? [AXUIElement] }
        let completeInventory = slotLists.count == bars.count
        var elements: [AXUIElement] = []
        for element in slotLists.joined() where !elements.contains(where: { CFEqual($0, element) }) {
            elements.append(element)
        }
        let slots = elements.map { (element: $0, target: itemTarget(in: $0, depth: 0)) }
        // MenuBarAgent may reuse a wrapper for a different control, including a sibling from the same app.
        let exact = slots.filter { item.matchesTarget($0.target) }
        let candidates = if !exact.isEmpty { exact } else {
            slots.filter { slot in
                guard completeInventory, let identifier = item.identifierForAction, let expectedOwner = item.owner else { return false }
                let owner = slot.target?.owner ?? foreignOwner(in: slot.element, agentPID: agentPID, depth: 0)
                return owner == expectedOwner
                    && (slot.target.flatMap { Self.identifier(of: $0.element) } ?? Self.identifier(of: slot.element)) == identifier
            }
        }
        guard candidates.count == 1, let slot = candidates.first else { return nil }
        if let owner = foreignOwner(in: slot.element, agentPID: agentPID, depth: 0),
           owner == item.owner, owner != ProcessInfo.processInfo.processIdentifier,
           let bundle = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier,
           item.ownerBundleIdentifier == nil || item.ownerBundleIdentifier == bundle,
           let app = applicationActions(owner: owner) {
            if let original = NativeMenuMirrorTarget.applicationMatch(for: slot.target, identifier: item.identifierForAction,
                among: app) { return original }
        }
        guard let target = slot.target, target.owner != ProcessInfo.processInfo.processIdentifier,
              target.owner == item.owner || item.matchesTarget(target) else { return nil }
        return target
    }

    static func applicationActions(owner: pid_t) -> [(NativeMenuMirrorTarget, String?)]? {
        guard let extras = commandAttribute(AXUIElementCreateApplication(owner), "AXExtrasMenuBar"),
              CFGetTypeID(extras) == AXUIElementGetTypeID(),
              let children = commandAttribute(extras as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        let owned = children.compactMap { itemTarget(in: $0, depth: 0) }.filter { $0.owner == owner }
        return owned.map { ($0, identifier(of: $0.element)) }
    }

    private static func identifier(of element: AXUIElement) -> String? {
        (commandAttribute(element, kAXIdentifierAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func windows(agentPID: pid_t) -> [AXUIElement] {
        commandAttribute(AXUIElementCreateApplication(agentPID), kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    static func itemTarget(in element: AXUIElement, depth: Int) -> NativeMenuMirrorTarget? {
        guard depth < 5 else { return nil }
        return AXThreadAccess.perform(for: element) {
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner > 0 else { return nil }
            let role = commandAttribute(element, kAXRoleAttribute) as? String
            if role == kAXMenuBarItemRole || role == kAXButtonRole || role == kAXMenuButtonRole || role == kAXPopUpButtonRole {
                var actions: CFArray?
                if AXUIElementCopyActionNames(element, &actions) == .success,
                   let names = actions as? [String],
                   let action = [kAXPressAction, kAXShowMenuAction, kAXPickAction].first(where: names.contains) {
                    return NativeMenuMirrorTarget(element: element, owner: owner, action: action)
                }
            }
            // Never walk into the item's submenu and mistake a command for the status item itself.
            guard role == kAXGroupRole || role == nil else { return nil }
            let children = commandAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            let targets = children.compactMap { itemTarget(in: $0, depth: depth + 1) }
            return targets.count == 1 ? targets.first : nil
        }
    }

    static func foreignOwner(in element: AXUIElement, agentPID: pid_t, depth: Int) -> pid_t? {
        guard depth < 5 else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner > 0 else { return nil }
        if owner != agentPID { return owner }
        let children = commandAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        let owners = Set(children.compactMap { foreignOwner(in: $0, agentPID: agentPID, depth: depth + 1) })
        return owners.count == 1 ? owners.first : nil
    }

    private static func label(of element: AXUIElement) -> String? {
        AXThreadAccess.perform(for: element) {
            for name in [kAXDescriptionAttribute, kAXTitleAttribute] {
                if let text = commandAttribute(element, name) as? String, !text.isEmpty {
                    return String(text.prefix(120))
                }
            }
            return nil
        }
    }
}
