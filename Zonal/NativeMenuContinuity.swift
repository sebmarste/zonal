import AppKit

/// Reconcile a pair of AX inventories with the previous presentation. Only a
/// confirmed change may replace the slot layout or the strip's light/dark palette.
struct NativeMenuContinuity {
    private struct Changes {
        var count = 0
        var last: TimeInterval?
        var interval: TimeInterval?

        mutating func record(at now: TimeInterval) {
            interval = last.map { now - $0 }
            last = now
            count += 1
        }

        var description: String {
            count.description + (interval.map { String(format: "@%.2fs", $0) } ?? "")
        }
    }

    private struct HiddenItemUpdates {
        var lastCapture: NativeMenuMirrorCapture.Glyph?
        var source = Changes()
        var published = Changes()
    }

    var hiddenCaptureAttempts = 0
    private var hiddenCaptureCompleted = 0
    private var hiddenCaptureDuration: TimeInterval?
    var hiddenCaptureOutcome = "none"
    private var hiddenItemUpdates: [UUID: HiddenItemUpdates] = [:]
    private(set) var lastInventoryAt = -Double.infinity
    private var expiredSlots: [NativeMenuMirrorItem] = []
    var nextVisibleInterval = visibleInterval
    private var pendingRemovals = Set<UUID>()
    private var deferredInventories = 0
    private var layoutChanges = 0
    private var paletteChanges = 0
    private(set) var lastHiddenAt = -Double.infinity
    private(set) var lastHiddenWindowID: CGWindowID?
    private(set) var confirmedPalette: NativeMenuPalette?
    private var pendingPalette: NativeMenuPalette?
    private var paletteSampleAt = -Double.infinity
    private var lastArtworkAt: [UUID: TimeInterval] = [:]
    // Allow one visible refresh interval plus AX reads before the five-second
    // expiry. Two matching clock samples are required to confirm a palette flip.
    static let staleInterval: TimeInterval = 5
    static let hiddenInterval: TimeInterval = 1
    static let visibleInterval: TimeInterval = 0.4
    static let revealHold = staleInterval - hiddenInterval
    static let settleDelay: TimeInterval = 0.06

    var continuityDiagnostic: String {
        "deferred=\(deferredInventories) layoutChanges=\(layoutChanges) paletteChanges=\(paletteChanges)"
    }

    func hiddenCaptureDiagnostic(items: [NativeMenuMirrorItem]) -> String {
        let duration = hiddenCaptureDuration.map { String(format: "%.2fs", $0) } ?? "none"
        let slots = items.enumerated().compactMap { index, item -> String? in
            guard let updates = hiddenItemUpdates[item.id] else { return nil }
            return "\(index + 1):\(updates.source.description)/\(updates.published.description)"
        }
        return "attempts=\(hiddenCaptureAttempts) completed=\(hiddenCaptureCompleted) outcome=\(hiddenCaptureOutcome) lastDuration=\(duration) source/published=[\(slots.joined(separator: " "))]"
    }

    mutating func clearArtwork(keeping slots: [NativeMenuMirrorItem]) {
        // Only a unique returning slot may recover a session preference. Never
        // restore expired pixels, widths or action permissions.
        expiredSlots = slots.map { slot in
            var copy = slot
            copy.glyph = nil
            return copy
        }
        lastArtworkAt = [:]
        lastInventoryAt = -.infinity
        lastHiddenAt = -.infinity
        lastHiddenWindowID = nil
        pendingRemovals = []
        confirmedPalette = nil
        pendingPalette = nil
        paletteSampleAt = -.infinity
        hiddenItemUpdates.removeAll()
    }

    // Only reuse a presentation ID when both inventories identify one counterpart.
    // New AX handles always come from the current inventory, including on wrapper replacement.
    private static func previousItem(for candidate: NativeMenuMirrorItem, in previous: [NativeMenuMirrorItem],
                                     inventory: [NativeMenuMirrorItem]) -> NativeMenuMirrorItem? {
        func unique(_ matches: (NativeMenuMirrorItem) -> Bool) -> NativeMenuMirrorItem? {
            let old = previous.filter(matches)
            return old.count == 1 && inventory.filter(matches).count == 1 ? old.first : nil
        }
        return unique(candidate.hasSameIdentity) ?? unique(candidate.hasSameTarget) ?? unique(candidate.hasSameStableIdentifier)
    }

    mutating func update(previous: [NativeMenuMirrorItem]?, before: NativeMenuMirrorDiscovery.Inventory,
                         after: NativeMenuMirrorDiscovery.Inventory, glyphs: [UUID: NativeMenuMirrorCapture.Glyph],
                         offscreen: Bool, now: TimeInterval, capturedAt: TimeInterval,
                         hiddenWindowID: CGWindowID?) -> [NativeMenuMirrorItem]? {
        let priorInterval = nextVisibleInterval
        nextVisibleInterval = Self.visibleInterval
        guard before.band == after.band else { return nil }
        let first = previous == nil
        let previous = previous ?? []
        guard !offscreen || !glyphs.isEmpty else {
            hiddenCaptureOutcome = "no-usable-slots"
            return nil
        }
        let inventory = after.items + after.unresolvedSlots
        let slots = first ? expiredSlots : previous
        let matches = after.items.map { Self.previousItem(for: $0, in: slots, inventory: inventory) }
        let claims = Dictionary(grouping: matches.compactMap { $0?.id }, by: { $0 })
        let retained = previous.filter { old in
            claims[old.id] == nil && now - (lastArtworkAt[old.id] ?? -.infinity) <= Self.staleInterval
                && after.unresolvedSlots.filter { old.hasSameIdentity(as: $0) }.count == 1
        }
        let removed = Set(previous.map(\.id)).subtracting(claims.keys).subtracting(retained.map(\.id))
        // A disappearing sibling changes overflow, order and preference keys for the entire strip.
        // Neither a partial screenshot nor a slot that appeared mid-read can confirm a new layout.
        let changedMembership = first || !removed.isEmpty || matches.contains(where: { $0 == nil })
        let consistent = !changedMembership || (before.items.count == after.items.count && after.items.allSatisfy { item in
            before.items.contains { item.matches($0) }
        })
        let lostAllArtwork = glyphs.isEmpty && lastArtworkAt.values.contains { now - $0 <= Self.staleInterval }
        guard consistent, !lostAllArtwork, removed.isEmpty || pendingRemovals == removed else {
            pendingRemovals = consistent && !lostAllArtwork ? removed : []
            deferredInventories += 1
            if offscreen { hiddenCaptureOutcome = "inventory-settling" }
            return nil
        }
        pendingRemovals = []
        var updated = zip(after.items, matches).map { candidate, match in
            let existing = match.flatMap { claims[$0.id]?.count == 1 ? $0 : nil }
            let snapshot = glyphs[candidate.id]
            var result = candidate.reusingSlot(from: first ? nil : existing, capture: snapshot)
            if first, let existing { result.id = existing.id }
            if !before.items.contains(where: { $0.hasSameStableIdentifier(as: candidate) && $0.identifierForAction != nil }) {
                result.identifierForAction = nil
            }
            if snapshot != nil { lastArtworkAt[result.id] = now }
            if now - (lastArtworkAt[result.id] ?? -.infinity) > Self.staleInterval {
                result.glyph = nil
                result.reservedColumns = nil
            }
            if offscreen, let snapshot {
                var updates = hiddenItemUpdates[result.id] ?? HiddenItemUpdates()
                if updates.lastCapture.map({ snapshot.matchesImage($0) }) != true {
                    updates.source.record(at: capturedAt)
                    updates.lastCapture = snapshot
                }
                if result.glyph?.image !== existing?.glyph?.image { updates.published.record(at: capturedAt) }
                hiddenItemUpdates[result.id] = updates
            }
            return result
        }
        expiredSlots.removeAll()
        if !retained.isEmpty {
            updated += retained
            updated.sort { $0.frame.minX < $1.frame.minX }
        }
        if offscreen {
            lastHiddenAt = now
            lastHiddenWindowID = hiddenWindowID
            hiddenCaptureCompleted += 1
            hiddenCaptureDuration = capturedAt - now
            hiddenCaptureOutcome = "captured"
        }
        lastInventoryAt = now
        let currentIDs = Set(updated.map(\.id))
        lastArtworkAt = lastArtworkAt.filter { currentIDs.contains($0.key) }
        hiddenItemUpdates = hiddenItemUpdates.filter { currentIDs.contains($0.key) }
        let oldPalette = confirmedPalette
        let clocks = after.items.filter(\.isNativeClock)
        let sample = clocks.count == 1 ? glyphs[clocks[0].id]?.clockPalette() : nil
        updatePalette(sample, offscreen: offscreen, now: now)
        if oldPalette != nil && oldPalette != confirmedPalette { paletteChanges += 1 }
        if !previous.isEmpty && (previous.count != updated.count || zip(previous, updated).contains(where: {
            $0.id != $1.id || $0.presentationGlyph?.artworkWidth != $1.presentationGlyph?.artworkWidth
        })) { layoutChanges += 1 }
        guard first || oldPalette != confirmedPalette || previous.count != updated.count ||
            !zip(previous, updated).allSatisfy({
                $0.id == $1.id && $0.matches($1) && $0.label == $1.label && $0.preferenceID == $1.preferenceID
                    && $0.identifierForAction == $1.identifierForAction && $0.target?.action == $1.target?.action
                    && $0.glyph?.image === $1.glyph?.image && $0.width == $1.width
                    && $0.glyph?.size == $1.glyph?.size
            }) else {
            // Only confirmed, unchanged visible inventories can slow down.
            // Keep hidden graphs, missing slots and palette changes responsive.
            if !offscreen, pendingPalette == nil, after.unresolvedSlots.isEmpty {
                nextVisibleInterval = min(priorInterval * 2, 1.6)
            }
            return nil
        }
        return updated
    }

    private mutating func updatePalette(_ sample: NativeMenuPalette?, offscreen: Bool, now: TimeInterval) {
        // A revealed menu can temporarily use contrasting ink over a different material.
        // Keep a recent hidden clock through that transition. Require two actual samples to flip.
        guard let sample else {
            pendingPalette = nil
            if now - paletteSampleAt > Self.staleInterval { confirmedPalette = nil }
            return
        }
        if confirmedPalette == nil || confirmedPalette == sample {
            confirmedPalette = sample
            paletteSampleAt = now
            pendingPalette = nil
        } else if !offscreen && now - lastHiddenAt <= Self.staleInterval {
            pendingPalette = nil
        } else if pendingPalette == sample {
            confirmedPalette = sample
            paletteSampleAt = now
            pendingPalette = nil
        } else {
            pendingPalette = sample
        }
    }
}
