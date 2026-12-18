import AppKit
import SwiftUI

struct ZoneTabButton: NSViewRepresentable {
    @Environment(\.nativeMenuPalette) private var palette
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
        if let cell = button.cell as? ZoneTabButtonCell, cell.foreground != palette?.foreground {
            cell.foreground = palette?.foreground
            button.needsDisplay = true
        }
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
    var foreground: NSColor?

    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        let adjustment: CGFloat = usesNotchLayout ? (controlView.isFlipped ? -0.75 : 0.75) : 0
        let textFrame = CGRect(x: controlView.bounds.minX + 30, y: frame.minY + adjustment,
                               width: max(0, controlView.bounds.width - 36), height: frame.height)
        guard let foreground, title.length > 0 else { return super.drawTitle(title, withFrame: textFrame, in: controlView) }
        let colored = NSMutableAttributedString(attributedString: title)
        colored.addAttribute(.foregroundColor, value: foreground, range: NSRange(location: 0, length: title.length))
        return super.drawTitle(colored, withFrame: textFrame, in: controlView)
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
