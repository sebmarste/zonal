import AppKit

struct ZoneTabVisibleWindow {
    var key: OutlineWindowKey
    var frame: CGRect
    var level: Int = 0
    var ownerName: String? = nil
}

// Use one whole-point footprint during tracking and settlement. Rounding the edges
// independently keeps adjacent strips aligned, including on negative-origin displays.
struct ZoneTabPanelPlacement {
    private var target: CGRect?
    private var mismatchCount = 0

    static func aligned(_ frame: CGRect, insideMenuGap: Bool) -> CGRect {
        let left = insideMenuGap ? ceil(frame.minX) : frame.minX.rounded()
        let right = insideMenuGap ? floor(frame.maxX) : frame.maxX.rounded()
        return CGRect(x: left, y: frame.minY.rounded(), width: max(1, right - left),
                      height: max(1, frame.maxY.rounded() - frame.minY.rounded()))
    }

    // The sample was captured before this tick's AppKit transaction. Wait for
    // two fresh discrepancies, then replace the stale native panel only once.
    mutating func needsReplacement(target: CGRect, observed: CGRect?) -> Bool {
        guard self.target == target else {
            self.target = target
            mismatchCount = 0
            return false
        }
        guard let observed else { return false }
        if observed == target { mismatchCount = 0; return false }
        guard mismatchCount < 2 else { return false }
        mismatchCount += 1
        return mismatchCount == 2
    }
}

// The frame stays below the stack. Only a disjoint strip may clear native shadows.
struct ZoneTabVisibilityPolicy {
    enum PanelOrder: Equatable {
        case raised(Int)
        case above(OutlineWindowKey)
        case below(OutlineWindowKey)
    }

    func panelOrder(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                    target: OutlineWindowKey, dragged: ZoneTabVisibleWindow?,
                    ignoredWindowIDs: Set<UInt32>, menuBarLevel: Int?) -> PanelOrder {
        if let menuBarLevel, dragged?.frame.intersects(snapshot.panelFrame()) != true {
            return .raised(menuBarLevel)
        }
        // A saved fit can outlive the actual placement during a move. Require a
        // current, normal-level match before putting any pixels above that window.
        if snapshot.drawsStripSurface, menuBarLevel == nil,
           let fitted = foremostFittedWindow(for: snapshot, visible: visible, excluding: dragged?.key),
           fitted.level == NSWindow.Level.normal.rawValue,
           fitted.frame.matchesPlacement(to: snapshot.layout.windowFrame),
           !fitted.frame.intersects(snapshot.panelFrame()),
           dragged == nil || visible.prefix(while: { $0.key != fitted.key }).contains(where: { $0.key == dragged?.key }) {
            return .above(fitted.key)
        }
        return .below(backingTarget(for: snapshot, visible: visible, target: target,
                                    dragged: dragged?.key, ignoredWindowIDs: ignoredWindowIDs))
    }

    func stripIsCorrect(for snapshot: ZoneTabSnapshot, panelID: UInt32,
                        anchor: OutlineWindowKey, visible: [ZoneTabVisibleWindow],
                        ignoredWindowIDs: Set<UInt32>, dragged: OutlineWindowKey?) -> Bool {
        guard let anchorIndex = visible.firstIndex(where: { $0.key == anchor }),
              let panelIndex = visible.firstIndex(where: { $0.key.number == panelID }),
              panelIndex < anchorIndex,
              visible[panelIndex].level == visible[anchorIndex].level else { return false }
        // Re-anchor under an intervening window so its content and shadow cover
        // just the overlap. Neighboring tab panels must not restack one another.
        let footprint = snapshot.panelFrame()
        return visible[(panelIndex + 1)..<anchorIndex].allSatisfy {
            ignoredWindowIDs.contains($0.key.number) || ($0.key != dragged && !$0.frame.intersects(footprint))
        }
    }

    func members(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow]) -> [ZoneTabVisibleWindow] {
        let keys = Set(snapshot.orderingItems.compactMap { item -> OutlineWindowKey? in
            guard let pid = item.identity.processIdentifier, let id = item.identity.cgWindowID else { return nil }
            return OutlineWindowKey(pid: pid, number: id)
        })
        let band = snapshot.layout.menuBarSpace?.band ?? snapshot.layout.stripFrame
        let stack = band.union(snapshot.layout.windowFrame)
        return visible.filter { keys.contains($0.key) && $0.frame.intersects(stack) }
    }

    func foremostFittedWindow(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                             excluding key: OutlineWindowKey? = nil) -> ZoneTabVisibleWindow? {
        guard snapshot.hasFittedWindows else { return nil }
        return members(for: snapshot, visible: visible).first { member in
            guard member.key != key else { return false }
            if snapshot.fittedWindowIDs.isEmpty {
                return member.frame.matchesPlacement(to: snapshot.layout.windowFrame)
            }
            return snapshot.fittedWindowIDs.contains(.quartz(processIdentifier: member.key.pid, windowNumber: member.key.number))
        }
    }

    func target(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                draggedWindowID: LiveWindowID? = nil) -> OutlineWindowKey? {
        let members = members(for: snapshot, visible: visible)
        if let key = members.first?.key { return key }
        // Keep the source bar alive when its last member is dragged beyond the zone.
        guard let draggedWindowID,
              let item = snapshot.orderingItems.first(where: { item in
                  guard let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return false }
                  return .quartz(processIdentifier: pid, windowNumber: number) == draggedWindowID
              }), let pid = item.identity.processIdentifier, let number = item.identity.cgWindowID else { return nil }
        let key = OutlineWindowKey(pid: pid, number: number)
        return visible.contains { $0.key == key } ? key : nil
    }

    private func backingMembers(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow]) -> Set<OutlineWindowKey> {
        Set(members(for: snapshot, visible: visible).filter { member in
            snapshot.layout.style != .frame || (snapshot.fittedWindowIDs.isEmpty
                ? member.frame.matchesPlacement(to: snapshot.layout.windowFrame)
                : snapshot.fittedWindowIDs.contains(.quartz(processIdentifier: member.key.pid,
                                                            windowNumber: member.key.number)))
        }.map(\.key))
    }

    func backingIsCorrect(for snapshot: ZoneTabSnapshot, panelID: UInt32,
                          anchor: OutlineWindowKey, visible: [ZoneTabVisibleWindow],
                          ignoredWindowIDs: Set<UInt32>) -> Bool {
        guard let anchorIndex = visible.firstIndex(where: { $0.key == anchor }),
              let panelIndex = visible.firstIndex(where: { $0.key.number == panelID }),
              panelIndex > anchorIndex,
              visible[panelIndex].level == visible[anchorIndex].level else { return false }
        let members = backingMembers(for: snapshot, visible: visible)
        let footprint = snapshot.backingPanelFrame
        // Raising another fitted member leaves the backing safely below both windows.
        // Keep it there instead of weaving it through their native shadows. An unrelated
        // overlapping window still requires repair so it cannot obscure the active tabs.
        return visible[(anchorIndex + 1)..<panelIndex].allSatisfy {
            ignoredWindowIDs.contains($0.key.number) || members.contains($0.key)
                || !$0.frame.intersects(footprint)
        }
    }

    func backingTarget(for snapshot: ZoneTabSnapshot, visible: [ZoneTabVisibleWindow],
                       target: OutlineWindowKey, dragged: OutlineWindowKey?,
                       ignoredWindowIDs: Set<UInt32> = []) -> OutlineWindowKey {
        // An opaque tray must never rise above the stationary fitted window, even
        // when a custom-position member or an unrelated dragged window is foremost.
        var anchor = snapshot.layout.style == .frame
            ? foremostFittedWindow(for: snapshot, visible: visible, excluding: dragged)?.key ?? target
            : target
        if let index = visible.firstIndex(where: { $0.key == anchor }) {
            let members = backingMembers(for: snapshot, visible: visible)
            let footprint = snapshot.backingPanelFrame
            for row in visible.dropFirst(index + 1) {
                if ignoredWindowIDs.contains(row.key.number) { continue }
                if !members.contains(row.key) && !row.frame.intersects(footprint) { continue }
                guard members.contains(row.key), row.level == visible[index].level else { break }
                anchor = row.key
            }
        }
        guard let dragged,
              let anchorIndex = visible.firstIndex(where: { $0.key == anchor }),
              let draggedIndex = visible.firstIndex(where: { $0.key == dragged }) else { return anchor }
        return anchorIndex > draggedIndex ? anchor : dragged
    }
}

struct ZoneTabContinuityPolicy {
    // Bridge a missed native sample, without keeping stale backings indefinitely.
    var graceInterval: TimeInterval = 0.5

    func canRetain(previous: ZoneTabSnapshot, current: ZoneTabSnapshot, target: OutlineWindowKey,
                   visible: [ZoneTabVisibleWindow], lastConfirmedAt: TimeInterval, now: TimeInterval) -> Bool {
        guard now >= lastConfirmedAt, now - lastConfirmedAt <= graceInterval,
              previous.zoneID == current.zoneID, previous.edge == current.edge,
              previous.layout == current.layout, previous.hasFittedWindows == current.hasFittedWindows,
              previous.fittedWindowIDs == current.fittedWindowIDs,
              Set(previous.orderingItems.map(\.assignmentID)) == Set(current.orderingItems.map(\.assignmentID)),
              previous.orderingItems.allSatisfy({ item in
                  current.orderingItems.contains { $0.assignmentID == item.assignmentID
                      && $0.identity.processIdentifier == item.identity.processIdentifier
                      && $0.identity.cgWindowID == item.identity.cgWindowID }
              }) else { return false }
        let footprint = current.hasFittedWindows ? current.panelFrame() : current.layout.stripFrame
        // Fresh movement or an intersecting native surface makes the old backing unsafe.
        return !visible.contains { $0.key == target || $0.frame.intersects(footprint) }
    }
}
