import AppKit
import ApplicationServices

enum MenuBarSampling {
    // Only a strip in the native bar must react to a pointer crossing its top
    // edge within one 40 ms tick. A standalone mirror has no input gaps to yield.
    static func tick(sharesNativeRow: Bool) -> TimeInterval { sharesNativeRow ? 0.04 : 0.12 }
    static let occupiedReadInterval: TimeInterval = 0.12
    static let occupiedLifetime: TimeInterval = 0.4

    static func interval(approaching: Bool, sliding: Bool, nearTop: Bool, visible: Bool) -> TimeInterval {
        if approaching || sliding { return 0.035 }
        return nearTop || visible ? occupiedReadInterval : 0.35
    }
}

struct ZoneTabMenuBarOrdering {
    // macOS 27 draws the desktop menu shade immediately above desktop icons.
    static var wallpaperShadeLevel: Int { Int(CGWindowLevelForKey(.desktopIconWindow)) + 1 }
    static let wallpaperShadeOpacity = 0.18

    func wallpaperShade(on display: CGRect, visible: [ZoneTabVisibleWindow]) -> CGRect? {
        let shades = visible.filter {
            $0.ownerName == "Window Server" && $0.level == Self.wallpaperShadeLevel
                && $0.frame.origin == display.origin && $0.frame.width == display.width
                && (30...160).contains($0.frame.height)
        }
        return shades.count == 1 ? shades.first?.frame : nil
    }

    static var gapLevel: Int {
        max(Int(CGWindowLevelForKey(.mainMenuWindow)), Int(CGWindowLevelForKey(.statusWindow))) + 1
    }

    private func isMenuRow(_ frame: CGRect, on display: CGRect) -> Bool {
        frame.intersection(display).width >= display.width * 0.9
            && frame.height > 0 && frame.height < 100
            && frame.minY <= display.minY + 2 && frame.maxY > display.minY
    }

    func visibleMenuRow(on display: CGRect, visible: [ZoneTabVisibleWindow]) -> CGRect? {
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let rows = visible.filter { $0.level == level && isMenuRow($0.frame, on: display) }
        guard let first = rows.first else { return nil }
        return rows.allSatisfy { $0.frame == first.frame } ? first.frame : .null
    }

    enum Row: Equatable {
        case absent, ambiguous
        case menu(CGRect), status(CGRect)

        var frame: CGRect? {
            switch self {
            case .absent: nil
            case .ambiguous: .null
            case .menu(let frame), .status(let frame): frame
            }
        }
    }

    func row(on display: CGRect, visible: [ZoneTabVisibleWindow]) -> Row {
        let menu = visibleMenuRow(on: display, visible: visible)
        let status = visibleStatusRow(on: display, visible: visible)
        guard menu?.isNull != true, status?.isNull != true else { return .ambiguous }
        if let menu { return .menu(menu) }
        if let status { return .status(status) }
        return .absent
    }

    func visibleStatusRow(on display: CGRect, visible: [ZoneTabVisibleWindow]) -> CGRect? {
        let status = Int(CGWindowLevelForKey(.statusWindow))
        let rows = visible.filter {
            $0.ownerName == "MenuBarAgent" && $0.level == status && isMenuRow($0.frame, on: display)
        }
        guard let first = rows.first else { return nil }
        return rows.allSatisfy { $0.frame == first.frame } ? first.frame : .null
    }
}

struct ZoneTabMenuBarGeometry: Equatable, Sendable {
    var appPID: pid_t?
    var agentPID: pid_t?
    var rows: [CGRect: CGRect]

    var statusOnly: Set<CGRect> = []

    func hasSameHorizontalLayout(as previous: Self, on display: CGRect) -> Bool {
        guard appPID == previous.appPID, agentPID == previous.agentPID,
              statusOnly.contains(display) == previous.statusOnly.contains(display),
              let row = rows[display], let other = previous.rows[display],
              !row.isNull, !other.isNull else { return false }
        return row.minX == other.minX && row.size == other.size
    }

    static func gaps(in strip: CGRect, occupied: [CGRect]) -> [CGRect] {
        // Reserve the entire column while the native row can slide vertically.
        let blocks = occupied.map(\.integral).filter { $0.minX < strip.maxX && $0.maxX > strip.minX }
            .sorted { $0.minX < $1.minX }
        var x = strip.minX
        var gaps: [CGRect] = []
        for block in blocks {
            if block.minX > x { gaps.append(CGRect(x: x, y: strip.minY, width: block.minX - x, height: strip.height)) }
            x = max(x, block.maxX)
        }
        if x < strip.maxX { gaps.append(CGRect(x: x, y: strip.minY, width: strip.maxX - x, height: strip.height)) }
        return gaps
    }

    enum Failure: String, Error {
        case noAccessibility, unavailableAgent, unreadableStatusItems, unreadableAppMenus, outsideRow
    }
    typealias Readings = [CGRect: Result<[CGRect], Failure>]

    func readOccupiedFrames() -> Readings {
        guard AXIsProcessTrusted() else { return rows.mapValues { _ in .failure(.noAccessibility) } }
        guard let agentPID else { return rows.mapValues { _ in .failure(.unavailableAgent) } }
        let agent = AXUIElementCreateApplication(agentPID)
        guard let windows = commandAttribute(agent, kAXWindowsAttribute) as? [AXUIElement] else {
            return rows.mapValues { _ in .failure(.unavailableAgent) }
        }
        // A status-only layer has no application menus. Never infer their locations on another display.
        let app = appPID.flatMap { pid in
            pid != ProcessInfo.processInfo.processIdentifier && rows.count > statusOnly.count
                ? AXUIElementCreateApplication(pid) : nil
        }
        let appItems = app.flatMap { app -> [CGRect]? in
            guard let bar = commandAttribute(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID()
            else { return nil }
            return Self.itemFrames(in: bar as! AXUIElement)
        }
        let bars = windows.compactMap { element in Self.frame(of: element).map { (element, $0) } }
        var occupied: Readings = rows.mapValues { _ in .failure(.unreadableStatusItems) }
        guard bars.count == windows.count else { return occupied }
        for (display, row) in rows where !row.isNull && abs(row.minY - display.minY) <= 1 {
            let matches = bars.filter { row.contains(CGPoint(x: $0.1.midX, y: $0.1.midY)) }
            guard matches.count == 1, let match = matches.first,
                  let statusItems = Self.itemFrames(in: match.0) else { continue }
            var items = statusItems
            if !statusOnly.contains(display) {
                guard let appItems else {
                    occupied[display] = .failure(.unreadableAppMenus)
                    continue
                }
                items += appItems
            }
            guard items.allSatisfy({ row.insetBy(dx: -1, dy: -1).contains($0) }) else {
                occupied[display] = .failure(.outsideRow)
                continue
            }
            if let point = CGEvent(source: nil)?.location, row.contains(point), !items.contains(where: { $0.contains(point) }) {
                for application in [app, agent].compactMap({ $0 }) {
                    if let frame = Self.hitMenuControl(in: application, at: point),
                       row.insetBy(dx: -1, dy: -1).contains(frame) {
                        items.append(frame)
                    }
                }
            }
            occupied[display] = .success(items.sorted { $0.minX < $1.minX })
        }
        return occupied
    }

    private static func hitMenuControl(in application: AXUIElement, at point: CGPoint) -> CGRect? {
        AXThreadAccess.perform(for: application) {
            AXUIElementSetMessagingTimeout(application, 0.05)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit) == .success,
                  let hit, let role = commandAttribute(hit, kAXRoleAttribute) as? String,
                  [kAXMenuBarItemRole, kAXMenuButtonRole, kAXButtonRole, kAXPopUpButtonRole].contains(role),
                  let bounds = frame(of: hit), bounds.contains(point) else { return nil }
            return bounds
        }
    }

    private static func itemFrames(in element: AXUIElement) -> [CGRect]? {
        guard let children = commandAttribute(element, kAXChildrenAttribute) as? [AXUIElement],
              !children.isEmpty else { return nil }
        let frames = children.compactMap { frame(of: $0, allowingEmpty: true) }
        let visible = frames.filter { !$0.isEmpty }
        return frames.count == children.count && !visible.isEmpty ? visible : nil
    }

    static func frame(of element: AXUIElement, allowingEmpty: Bool = false) -> CGRect? {
        AXThreadAccess.perform(for: element) {
            AXUIElementSetMessagingTimeout(element, 0.1)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, [kAXPositionAttribute, kAXSizeAttribute] as CFArray,
                    .stopOnError, &values) == .success,
                  let attributes = values as? [CFTypeRef], attributes.count == 2,
                  attributes.allSatisfy({ CFGetTypeID($0) == AXValueGetTypeID() }) else { return nil }
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(attributes[0] as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(attributes[1] as! AXValue, .cgSize, &size),
                  origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
                  size.width >= 0, size.height >= 0,
                  allowingEmpty || (size.width > 0 && size.height > 0) else { return nil }
            return CGRect(origin: origin, size: size)
        }
    }
}
