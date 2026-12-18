import AppKit
import SwiftUI

final class ZoneTabHostingView: NSHostingView<ZoneTabStripView> {
    private(set) var layoutPassCount = 0
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    static func isStripControl(_ view: NSView) -> Bool {
        view is ZoneTabNativeButton || view is SystemControlNativeButton || view is ZoneTabClockField || view is NativeMenuMirrorButton
    }

    func isInsideMenuBarGap(_ view: NSView) -> Bool {
        guard rootView.snapshot.menuBarGap != nil else { return true }
        let frame = view.convert(view.bounds, to: self)
        return frame.width > 0 && frame.minX >= bounds.minX && frame.maxX <= bounds.maxX
            && view.visibleRect.width >= view.bounds.width && !view.isHiddenOrHasHiddenAncestor
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let snapshot = rootView.snapshot
        guard !snapshot.yieldsToNativeMenu else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local), local.y >= snapshot.topInputOutset else { return nil }
        func control(at point: NSPoint) -> NSView? {
            var ancestor = super.hitTest(point)
            while let view = ancestor, view !== self {
                if Self.isStripControl(view) { return isInsideMenuBarGap(view) ? view : nil }
                ancestor = view.superview
            }
            return nil
        }
        if let direct = control(at: point) { return direct }
        if snapshot.part == .menuBarTabs {
            // SwiftUI can briefly return the scroll background after a clip-view bounds change.
            // Read the current visible buttons so the edge and center resolve the same assignment.
            let center = snapshot.layout.stripFrame.midY - snapshot.panelFrame().minY
            let projected = CGPoint(x: local.x, y: snapshot.menuBarGap == nil ? center : local.y)
            func visibleTab(in view: NSView) -> ZoneTabNativeButton? {
                guard !view.isHidden else { return nil }
                if let button = view as? ZoneTabNativeButton {
                    let inside = button.visibleRect.contains(button.convert(projected, from: self))
                    return inside && isInsideMenuBarGap(button) ? button : nil
                }
                for child in view.subviews.reversed() {
                    if let tab = visibleTab(in: child) { return tab }
                }
                return nil
            }
            if let tab = visibleTab(in: self) { return tab }
        }
        guard snapshot.menuBarGap == nil, let hit = super.hitTest(point) else { return nil }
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
    var stripHost: NSHostingView<ZoneTabStripView>? {
        contentView as? NSHostingView<ZoneTabStripView>
    }

    func clickableControls<Control: NSView>(of type: Control.Type) -> [Control] {
        guard isVisible, !ignoresMouseEvents, let host = stripHost as? ZoneTabHostingView,
              !host.rootView.snapshot.duplicatesPrimaryInput else { return [] }
        func controls(in view: NSView) -> [Control] {
            guard !view.isHidden else { return [] }
            if let control = view as? Control { return host.isInsideMenuBarGap(control) ? [control] : [] }
            return view.subviews.flatMap(controls)
        }
        return controls(in: host)
    }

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
        guard let host = stripHost else { return nil }
        let snapshot = host.rootView.snapshot
        guard snapshot.part != .backing, snapshot.menuBarGap == nil else { return nil }
        let footprint = snapshot.panelFrame()
        let strip = snapshot.layout.stripFrame.offsetBy(dx: -footprint.minX, dy: -footprint.minY)
        let localPoint = host.convert(point, from: nil)
        guard strip.contains(localPoint) else { return nil }
        // Child controls own their menus. Empty scroll-view space and zone icons use the shared menu.
        var hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        while let view = hit {
            if ZoneTabHostingView.isStripControl(view) { return nil }
            if view === host { break }
            hit = view.superview
        }
        return makeBackgroundMenu()
    }
}

@MainActor enum ZoneTabMenuPresentation {
    static func popUp(_ menu: NSMenu, at screenPoint: CGPoint) {
        NSApp.preventWindowOrdering()
        // A view-relative popup lets AppKit raise its full backing panel along with the menu.
        menu.popUp(positioning: nil, at: screenPoint, in: nil)
    }
}
