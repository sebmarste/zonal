import ApplicationServices
import Foundation

/// A callback carries an AX element, which can outlive the focus request that produced it.
/// Only a fresh read can distinguish a late callback from a real return to that window.
struct FocusIntentHistory {
    enum Observation: String { case requested, possibleLateEcho, external }
    private struct Entry {
        let element: AXUIElement
        let sent: TimeInterval
        var retired: TimeInterval?
    }
    private var entries: [Entry] = []
    private let lifetime: TimeInterval = 1

    mutating func submit(_ element: AXUIElement, at now: TimeInterval) {
        retire(at: now)
        entries.removeAll { CFEqual($0.element, element) }
        entries.append(Entry(element: element, sent: now))
        if entries.count > 16 { entries.removeFirst() }
    }

    mutating func retire(at now: TimeInterval) {
        prune(at: now)
        if let index = entries.indices.last, entries[index].retired == nil {
            entries[index].retired = now
        }
    }

    mutating func classify(_ element: AXUIElement, at now: TimeInterval) -> Observation {
        prune(at: now)
        guard let entry = entries.last(where: { CFEqual($0.element, element) }) else { return .external }
        return entry.retired == nil ? .requested : .possibleLateEcho
    }

    mutating func observed(_ element: AXUIElement, at now: TimeInterval) -> Observation {
        let result = classify(element, at: now)
        if result == .requested { retire(at: now) }
        return result
    }

    private mutating func prune(at now: TimeInterval) {
        entries.removeAll { now < $0.sent || now - ($0.retired ?? $0.sent) > lifetime }
    }
}

enum WindowQuirkPolicy {
    // Limit exceptions to specific app surfaces. In particular a document with the
    // same title as a video remains manageable at the normal window level.
    static func exclusionReason(bundleIdentifier: String, snapshot: AXWindowSnapshot,
                                level: @autoclosure () -> Int?) -> String? {
        guard snapshot.role == kAXWindowRole else { return nil }
        switch bundleIdentifier.lowercased() {
        case "com.apple.finder":
            return snapshot.subrole == "Quick Look" ? "finder-quick-look" : nil
        case "com.apple.automator.xpc.runner":
            return snapshot.subrole == kAXDialogSubrole && snapshot.attributes[kAXModalAttribute] as? Bool == true
                ? "automator-modal" : nil
        case "org.mozilla.firefox", "app.zen-browser.zen", "net.librewolf.librewolf":
            guard snapshot.title == "Picture-in-Picture" else { return nil }
        case "com.google.chrome":
            guard snapshot.title == "Picture-in-picture" || snapshot.title == "Picture in Picture" else { return nil }
        case "com.brave.browser":
            guard snapshot.title == "Picture-in-picture" else { return nil }
        case "com.microsoft.edgemac":
            guard snapshot.title == "Picture in Picture" else { return nil }
        default: return nil
        }
        guard let level = level(), level > Int(CGWindowLevelForKey(.normalWindow)) else { return nil }
        return "browser-picture-in-picture"
    }
}
