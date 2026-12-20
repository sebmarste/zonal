import SwiftUI

struct NativeMenuContent<Content: View>: View {
    @ObservedObject var mirror: NativeMenuMirror
    let content: (NativeMenuMirror) -> Content

    var body: some View {
        content(mirror)
    }
}

struct NativeMenuMirrorStrip: View {
    static let itemSpacing: CGFloat = 20

    enum Entry: Identifiable, Hashable {
        case mirror(UUID), control(SystemControlItem), clock(UUID)
        var id: Self { self }
    }

    @ObservedObject var mirror: NativeMenuMirror
    @ObservedObject private var monitor = SystemControlMonitor.shared
    @Environment(\.zoneTabMenuBarGap) private var menuBarGap
    var display: CGRect
    var availableWidth: CGFloat
    var liveClock: Bool
    var liveControls: [SystemControlItem]
    var preferences: [NativeMenuItemPreference]
    var profileID: String
    var overflowOnly = false
    var nativeClock: NativeMenuMirrorItem? = nil
    var compactClock = false
    var overflowDate: Date?

    var body: some View {
        let captured = mirror.items[display] ?? []
        let settings = mirror.effectivePreferences(preferences, profileID: profileID)
        let ordered = NativeMenuMirror.orderedItems(captured, preferences: settings)
        let controls = liveControls.filter { control in
            if captured.contains(where: { $0.systemControl == control }) {
                return ordered.contains { $0.systemControl == control }
            }
            return !NativeMenuMirrorItem.hidesFallback(settings) { NativeMenuMirrorItem.systemControl(for: $0) == control }
        }
        let controlSlots = Dictionary(uniqueKeysWithValues: controls.compactMap { control -> (SystemControlItem, NativeMenuMirrorItem)? in
            let matches = ordered.filter { $0.systemControl == control }
            return matches.count == 1 ? (control, matches[0]) : nil
        })
        let artwork = controlSlots.filter { $0.value.glyph != nil }
        let items = ordered.filter {
            !(liveClock && $0.isNativeClock)
                && !($0.systemControl.map(controls.contains) ?? false)
        }
        let controlWidth: (SystemControlItem) -> CGFloat = {
            SystemControlStrip.mirroredWidth(for: $0, artwork: artwork[$0], monitor: monitor)
        }
        let entries = Self.orderedEntries(ordered: ordered, mirrors: items, controls: controls,
                                          artwork: controlSlots.mapValues(\.id), clock: nativeClock?.id)
        let candidates = entries.filter { $0 != nativeClock.map { .clock($0.id) } }
        let widths = candidates.map { entry -> CGFloat in
            switch entry {
            case .control(let control): return controlWidth(control)
            case .mirror(let id):
                guard let item = items.first(where: { $0.id == id }) else { return .infinity }
                if item.isNativeClock {
                    let text = ZoneTabClockLabel.text(for: Date()) as NSString
                    return text.size(withAttributes: [.font: SystemControlImages.font]).width + 6
                }
                return item.buttonWidth
            case .clock: return 0
            }
        }
        let overflowWidth = SystemControlLayout.overflowWidth
        let fitting = overflowOnly ? (visible: Set<Int>(), showsOverflow: !widths.isEmpty)
            : Self.fitting(widths: widths, available: availableWidth, hasClock: nativeClock != nil,
                           overflowWidth: overflowWidth, reserveOverflow: overflowDate != nil)
        let shown = Set(fitting.visible.map { candidates[$0] })
        let overflowControls = candidates.compactMap { entry -> SystemControlItem? in
            guard case .control(let item) = entry, !shown.contains(entry) else { return nil }
            return item
        }
        let overflowItems = items.filter { !shown.contains(.mirror($0.id)) }
        let visible = entries.filter { shown.contains($0) || $0 == nativeClock.map { .clock($0.id) } }
        HStack(spacing: Self.itemSpacing) {
            ForEach(visible) { entry in
                switch entry {
                case .mirror(let id):
                    if let item = items.first(where: { $0.id == id }) { mirrorButton(item) }
                case .control(let item):
                    SystemControlStrip(items: [item], availableWidth: controlWidth(item),
                                       vertical: false, nativeArtwork: artwork)
                case .clock:
                    if let nativeClock { mirrorButton(nativeClock) }
                }
            }
            if fitting.showsOverflow {
                SystemControlButton(symbol: "ellipsis", label: "More status items", battery: nil,
                                    width: overflowWidth, tooltip: "More status items", items: overflowControls,
                                    mirroredOverflow: overflowItems.map { item in
                                        let label = item.isNativeClock ? ZoneTabClockLabel.text(for: Date()) : item.label
                                        return (label, { mirror.activate(item, anchor: $0) })
                                    },
                                    overflowDate: overflowDate)
                    .modifier(ZoneTabMenuGapVisibility(gap: menuBarGap))
            }
        }
        .fixedSize()
    }

    @ViewBuilder private func mirrorButton(_ item: NativeMenuMirrorItem) -> some View {
        Group {
            if item.isNativeClock {
                TimelineView(.everyMinute) { context in
                    ZoneTabClockLabel(date: context.date, compact: compactClock, press: { mirror.activate(item, anchor: $0) })
                        .fixedSize()
                        .frame(height: ZoneTabLayout.menuBarRowHeight)
                }
            } else {
                NativeMenuMirrorControl(item: item) { mirror.activate(item, anchor: $0) }
                    .onHover { if $0 { mirror.prepareMenu(for: item) } }
            }
        }
        .modifier(ZoneTabMenuGapVisibility(gap: menuBarGap))
    }

    static func orderedEntries(ordered: [NativeMenuMirrorItem], mirrors: [NativeMenuMirrorItem],
                               controls: [SystemControlItem], artwork: [SystemControlItem: UUID], clock: UUID?) -> [Entry] {
        let visibleMirrors = Set(mirrors.map(\.id))
        var entries = ordered.compactMap { item -> Entry? in
            if item.id == clock { return .clock(item.id) }
            if let control = item.systemControl, controls.contains(control), artwork[control] == item.id {
                return .control(control)
            }
            return visibleMirrors.contains(item.id) ? .mirror(item.id) : nil
        }
        let generated = controls.filter { artwork[$0] == nil }.map(Entry.control)
        let clockIndex = clock.flatMap { entries.firstIndex(of: .clock($0)) }
        entries.insert(contentsOf: generated, at: clockIndex ?? entries.endIndex)
        return entries
    }

    static func fitting(widths: [CGFloat], available: CGFloat, hasClock: Bool = false,
                        overflowWidth: CGFloat = SystemControlLayout.overflowWidth, reserveOverflow: Bool = false)
        -> (visible: Set<Int>, showsOverflow: Bool) {
        // Charge one gap per item and credit the first gap when the clock is absent.
        var space = max(0, available) + (hasClock ? 0 : itemSpacing)
        let allWidth = widths.reduce(0) { $0 + $1 + itemSpacing }
        if !reserveOverflow && allWidth <= space {
            return (Set(widths.indices), false)
        }
        let overflowCost = overflowWidth + itemSpacing
        let hasOverflow = space >= overflowCost
        if hasOverflow { space -= overflowCost }
        var visible = Set<Int>()
        for (index, width) in widths.enumerated() where width + itemSpacing <= space {
            visible.insert(index)
            space -= width + itemSpacing
        }
        return (visible, hasOverflow)
    }
}

struct NativeMenuMirrorControl: NSViewRepresentable {
    @Environment(\.nativeMenuPalette) private var palette
    var item: NativeMenuMirrorItem
    var action: (CGRect) -> Void

    func makeNSView(context: Context) -> NativeMenuMirrorButton {
        let button = NativeMenuMirrorButton()
        button.cell = SystemControlButtonCell()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.contentTintColor = .labelColor
        button.clipsToBounds = true
        return button
    }

    func updateNSView(_ button: NativeMenuMirrorButton, context: Context) {
        button.updateArtwork(item, palette: palette)
        button.toolTip = item.label
        button.setAccessibilityLabel(item.label)
        button.press = action
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeMenuMirrorButton, context: Context) -> CGSize? {
        CGSize(width: item.buttonWidth, height: ZoneTabLayout.menuBarRowHeight)
    }
}

final class NativeMenuMirrorButton: MenuBarArtworkButton {
    var press: ((CGRect) -> Void)?
    private var pressed = false

    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        pressed = true
        highlight(true)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false; highlight(false) }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        _ = accessibilityPerformPress()
    }
    override func accessibilityPerformPress() -> Bool {
        NSApp.preventWindowOrdering()
        guard let window, let press else { return false }
        press(window.convertToScreen(convert(bounds, to: nil)))
        return true
    }
}
