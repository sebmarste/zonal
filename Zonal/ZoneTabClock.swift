import AppKit
import SwiftUI

// Absorb clock clicks without asking the non-activating panel for keyboard focus.
final class ZoneTabClockField: NSTextField {
    var press: ((CGRect) -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }
    override func mouseDown(with event: NSEvent) { _ = accessibilityPerformPress() }
    override func accessibilityPerformPress() -> Bool {
        NSApp.preventWindowOrdering()
        guard let window, let press else { return false }
        press(window.convertToScreen(convert(bounds, to: nil)))
        return true
    }
    override func rightMouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
    override func otherMouseDown(with event: NSEvent) { NSApp.preventWindowOrdering() }
}

struct ZoneTabClockLabel: NSViewRepresentable {
    @Environment(\.nativeMenuPalette) private var palette
    var date: Date
    var stacked = false
    var compact = false
    var press: ((CGRect) -> Void)? = nil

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

    func makeNSView(context: Context) -> ZoneTabClockField {
        let label = ZoneTabClockField(labelWithString: "")
        label.font = SystemControlImages.font
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setAccessibilityIdentifier("main-stack-clock")
        return label
    }

    func updateNSView(_ label: ZoneTabClockField, context: Context) {
        label.press = press
        label.setAccessibilityRole(press == nil ? .staticText : .button)
        label.textColor = palette?.foreground ?? .labelColor
        label.maximumNumberOfLines = stacked ? 2 : 1
        label.usesSingleLineMode = !stacked
        label.stringValue = Self.text(for: date, stacked: stacked, compact: compact)
        label.setAccessibilityLabel("Date and time")
        label.setAccessibilityValue(label.stringValue)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ZoneTabClockField, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}
