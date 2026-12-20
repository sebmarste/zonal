import AppKit
import ApplicationServices
import SwiftUI

extension NativeMenuMirrorDiscovery {
    enum MenuRead: Sendable {
        case available(LocalMenu)
        case missingChildren
        case showMenu
        case native

        var local: LocalMenu? {
            if case .available(let menu) = self { return menu }
            return nil
        }
    }

    struct LocalMenu: @unchecked Sendable {
        enum Mark: Equatable {
            case off, checked, mixed

            init?(_ character: String) {
                switch character {
                case "": self = .off
                case "✓", "✔": self = .checked
                case "−", "–", "-": self = .mixed
                default: return nil // Custom marks need the application's own menu.
                }
            }
        }

        struct Row: @unchecked Sendable {
            let element: AXUIElement
            let title: String?
            let action: String?
            var mark: Mark = .off

            func matches(_ current: Self) -> Bool {
                CFEqual(element, current.element) && title == current.title && action == current.action && mark == current.mark
            }
        }

        let rows: [Row]

        @MainActor func makeMenu(select: @escaping (Int) -> Void) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, row) in rows.enumerated() {
                if let title = row.title {
                    let entry = StatusOverflowMenuItem(title: title) { select(index) }
                    entry.isEnabled = row.action != nil
                    switch row.mark {
                    case .off: entry.state = .off
                    case .checked: entry.state = .on
                    case .mixed: entry.state = .mixed
                    }
                    menu.addItem(entry)
                } else {
                    menu.addItem(.separator())
                }
            }
            return menu
        }
    }

    static func activate(_ item: NativeMenuMirrorItem, agentPID: pid_t, preferShowMenu: Bool = false)
        -> (result: AXError?, route: String, mayClickNative: Bool) {
        guard AXIsProcessTrusted(), let match = liveTarget(for: item, agentPID: agentPID) else {
            return (nil, "no target", false)
        }
        // A prewarmed menu may have changed. Recheck the exact app-owned control
        // at click time and never send a second command after AXShowMenu.
        if preferShowMenu, match.owner != agentPID, match.owner == item.owner,
           actionNames(of: match.element).contains(kAXShowMenuAction) {
            let show = NativeMenuMirrorTarget(element: match.element, owner: match.owner, action: kAXShowMenuAction)
            return (perform(show), "app show menu", false)
        }
        let result = perform(match)
        guard permitsAlternateAction(after: result),
              let alternate = alternateTarget(for: item, agentPID: agentPID, after: match) else {
            return (result, "original", false)
        }
        let route = alternate.owner == agentPID ? "MenuBarAgent slot" : "app show menu"
        let fallback = perform(alternate)
        return (fallback, "\(route) after \(result?.rawValue.description ?? "unavailable")",
                permitsAlternateAction(after: fallback))
    }

    static func permitsAlternateAction(after result: AXError?) -> Bool {
        result == .attributeUnsupported || result == .actionUnsupported
    }

    private static func alternateTarget(for item: NativeMenuMirrorItem, agentPID: pid_t,
                                        after first: NativeMenuMirrorTarget) -> NativeMenuMirrorTarget? {
        guard let owner = item.owner, let slot = currentSlot(for: item, agentPID: agentPID) else { return nil }
        var slotPID: pid_t = 0
        if AXUIElementGetPid(slot, &slotPID) == .success, slotPID == agentPID,
           !CFEqual(slot, first.element), actionNames(of: slot).contains(kAXPressAction) {
            return NativeMenuMirrorTarget(element: slot, owner: agentPID, action: kAXPressAction)
        }
        guard let current = itemTarget(in: slot, depth: 0), current.owner == owner,
              CFEqual(current.element, first.element), first.action != kAXShowMenuAction,
              actionNames(of: current.element).contains(kAXShowMenuAction) else { return nil }
        return NativeMenuMirrorTarget(element: current.element, owner: owner, action: kAXShowMenuAction)
    }

    private static func currentSlot(for item: NativeMenuMirrorItem, agentPID: pid_t) -> AXUIElement? {
        guard let owner = item.owner, owner != agentPID, let bundle = item.ownerBundleIdentifier,
              NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == bundle else { return nil }
        let bars = windows(agentPID: agentPID)
        let children = bars.compactMap { commandAttribute($0, kAXChildrenAttribute) as? [AXUIElement] }
        guard children.count == bars.count else { return nil }
        let matches = children.joined().filter { CFEqual($0, item.slot) }
        guard matches.count == 1, let slot = matches.first,
              foreignOwner(in: slot, agentPID: agentPID, depth: 0) == owner,
              item.matchesTarget(itemTarget(in: slot, depth: 0)) else { return nil }
        return slot
    }

    static func verifiedClickPoint(for item: NativeMenuMirrorItem, agentPID: pid_t) -> CGPoint? {
        guard CGPreflightPostEventAccess(), let slot = currentSlot(for: item, agentPID: agentPID),
              let target = itemTarget(in: slot, depth: 0), target.owner == item.owner,
              item.matchesTarget(target), commandAttribute(target.element, kAXEnabledAttribute) as? Bool != false,
              let slotFrame = ZoneTabMenuBarGeometry.frame(of: slot),
              let targetFrame = ZoneTabMenuBarGeometry.frame(of: target.element) else { return nil }
        let overlap = slotFrame.intersection(targetFrame)
        guard overlap.width >= 4, overlap.height >= 4 else { return nil }
        let point = CGPoint(x: overlap.midX, y: overlap.midY)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit, CFEqual(hit, target.element) || CFEqual(hit, slot) else { return nil }
        return point
    }

    private static func actionNames(of element: AXUIElement) -> [String] {
        AXUIElementSetMessagingTimeout(element, 0.15)
        var values: CFArray?
        guard AXUIElementCopyActionNames(element, &values) == .success else { return [] }
        return values as? [String] ?? []
    }

    static func localMenu(for item: NativeMenuMirrorItem, agentPID: pid_t) -> LocalMenu? {
        readMenu(for: item, agentPID: agentPID).local
    }

    static func readMenu(for item: NativeMenuMirrorItem, agentPID: pid_t) -> MenuRead {
        let start = ProcessInfo.processInfo.systemUptime
        defer { ZonalPerformance.shared.record("menu.read", pid: item.owner, duration: ProcessInfo.processInfo.systemUptime - start) }
        guard AXIsProcessTrusted(), let bundle = item.ownerBundleIdentifier, !bundle.hasPrefix("com.apple."),
              let target = liveTarget(for: item, agentPID: agentPID), target.owner != agentPID,
              NSRunningApplication(processIdentifier: target.owner)?.bundleIdentifier == bundle else { return .native }
        func missing() -> MenuRead {
            actionNames(of: target.element).contains(kAXShowMenuAction) ? .showMenu : .missingChildren
        }
        guard let children = menuChildren(of: target.element, limit: 1) else { return missing() }
        guard children.count == 1, let menu = children.first,
              commandAttribute(menu, kAXRoleAttribute) as? String == kAXMenuRole else { return .native }
        guard let elements = menuChildren(of: menu, limit: 30) else { return missing() }
        guard let local = parseMenu(elements) else { return .native }
        return .available(local)
    }

    // Some AX providers expose the array through the indexed API only. Never
    // present a prefix of a changing menu as if it were the entire menu.
    private static func menuChildren(of element: AXUIElement, limit: Int) -> [AXUIElement]? {
        if let values = commandAttribute(element, kAXChildrenAttribute) as? [AXUIElement], !values.isEmpty {
            return values
        }
        return completeChildren(limit: limit, count: {
            var count: CFIndex = 0
            return AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) == .success
                ? count : nil
        }, read: { count in
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, count, &values) == .success
            else { return nil }
            return values as? [AXUIElement]
        })
    }

    static func completeChildren(limit: Int, count: () -> Int?, read: (Int) -> [AXUIElement]?) -> [AXUIElement]? {
        guard !Task.isCancelled, let expected = count(), expected > 0, expected <= limit,
              let values = read(expected), values.count == expected, !Task.isCancelled,
              count() == expected else { return nil }
        return values
    }

    // An indexed-only submenu must never become a clickable leaf. Treat a
    // failed read as unknown and let the original app present the entire menu.
    static func isLeaf(children: AXError, directCount: Int?, indexed: AXError, indexedCount: Int) -> Bool {
        switch children {
        case .success: guard directCount == 0 else { return false }
        case .noValue, .attributeUnsupported: break
        default: return false
        }
        switch indexed {
        case .success: return indexedCount == 0
        case .noValue, .attributeUnsupported: return true
        default: return false
        }
    }

    private static func leafMark(_ element: AXUIElement) -> LocalMenu.Mark? {
        var children: CFTypeRef?
        var count = 0
        let direct = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        let indexed = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
        guard isLeaf(children: direct, directCount: (children as? [AXUIElement])?.count,
                     indexed: indexed, indexedCount: count) else { return nil }
        var mark: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXMenuItemMarkCharAttribute as CFString, &mark) {
        case .success: return (mark as? String).flatMap(LocalMenu.Mark.init)
        case .noValue, .attributeUnsupported: return .off
        default: return nil
        }
    }

    private static func parseMenu(_ elements: [AXUIElement]) -> LocalMenu? {
        guard elements.count <= 30 else { return nil }
        var rows: [LocalMenu.Row] = []
        for element in elements {
            guard !Task.isCancelled, commandAttribute(element, kAXRoleAttribute) as? String == kAXMenuItemRole else { return nil }
            let title = commandAttribute(element, kAXTitleAttribute) as? String ?? ""
            guard let mark = leafMark(element) else { return nil }
            var actions: CFArray?
            let actionRead = AXUIElementCopyActionNames(element, &actions)
            guard actionRead == .success || (title.isEmpty && actionRead == .actionUnsupported) else { return nil }
            let names = actions as? [String] ?? []
            if title.isEmpty {
                guard names.isEmpty, mark == .off else { return nil }
                rows.append(.init(element: element, title: nil, action: nil))
            } else {
                let action = [kAXPickAction, kAXPressAction].first(where: names.contains)
                guard let enabled = commandAttribute(element, kAXEnabledAttribute) as? Bool,
                      !enabled || action != nil else { return nil }
                rows.append(.init(element: element, title: title, action: enabled ? action : nil, mark: mark))
            }
        }
        return rows.contains { $0.action != nil } ? LocalMenu(rows: rows) : nil
    }

    static func select(_ row: LocalMenu.Row, in item: NativeMenuMirrorItem, agentPID: pid_t) -> AXError? {
        guard let action = row.action, row.title != nil,
              let current = localMenu(for: item, agentPID: agentPID) else { return nil }
        let matches = current.rows.filter(row.matches)
        var owner: pid_t = 0
        guard matches.count == 1, AXUIElementGetPid(row.element, &owner) == .success, owner > 0 else { return nil }
        return perform(.init(element: row.element, owner: owner, action: action))
    }

    private static func perform(_ match: NativeMenuMirrorTarget) -> AXError? {
        return AXThreadAccess.perform(for: match.element) {
            AXUIElementSetMessagingTimeout(match.element, 0.75)
            var enabled: CFTypeRef?
            switch AXUIElementCopyAttributeValue(match.element, kAXEnabledAttribute as CFString, &enabled) {
            case .success: guard enabled as? Bool == true else { return nil }
            case .attributeUnsupported, .noValue: break
            default: return nil
            }
            guard !Task.isCancelled else { return nil }
            return AXUIElementPerformAction(match.element, match.action as CFString)
        }
    }
}

@MainActor final class NativeMenuNotice {
    private(set) var panel: NSPanel?
    private var dismissal: DispatchWorkItem?

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func show(_ message: String, at anchor: CGRect) {
        hide()
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) else { return }
        let visible = screen.visibleFrame
        let size = CGSize(width: min(320, visible.width - 2 * SystemControlPanelGeometry.outset), height: 50)
        guard size.width > 0 else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle]
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let view = HStack(spacing: 10) {
            Image(systemName: "menubar.rectangle").foregroundStyle(.secondary)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .frame(width: size.width, height: size.height)
        .background(shape.fill(.regularMaterial).shadow(color: .black.opacity(0.18), radius: 8, y: 3))
        .padding(SystemControlPanelGeometry.outset)
        panel.contentView = NSHostingView(rootView: view)
        panel.setFrame(SystemControlPanelGeometry.frame(anchor: anchor, surfaceSize: size, visible: visible), display: true)
        panel.orderFrontRegardless()
        self.panel = panel
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}
