import AppKit
import ApplicationServices
import Darwin
import OSLog

struct ResolvedWindowID: Equatable {
    var windowID: UInt32?
    var source: WindowIDResolutionSource
}

final class WindowIDResolver: @unchecked Sendable {
    typealias DirectResolver = (AXUIElement) -> UInt32?
    private typealias AXWindowFunction = @convention(c) (
        AXUIElement,
        UnsafeMutablePointer<UInt32>
    ) -> AXError

    private let directResolver: DirectResolver?
    private var dynamicLibraryHandle: UnsafeMutableRawPointer?

    init(directResolver: DirectResolver? = nil, loadPrivateSymbol: Bool = true) {
        if let directResolver {
            self.directResolver = directResolver
            return
        }
        guard loadPrivateSymbol,
              let handle = dlopen(nil, RTLD_LAZY),
              let symbol = dlsym(handle, "_AXUIElementGetWindow") else {
            self.directResolver = nil
            return
        }
        dynamicLibraryHandle = handle
        let function = unsafeBitCast(symbol, to: AXWindowFunction.self)
        self.directResolver = { element in
            var identifier: UInt32 = 0
            return function(element, &identifier) == .success && identifier != 0
                ? identifier
                : nil
        }
    }

    deinit {
        if let dynamicLibraryHandle {
            dlclose(dynamicLibraryHandle)
        }
    }

    static func uniqueCandidateIndex(targetWindowID: UInt32, directWindowIDs: [UInt32?],
                                     fallbackMatches: Set<Int>) -> Int? {
        let direct = directWindowIDs.indices.filter { directWindowIDs[$0] == targetWindowID }
        if !direct.isEmpty { return direct.count == 1 ? direct[0] : nil }
        let fallback = fallbackMatches.filter { directWindowIDs[$0] == nil }
        return fallback.count == 1 ? fallback.first : nil
    }

    func resolve(
        element: AXUIElement,
        excluding usedWindowIDs: Set<UInt32> = [],
        publicFallback: () -> UInt32?
    ) -> ResolvedWindowID {
        if let direct = directResolver?(element), !usedWindowIDs.contains(direct) {
            return ResolvedWindowID(windowID: direct, source: .direct)
        }
        if let heuristic = publicFallback() {
            return ResolvedWindowID(windowID: heuristic, source: .publicHeuristic)
        }
        return ResolvedWindowID(windowID: nil, source: .sessionOnly)
    }
}

struct AXWindowSnapshot {
    var element: AXUIElement
    var attributes: [String: Any]
    var directID: UInt32?

    static func capture(_ element: AXUIElement, resolver: WindowIDResolver) -> AXWindowSnapshot? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, "AXIdentifier",
                     "AXDocument", kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute,
                     "AXFullScreen", kAXModalAttribute]
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
              let attributes = values as? [Any], attributes.count == names.count,
              attributes[0] is String else { return nil }
        return AXWindowSnapshot(element: element,
                                attributes: Dictionary(uniqueKeysWithValues: zip(names, attributes)),
                                directID: resolver.resolve(element: element) { nil }.windowID)
    }

    var title: String? { attributes[kAXTitleAttribute] as? String }
    var role: String? { attributes[kAXRoleAttribute] as? String }
    var subrole: String? { attributes[kAXSubroleAttribute] as? String }
    var identifier: String? { attributes["AXIdentifier"] as? String }
    var document: String? { attributes["AXDocument"] as? String }
    var isMinimized: Bool { attributes[kAXMinimizedAttribute] as? Bool == true }
    var frame: CGRect? {
        guard let position = attributes[kAXPositionAttribute],
              let size = attributes[kAXSizeAttribute],
              CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }
    var isStandard: Bool {
        exclusionReason == nil
    }

    var exclusionReason: String? {
        guard role == kAXWindowRole as String else { return "non-window-role" }
        if subrole == kAXUnknownSubrole as String { return "unknown-subrole" }
        if subrole == "AXSystemDialog" { return "system-dialog" }
        if subrole == "AXFloatingWindow" { return "floating-window" }
        if WindowInclusionPolicy().isTransientHost(
                subrole: subrole,
                stableIdentifier: identifier,
                titleHint: title.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(160)) }
            ) { return "transient-host" }
        return nil
    }
}

enum AXFocusRead {
    case window(AXUIElement)
    case none
    case incomplete

    var element: AXUIElement? {
        if case .window(let element) = self { return element }
        return nil
    }

    var isComplete: Bool {
        if case .incomplete = self { return false }
        return true
    }

    static func classify(error: AXError, element: CFTypeRef?) -> AXFocusRead {
        if error == .noValue { return .none }
        guard error == .success else { return .incomplete }
        guard let element else { return .none }
        guard CFGetTypeID(element) == AXUIElementGetTypeID() else { return .incomplete }
        return .window(element as! AXUIElement)
    }

    static func read(application: AXUIElement) -> AXFocusRead {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value)
        return classify(error: error, element: value)
    }

    var diagnosticOutcome: String {
        switch self {
        case .window: "window"
        case .none: "none"
        case .incomplete: "incomplete"
        }
    }

    static func readFocusedWindow(timeout: Float, processIdentifier: pid_t? = nil) -> AXFocusRead {
        if let processIdentifier {
            let application = AXUIElementCreateApplication(processIdentifier)
            AXUIElementSetMessagingTimeout(application, timeout)
            return read(application: application)
        }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value)
        let applicationRead = classify(error: error, element: value)
        guard let application = applicationRead.element else { return applicationRead }
        AXUIElementSetMessagingTimeout(application, timeout)
        return read(application: application)
    }
}

struct AXNotificationRegistrationPolicy {
    var maximumRetryAttempts = 2
    func retryDelay(error: AXError, attempt: Int) -> TimeInterval? {
        error == .cannotComplete && attempt < maximumRetryAttempts ? 0.1 * Double(attempt + 1) : nil
    }
}

struct AXApplicationSnapshot {
    var windows: [AXWindowSnapshot]
    var focusedElement: AXUIElement?
    var focusedReadIsComplete = true
}

enum WindowScanScope: Equatable {
    case all
    case processes(Set<pid_t>)

    static func owner(_ pid: pid_t?) -> Self {
        guard let pid, pid > 0 else { return .all }
        return .processes([pid])
    }

    func includes(_ pid: pid_t?) -> Bool {
        switch self {
        case .all: true
        case .processes(let pids): pid.map(pids.contains) ?? false
        }
    }

    func merged(with other: Self) -> Self {
        guard case .processes(let first) = self, case .processes(let second) = other else { return .all }
        return .processes(first.union(second))
    }
}

final class AXEnumerationBatch: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshotsByPID: [pid_t: AXApplicationSnapshot] = [:]
    private var isSealed = false

    func complete(pid: pid_t, snapshot: AXApplicationSnapshot) {
        lock.lock()
        if !isSealed { snapshotsByPID[pid] = snapshot }
        lock.unlock()
    }

    func seal() {
        lock.lock()
        isSealed = true
        lock.unlock()
    }

    var acceptsWork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isSealed
    }

    func snapshot(pid: pid_t) -> AXApplicationSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshotsByPID[pid]
    }
}

final class AXApplicationExecutorPool: @unchecked Sendable {
    private let workers = OperationQueue()
    private let lock = NSLock()
    private var busy = Set<pid_t>()
    private var retryAfter: [pid_t: TimeInterval] = [:]
    typealias SnapshotReader = @Sendable (pid_t, WindowIDResolver) -> AXApplicationSnapshot?
    private let scanTimeout: TimeInterval
    private let read: SnapshotReader?
    private static let slowFailureThreshold: TimeInterval = 0.18
    private static let retryDelay: TimeInterval = 2

    init(scanTimeout: TimeInterval = 0.8, maximumConcurrency: Int = 4, read: SnapshotReader? = nil) {
        self.scanTimeout = scanTimeout
        self.read = read
        workers.name = "com.sebmarste.zonal.ax.inventory"
        workers.qualityOfService = .userInitiated
        workers.maxConcurrentOperationCount = max(1, maximumConcurrency)
    }

    // Busy, timed-out and backed-off owners always produce incomplete inventory.
    // A targeted scan must never discard the reservation of an unrelated slow PID.
    private func reserve(_ pid: pid_t, now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard (retryAfter[pid] ?? 0) <= now else { return false }
        return busy.insert(pid).inserted
    }

    private func release(_ pid: pid_t, slowFailure: Bool) {
        lock.lock()
        busy.remove(pid)
        if slowFailure { retryAfter[pid] = ProcessInfo.processInfo.systemUptime + Self.retryDelay }
        lock.unlock()
    }

    private static func readApplication(pid: pid_t, resolver: WindowIDResolver,
                                        batch: AXEnumerationBatch) -> AXApplicationSnapshot? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return nil }
        var snapshots: [AXWindowSnapshot] = []
        for element in elements {
            guard batch.acceptsWork,
                  let snapshot = AXWindowSnapshot.capture(element, resolver: resolver) else { return nil }
            snapshots.append(snapshot)
        }
        guard batch.acceptsWork else { return nil }
        let focus = AXFocusRead.read(application: appElement)
        return AXApplicationSnapshot(windows: snapshots, focusedElement: focus.element,
                                     focusedReadIsComplete: focus.isComplete)
    }

    func enumerateWindows(for pids: [pid_t], resolver: WindowIDResolver,
                          completion: @escaping (AXEnumerationBatch) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        retryAfter = retryAfter.filter { $0.value > now }
        lock.unlock()
        let batch = AXEnumerationBatch()
        let group = DispatchGroup()
        for pid in pids {
            guard reserve(pid, now: now) else {
                ZonalPerformance.shared.record("inventory.skipped", pid: pid, detail: "busy-or-cooling-down")
                continue
            }
            group.enter()
            workers.addOperation { [self] in
                defer { group.leave() }
                guard batch.acceptsWork else { release(pid, slowFailure: false); return }
                let start = ProcessInfo.processInfo.systemUptime
                let snapshot = if let read { read(pid, resolver) }
                    else { Self.readApplication(pid: pid, resolver: resolver, batch: batch) }
                let duration = ProcessInfo.processInfo.systemUptime - start
                let slowFailure = !batch.acceptsWork || (snapshot == nil && duration >= Self.slowFailureThreshold)
                release(pid, slowFailure: slowFailure)
                if let snapshot { batch.complete(pid: pid, snapshot: snapshot) }
                ZonalPerformance.shared.record("inventory.owner", pid: pid, duration: duration,
                                               detail: slowFailure ? "slow" : snapshot == nil ? "failed" : "complete")
            }
        }
        // Both paths execute on main; late workers cannot publish a second inventory.
        var delivered = false
        let deliver = DispatchWorkItem {
            guard !delivered else { return }
            delivered = true
            batch.seal()
            completion(batch)
        }
        group.notify(queue: .main, work: deliver)
        DispatchQueue.main.asyncAfter(deadline: .now() + scanTimeout, execute: deliver)
    }
}

struct WindowScanDiagnostics {
    var date = Date()
    var scope = WindowScanScope.all
    var completePIDs = Set<pid_t>()
    var stalePIDs = Set<pid_t>()
    var regularApplicationCount = 0
    var enumeratedApplicationCount = 0
    var failedApplicationBundleIdentifiers: [String] = []
    var enumeratedAXWindowCount = 0
    var eligibleAXWindowCount = 0
    var onScreenNativeWindowCount = 0
    var rejectedWindowCounts: [String: Int] = [:]
    var currentSpaceWindowCount = 0
    var minimizedWindowCount = 0
    var historyRetainedWindowCount = 0
    var unresolvedSpaceWindowCount = 0
    var directIDCount = 0
    var heuristicIDCount = 0
    var sessionOnlyIDCount = 0

    mutating func recordRejection(bundleIdentifier: String, reason: String) {
        rejectedWindowCounts["\(bundleIdentifier):\(reason)", default: 0] += 1
    }

    var rejectionSummary: String {
        rejectedWindowCounts.keys.sorted().map {
            "\($0)=\(rejectedWindowCounts[$0]!)"
        }.joined(separator: ", ")
    }

    var rejectedAllVisibleWindows: Bool {
        onScreenNativeWindowCount > 0 && enumeratedAXWindowCount > 0 && eligibleAXWindowCount == 0
    }
}

/// One read per element can be in flight. A burst replaces the pending consumer
/// and requires just one fresh read after the in-flight snapshot completes.
struct AXMetadataRequests {
    typealias Completion = (AXWindowSnapshot?) -> Void
    enum Next {
        case reread(UUID)
        case deliver(Completion)
    }
    private struct Request {
        let element: AXUIElement
        var generation = UUID()
        var needsReread = false
        var completion: Completion
    }
    private var pending: [Request] = []

    mutating func begin(element: AXUIElement, completion: @escaping Completion) -> UUID? {
        if let index = pending.firstIndex(where: { CFEqual($0.element, element) }) {
            pending[index].needsReread = true
            pending[index].completion = completion
            return nil
        }
        let request = Request(element: element, completion: completion)
        pending.append(request)
        return request.generation
    }

    mutating func finish(element: AXUIElement, generation: UUID) -> Next? {
        guard let index = pending.firstIndex(where: { CFEqual($0.element, element) && $0.generation == generation })
        else { return nil }
        if pending[index].needsReread {
            pending[index].needsReread = false
            pending[index].generation = UUID()
            return .reread(pending[index].generation)
        }
        return .deliver(pending.remove(at: index).completion)
    }

    mutating func invalidate(element: AXUIElement) {
        pending.removeAll { CFEqual($0.element, element) }
    }
}

enum WindowHitTestPolicy {
    static func windowID(in metadata: [[String: Any]], at point: CGPoint? = nil,
                         excludingProcessIdentifier: pid_t) -> UInt32? {
        metadata.first { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != excludingProcessIdentifier,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let dictionary = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return false }
            return point.map { bounds.contains($0) } ?? true
        }?[kCGWindowNumber as String] as? UInt32
    }
}

final class WindowRegistry {
    private static let logger = Logger(subsystem: "com.sebmarste.zonal", category: "WindowRegistry")
    private var inventoryWindows: [ManagedWindow] = []
    private var metadataRequests = AXMetadataRequests()
    private var focusRevision: UInt64 = 0
    private var destroyedElements: [AXUIElement] = []
    private var inventoryFocusedElement: AXUIElement?
    private var focusedElementsByPID: [pid_t: AXUIElement] = [:]
    private let focusQueue = DispatchQueue(label: "com.sebmarste.zonal.focus-read", qos: .userInitiated)
    private var switcherIconCache: [String: NSImage] = [:]
    private var fallbackWindowIDsByPID: [pid_t: [(element: AXUIElement, id: UUID)]] = [:]
    typealias InventoryProvider = (@escaping ([ManagedWindow], AXUIElement?) -> Void) -> Void
    private let inventoryProvider: InventoryProvider?
    typealias FocusedElementProvider = (@escaping (AXFocusRead) -> Void) -> Void
    private let focusedElementProvider: FocusedElementProvider?
    var usesInjectedInventory: Bool { inventoryProvider != nil }
    private let windowIDResolver: WindowIDResolver
    private let applicationExecutors = AXApplicationExecutorPool()
    private(set) var outlineFocusProcessIdentifier: pid_t?
    private(set) var outlineFocusComparison = "not sampled"
    private(set) var outlineFocusLastRead = "not sampled"
    private(set) var outlineFocusEnrichment = "not sampled"
    private var comparedOutlineFocusPID: pid_t?
    private(set) var lastScanFocusRead: AXFocusRead = .incomplete
    private(set) var lastScanDiagnostics = WindowScanDiagnostics()
    private(set) var lastAllRejectedScan: WindowScanDiagnostics?

    init(windowIDResolver: WindowIDResolver = WindowIDResolver(), inventoryProvider: InventoryProvider? = nil,
         focusedElementProvider: FocusedElementProvider? = nil) {
        self.windowIDResolver = windowIDResolver
        self.inventoryProvider = inventoryProvider
        self.focusedElementProvider = focusedElementProvider
    }

    func manageableWindows(knownWindows: [ManagedWindow], currentEpoch: UInt64, scope: WindowScanScope,
                           changedOwners: @escaping () -> Set<pid_t>,
                           completion: @escaping ([ManagedWindow], AXUIElement?) -> Void) {
        if let inventoryProvider {
            inventoryProvider { [self] windows, focused in
                let stale = changedOwners().filter { scope.includes($0) }
                let selected = windows.filter { scope.includes($0.identity.processIdentifier)
                    && !stale.contains($0.identity.processIdentifier ?? 0) }
                let selectedFocus = focused.flatMap { element in
                    selected.contains { CFEqual($0.element, element) } ? element : nil
                }
                lastScanDiagnostics = WindowScanDiagnostics(scope: scope, stalePIDs: stale)
                lastScanFocusRead = selectedFocus.map { .window($0) } ?? (scope == .all && stale.isEmpty ? .none : .incomplete)
                completion(selected, selectedFocus)
            }
            return
        }
        let onScreenCGWindows = cgWindowMetadata(onScreenOnly: true)
        let onScreenWindowIDs = Set(onScreenCGWindows.compactMap { row -> LiveWindowID? in
            guard let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let id = row[kCGWindowNumber as String] as? UInt32 else { return nil }
            return .quartz(processIdentifier: pid, windowNumber: id)
        })
        let knownByOwner = Dictionary(grouping: knownWindows, by: \.identity.processIdentifier)
        // Minimized windows can be absent from the current-Space list. Only query
        // all Spaces if a fallback actually needs those rows.
        var allSpaceRows: [[String: Any]]?
        func allCGWindows() -> [[String: Any]] {
            if let allSpaceRows { return allSpaceRows }
            let rows = cgWindowMetadata(onScreenOnly: false)
            allSpaceRows = rows
            return rows
        }
        var observedOrder = 0
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let applications = NSWorkspace.shared.runningApplications.filter {
            scope.includes($0.processIdentifier) && $0.activationPolicy == .regular && $0.bundleIdentifier != nil
        }.sorted { $0.processIdentifier == frontmostPID && $1.processIdentifier != frontmostPID }
        let focusRevisionAtScan = focusRevision
        let livePIDs = Set(applications.map(\.processIdentifier))
        if scope == .all {
            destroyedElements.removeAll { element in
                var pid: pid_t = 0
                _ = AXUIElementGetPid(element, &pid)
                return !livePIDs.contains(pid)
            }
        }
        applicationExecutors.enumerateWindows(
            for: applications.map(\.processIdentifier), resolver: windowIDResolver
        ) { [self] enumerationBatch in
        var diagnostics = WindowScanDiagnostics(scope: scope, stalePIDs: changedOwners().filter { scope.includes($0) })
        diagnostics.regularApplicationCount = applications.count
        diagnostics.onScreenNativeWindowCount = onScreenCGWindows.filter {
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
                && ($0[kCGWindowOwnerPID as String] as? NSNumber).map { livePIDs.contains($0.int32Value) } == true
        }.count
        var result: [ManagedWindow] = []

        for app in applications where !diagnostics.stalePIDs.contains(app.processIdentifier) {
            guard let bundleIdentifier = app.bundleIdentifier else { continue }

            guard let snapshot = enumerationBatch.snapshot(pid: app.processIdentifier) else {
                diagnostics.failedApplicationBundleIdentifiers.append(bundleIdentifier)
                continue
            }
            diagnostics.completePIDs.insert(app.processIdentifier)
            diagnostics.enumeratedApplicationCount += 1
            diagnostics.enumeratedAXWindowCount += snapshot.windows.count

            let known = knownByOwner[app.processIdentifier] ?? []
            let resolutions = resolveInventoryIDs(snapshot.windows, pid: app.processIdentifier, known: known,
                                                   onScreen: onScreenCGWindows, allSpaces: allCGWindows)
            for (raw, resolution) in zip(snapshot.windows, resolutions) {
                let element = raw.element
                if let reason = raw.exclusionReason ?? WindowQuirkPolicy.exclusionReason(
                    bundleIdentifier: bundleIdentifier, snapshot: raw,
                    level: raw.directID.flatMap { number in
                        Self.level(of: number, pid: app.processIdentifier, in: onScreenCGWindows)
                            ?? Self.level(of: number, pid: app.processIdentifier, in: allCGWindows())
                    }) {
                    diagnostics.recordRejection(bundleIdentifier: bundleIdentifier, reason: reason)
                    continue
                }
                if destroyedElements.contains(where: { CFEqual($0, element) }) {
                    diagnostics.recordRejection(bundleIdentifier: bundleIdentifier, reason: "destroyed-element")
                    continue
                }
                if bundleIdentifier == Bundle.main.bundleIdentifier,
                   raw.identifier != "ZonalSettingsWindow" {
                    diagnostics.recordRejection(bundleIdentifier: bundleIdentifier, reason: "own-overlay")
                    continue
                }
                diagnostics.eligibleAXWindowCount += 1
                observedOrder += 1
                let title = raw.title
                let isMinimized = raw.isMinimized
                let windowID = resolution.windowID
                switch resolution.source {
                case .direct: diagnostics.directIDCount += 1
                case .publicHeuristic: diagnostics.heuristicIDCount += 1
                case .sessionOnly: diagnostics.sessionOnlyIDCount += 1
                }
                let wasConfirmedOnCurrentSpace = known.contains {
                    $0.spaceEpoch == currentEpoch && CFEqual($0.element, element)
                }
                let visible = windowID.map {
                    onScreenWindowIDs.contains(.quartz(processIdentifier: app.processIdentifier, windowNumber: $0))
                } ?? false
                if !visible && !isMinimized && !wasConfirmedOnCurrentSpace {
                    diagnostics.unresolvedSpaceWindowCount += 1
                }
                let isConfirmedOnCurrentSpace = visible || wasConfirmedOnCurrentSpace
                if isConfirmedOnCurrentSpace {
                    diagnostics.currentSpaceWindowCount += 1
                }
                if isMinimized {
                    diagnostics.minimizedWindowCount += 1
                }
                if wasConfirmedOnCurrentSpace && !visible {
                    diagnostics.historyRetainedWindowCount += 1
                }
                let identity = WindowIdentity(
                    bundleIdentifier: bundleIdentifier,
                    processIdentifier: app.processIdentifier,
                    cgWindowID: windowID,
                    axRole: raw.role,
                    axSubrole: raw.subrole,
                    observedOrder: observedOrder,
                    stableIdentifier: raw.identifier,
                    documentURL: raw.document,
                    titleHint: normalizedTitleHint(title),
                    sessionID: sessionID(for: element, pid: app.processIdentifier, windowID: windowID)
                )
                result.append(ManagedWindow(
                    id: liveWindowID(for: element, pid: app.processIdentifier, windowID: windowID),
                    identity: identity,
                    appName: app.localizedName ?? bundleIdentifier,
                    title: title,
                    icon: highResolutionIcon(for: app),
                    element: element,
                    isOnCurrentSpace: isConfirmedOnCurrentSpace,
                    isMinimized: isMinimized,
                    idResolutionSource: resolution.source,
                    observedFrame: raw.frame,
                    isFullScreen: raw.attributes["AXFullScreen"] as? Bool == true
                ))
            }
        }
        if diagnostics.rejectedAllVisibleWindows {
            lastAllRejectedScan = diagnostics
            if !lastScanDiagnostics.rejectedAllVisibleWindows {
                Self.logger.error("AX inventory rejected all windows native=\(diagnostics.onScreenNativeWindowCount) AX=\(diagnostics.enumeratedAXWindowCount) reasons=\(diagnostics.rejectionSummary, privacy: .public)")
            }
        }
        lastScanDiagnostics = diagnostics
        let focusedSnapshot = frontmostPID == NSWorkspace.shared.frontmostApplication?.processIdentifier
            ? frontmostPID.flatMap { diagnostics.completePIDs.contains($0) ? enumerationBatch.snapshot(pid: $0) : nil } : nil
        // Never reselect an excluded surface from retained, older inventory.
        // An unknown focused element may have appeared after the window list.
        let scannedFocus = focusedSnapshot?.focusedElement.flatMap { element in
            result.contains { CFEqual($0.element, element) } ? element : nil
        }
        if let focusedSnapshot, focusedSnapshot.focusedReadIsComplete {
            if let scannedFocus { lastScanFocusRead = .window(scannedFocus) }
            else if let element = focusedSnapshot.focusedElement,
                    !focusedSnapshot.windows.contains(where: { CFEqual($0.element, element) }) {
                lastScanFocusRead = .incomplete
            } else { lastScanFocusRead = .none }
        } else { lastScanFocusRead = .incomplete }
        if focusRevision == focusRevisionAtScan {
            for app in applications where diagnostics.completePIDs.contains(app.processIdentifier) {
                if let snapshot = enumerationBatch.snapshot(pid: app.processIdentifier), snapshot.focusedReadIsComplete {
                    focusedElementsByPID[app.processIdentifier] = snapshot.focusedElement
                }
            }
            if lastScanFocusRead.isComplete { inventoryFocusedElement = scannedFocus }
        }
        completion(result, scannedFocus)
        }
    }

    // Publish only after the tracker accepts the batch and resolves live IDs.
    // An expired scan must not resurrect a terminated app in the focus cache.
    func acceptInventory(_ windows: some Sequence<ManagedWindow>,
                         scope: WindowScanScope, running: Set<pid_t>) {
        let scan = lastScanDiagnostics
        inventoryWindows.removeAll { window in
            guard let pid = window.identity.processIdentifier else { return scope == .all }
            guard scope.includes(pid), !scan.stalePIDs.contains(pid) else { return false }
            return usesInjectedInventory || scan.completePIDs.contains(pid) || !running.contains(pid)
        }
        inventoryWindows.append(contentsOf: windows)
    }

    /// Reads focus without blocking the main thread.
    func focusedWindow(completion: @escaping (ManagedWindow?) -> Void) {
        focusedWindowRead { window, _ in completion(window) }
    }

    /// The outline watchdog needs exact focus, not a full window metadata snapshot.
    func focusedElementRead(processIdentifier: pid_t? = nil, completion: @escaping (AXFocusRead) -> Void) {
        outlineFocusProcessIdentifier = processIdentifier
        if let focusedElementProvider { focusedElementProvider(completion); return }
        let compare = processIdentifier != nil && comparedOutlineFocusPID != processIdentifier
        comparedOutlineFocusPID = processIdentifier
        focusQueue.async(execute: DispatchWorkItem { [weak self] in
            // Pin the read to the same frontmost PID that the tracker verifies on return.
            let read = AXFocusRead.readFocusedWindow(timeout: WindowTracker.focusBoundaryTimeout,
                                                    processIdentifier: processIdentifier)
            let comparison = compare ? AXFocusRead.readFocusedWindow(timeout: WindowTracker.focusBoundaryTimeout) : nil
            DispatchQueue.main.async(execute: DispatchWorkItem { [weak self] in
                self?.outlineFocusLastRead = "pid=\(processIdentifier ?? 0) result=\(read.diagnosticOutcome)"
                if let comparison {
                    self?.outlineFocusComparison = "pid=\(processIdentifier ?? 0) application=\(read.diagnosticOutcome) system=\(comparison.diagnosticOutcome)"
                }
                completion(read)
            })
        })
    }

    /// Enrich only a previously unknown exact focused element; unsupported panels
    /// are authoritative absence, whereas failed reads preserve the last focus.
    func focusedWindowRead(element: AXUIElement, completion: @escaping (ManagedWindow?, AXFocusRead) -> Void) {
        let resolver = windowIDResolver
        focusQueue.async(execute: DispatchWorkItem { [weak self] in
            let raw = AXWindowSnapshot.capture(element, resolver: resolver)
            DispatchQueue.main.async(execute: DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.outlineFocusEnrichment = "role=\(raw?.role ?? "none") subrole=\(raw?.subrole ?? "none") window=\(raw?.directID ?? 0) exclusion=\(raw?.exclusionReason ?? "none")"
                if let raw, self.exclusionReason(for: raw) != nil { completion(nil, .none) }
                else if let raw, let window = self.managedWindow(snapshot: raw) {
                    completion(window, .window(element))
                } else { completion(nil, .incomplete) }
            })
        })
    }

    func focusedWindowRead(completion: @escaping (ManagedWindow?, AXFocusRead) -> Void) {
        let requestedPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        focusQueue.async(execute: DispatchWorkItem { [weak self] in
            let focus = requestedPID.map { AXFocusRead.readFocusedWindow(timeout: 0.2, processIdentifier: $0) } ?? .none
            let raw = focus.element.flatMap { focused in
                self.flatMap { AXWindowSnapshot.capture(focused, resolver: $0.windowIDResolver) }
            }
            DispatchQueue.main.async(execute: DispatchWorkItem {
                let window = raw.flatMap { self?.managedWindow(snapshot: $0) }
                let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard frontmostPID == requestedPID else { completion(nil, .incomplete); return }
                if let window, window.identity.processIdentifier == frontmostPID {
                    completion(window, .window(window.element))
                } else if case .none = focus {
                    completion(nil, .none)
                } else if let raw, self?.exclusionReason(for: raw) != nil {
                    completion(nil, .none)
                } else { completion(nil, .incomplete) }
            })
        })
    }

    func clearFocusedWindow() {
        focusRevision &+= 1
        inventoryFocusedElement = nil
    }

    func forgetWindow(element: AXUIElement) {
        metadataRequests.invalidate(element: element)
        focusRevision &+= 1
        if !destroyedElements.contains(where: { CFEqual($0, element) }) { destroyedElements.append(element) }
        inventoryWindows.removeAll { CFEqual($0.element, element) }
        if inventoryFocusedElement.map({ CFEqual($0, element) }) == true { inventoryFocusedElement = nil }
        focusedElementsByPID = focusedElementsByPID.filter { !CFEqual($0.value, element) }
    }

    func noteFocusedWindow(_ window: ManagedWindow) {
        guard !destroyedElements.contains(where: { CFEqual($0, window.element) }) else { return }
        focusRevision &+= 1
        inventoryFocusedElement = window.element
        if let pid = window.identity.processIdentifier { focusedElementsByPID[pid] = window.element }
        noteIncrementalWindow(window)
    }

    func focusedWindow() -> ManagedWindow? {
        guard let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let focused = inventoryFocusedElement.flatMap({ element in
                  inventoryWindows.first { CFEqual($0.element, element) }
              }), focused.identity.processIdentifier == frontmostPID else { return nil }
        return focused
    }

    func focusedWindow(processIdentifier: pid_t) -> ManagedWindow? {
        focusedElementsByPID[processIdentifier].flatMap { element in
            inventoryWindows.first { CFEqual($0.element, element) }
        }
    }

    func focusedWindow(element: AXUIElement) -> ManagedWindow? {
        inventoryWindows.first { CFEqual($0.element, element) }
    }

    func readMetadata(element: AXUIElement, completion: @escaping AXMetadataRequests.Completion) {
        guard let generation = metadataRequests.begin(element: element, completion: completion) else { return }
        startMetadataRead(element: element, generation: generation)
    }

    private func startMetadataRead(element: AXUIElement, generation: UUID) {
        let resolver = windowIDResolver
        DispatchQueue.global(qos: .userInitiated).async(execute: DispatchWorkItem { [weak self] in
            let raw = AXWindowSnapshot.capture(element, resolver: resolver)
            DispatchQueue.main.async(execute: DispatchWorkItem { [weak self] in
                guard let self else { return }
                switch self.metadataRequests.finish(element: element, generation: generation) {
                case .reread(let next): self.startMetadataRead(element: element, generation: next)
                case .deliver(let completion): completion(raw)
                case nil: break
                }
            })
        })
    }

    // Title and minimize callbacks already identify an exact live element. Keep
    // its Space membership and identity without querying the whole WindowServer.
    func updatingMetadata(of window: ManagedWindow, from raw: AXWindowSnapshot) -> ManagedWindow? {
        guard CFEqual(window.element, raw.element), exclusionReason(for: raw) == nil,
              raw.directID == nil || window.identity.cgWindowID == nil || raw.directID == window.identity.cgWindowID
        else { return nil }
        var updated = window
        updated.title = raw.title
        updated.identity.titleHint = normalizedTitleHint(raw.title)
        updated.identity.axRole = raw.role
        updated.identity.axSubrole = raw.subrole
        updated.identity.stableIdentifier = raw.identifier
        updated.identity.documentURL = raw.document
        updated.isMinimized = raw.isMinimized
        updated.isFullScreen = raw.attributes["AXFullScreen"] as? Bool == true
        updated.observedFrame = raw.frame
        return updated
    }

    func noteIncrementalWindow(_ window: ManagedWindow) {
        if let index = inventoryWindows.firstIndex(where: { CFEqual($0.element, window.element) }) {
            inventoryWindows[index] = window
        } else { inventoryWindows.append(window) }
    }

    private static func level(of number: UInt32, pid: pid_t, in rows: [[String: Any]]) -> Int? {
        let row = rows.first {
            ($0[kCGWindowNumber as String] as? UInt32) == number
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        }
        return (row?[kCGWindowLayer as String] as? NSNumber)?.intValue
    }

    private func exclusionReason(for raw: AXWindowSnapshot) -> String? {
        if let reason = raw.exclusionReason { return reason }
        var pid: pid_t = 0
        guard AXUIElementGetPid(raw.element, &pid) == .success,
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
        return WindowQuirkPolicy.exclusionReason(bundleIdentifier: bundle, snapshot: raw,
            level: raw.directID.flatMap { number in
                Self.level(of: number, pid: pid, in: windowMetadata(number: number))
            })
    }

    func managedWindow(snapshot raw: AXWindowSnapshot, quartzID: UInt32? = nil) -> ManagedWindow? {
        guard exclusionReason(for: raw) == nil, !destroyedElements.contains(where: { CFEqual($0, raw.element) }) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(raw.element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              let bundle = app.bundleIdentifier else { return nil }
        if bundle == Bundle.main.bundleIdentifier, raw.identifier != "ZonalSettingsWindow" { return nil }
        // A single notification cannot establish which sibling owns a heuristic
        // candidate. Only a complete inventory can assign a new fallback number.
        let id = quartzID ?? raw.directID ?? focusedWindow(element: raw.element)?.identity.cgWindowID
        if let id, let occupied = window(cgWindowID: id), !CFEqual(occupied.element, raw.element) { return nil }
        let onScreen = id.map { number in
            windowMetadata(number: number).contains {
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                    && ($0[kCGWindowNumber as String] as? UInt32) == number
                    && ($0[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
            }
        } ?? false
        let identity = WindowIdentity(bundleIdentifier: bundle, processIdentifier: pid, cgWindowID: id,
                                      axRole: raw.role, axSubrole: raw.subrole, observedOrder: 0,
                                      stableIdentifier: raw.identifier, documentURL: raw.document,
                                      titleHint: normalizedTitleHint(raw.title),
                                      sessionID: sessionID(for: raw.element, pid: pid, windowID: id))
        return ManagedWindow(id: liveWindowID(for: raw.element, pid: pid, windowID: id),
                             identity: identity, appName: app.localizedName ?? bundle,
                             title: raw.title, icon: highResolutionIcon(for: app), element: raw.element,
                             isOnCurrentSpace: onScreen,
                             isMinimized: raw.isMinimized,
                             idResolutionSource: raw.directID != nil ? .direct : id != nil ? .publicHeuristic : .sessionOnly,
                             observedFrame: raw.frame, isFullScreen: raw.attributes["AXFullScreen"] as? Bool == true)
    }

    func window(at point: CGPoint, completion: @escaping (ManagedWindow?) -> Void) {
        let id = WindowHitTestPolicy.windowID(in: cgWindowMetadata(onScreenOnly: true), at: point,
                                              excludingProcessIdentifier: ProcessInfo.processInfo.processIdentifier)
        guard let id else { completion(nil); return }
        window(cgWindowID: id, completion: completion)
    }

    func window(cgWindowID: UInt32, completion: @escaping (ManagedWindow?) -> Void) {
        if let cached = window(cgWindowID: cgWindowID) { completion(cached); return }
        let current = cgWindowMetadata(onScreenOnly: true)
        let metadata = current.contains { ($0[kCGWindowNumber as String] as? UInt32) == cgWindowID }
            ? current : cgWindowMetadata(onScreenOnly: false)
        guard let info = metadata.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == cgWindowID }),
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else {
            completion(nil); return
        }
        let targetBounds = bounds(from: info)
        let title = info[kCGWindowName as String] as? String
        let resolver = windowIDResolver
        DispatchQueue.global(qos: .userInitiated).async(execute: DispatchWorkItem { [weak self] in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            var value: CFTypeRef?
            var snapshots: [AXWindowSnapshot] = []
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
               let elements = value as? [AXUIElement] {
                let captured = elements.compactMap { AXWindowSnapshot.capture($0, resolver: resolver) }
                // A missing sibling makes fallback identity ambiguous even if the rest match.
                if captured.count == elements.count { snapshots = captured.filter(\.isStandard) }
            }
            let fallback = Set(snapshots.indices.filter { index in
                let raw = snapshots[index]
                return targetBounds.flatMap { bounds in raw.frame.map { $0.isClose(to: bounds) } } == true
                    || (title != nil && raw.title == title)
            })
            let index = WindowIDResolver.uniqueCandidateIndex(targetWindowID: cgWindowID,
                                                              directWindowIDs: snapshots.map(\.directID),
                                                              fallbackMatches: fallback)
            let raw = index.map { snapshots[$0] }
            DispatchQueue.main.async(execute: DispatchWorkItem { [weak self] in
                completion(raw.flatMap { self?.managedWindow(snapshot: $0, quartzID: cgWindowID) })
            })
        })
    }

    func window(at point: CGPoint) -> ManagedWindow? {
        guard let windowID = WindowHitTestPolicy.windowID(in: cgWindowMetadata(onScreenOnly: true), at: point,
                                                         excludingProcessIdentifier: ProcessInfo.processInfo.processIdentifier) else {
            return nil
        }

        return window(cgWindowID: windowID)
    }

    func window(cgWindowID: UInt32) -> ManagedWindow? {
        inventoryWindows.first { $0.identity.cgWindowID == cgWindowID }
    }

    func frontmostWindow() -> ManagedWindow? {
        guard let windowID = WindowHitTestPolicy.windowID(in: cgWindowMetadata(onScreenOnly: true),
                                                         excludingProcessIdentifier: ProcessInfo.processInfo.processIdentifier) else {
            return nil
        }

        return window(cgWindowID: windowID)
    }

    private func highResolutionIcon(for app: NSRunningApplication?) -> NSImage? {
        guard let app else { return nil }
        let cacheKey = app.bundleIdentifier ?? app.bundleURL?.path ?? String(app.processIdentifier)
        if let cached = switcherIconCache[cacheKey] {
            return cached
        }

        let source = app.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? app.icon
        guard let source else { return nil }
        var proposedRect = CGRect(x: 0, y: 0, width: 256, height: 256)
        guard let cgImage = source.cgImage(
            forProposedRect: &proposedRect,
            context: nil,
            hints: nil
        ) else {
            switcherIconCache[cacheKey] = source
            return source
        }

        let icon = NSImage(cgImage: cgImage, size: NSSize(width: 64, height: 64))
        icon.isTemplate = false
        switcherIconCache[cacheKey] = icon
        return icon
    }

    func bestMatch(for assignment: WindowAssignment, in windows: [ManagedWindow]) -> ManagedWindow? {
        bestMatch(for: assignment.identity, in: windows)
    }

    func bestMatch(for identity: WindowIdentity, in windows: [ManagedWindow]) -> ManagedWindow? {
        switch match(for: identity.fingerprint, liveHint: identity, in: windows) {
        case .exact(let window), .confident(let window):
            return window
        case .ambiguous, .unmatched:
            return nil
        }
    }

    func match(
        for fingerprint: PersistentWindowFingerprint,
        liveHint: WindowIdentity? = nil,
        in windows: [ManagedWindow]
    ) -> WindowMatchResult {
        if let liveHint,
           let exact = windows.first(where: {
               liveHint.matchesSameLiveWindow(as: $0.identity)
           }) {
            return .exact(exact)
        }

        let candidates = windows.filter {
            $0.identity.bundleIdentifier == fingerprint.bundleIdentifier
        }
        guard !candidates.isEmpty else { return .unmatched }

        let scored = candidates.map { window -> (ManagedWindow, Int) in
            var score = 0
            if let stable = fingerprint.stableIdentifier,
               window.fingerprint.stableIdentifier == stable {
                score += 100
            }
            if let document = fingerprint.documentURL,
               window.fingerprint.documentURL == document {
                score += 90
            }
            if window.fingerprint.axRole == fingerprint.axRole {
                score += 8
            }
            if window.fingerprint.axSubrole == fingerprint.axSubrole {
                score += 8
            }
            if let titleHint = fingerprint.titleHint,
               window.fingerprint.titleHint == titleHint {
                score += 12
            }
            return (window, score)
        }.sorted { $0.1 > $1.1 }

        guard let best = scored.first, best.1 >= 20 else {
            return candidates.count == 1 ? .unmatched : .ambiguous
        }
        if scored.count > 1, scored[1].1 == best.1 {
            return .ambiguous
        }
        return .confident(best.0)
    }

    func assignment(_ assignment: WindowAssignment, matches window: ManagedWindow) -> Bool {
        if assignment.identity.matchesSameLiveWindow(as: window.identity) {
            return true
        }
        switch match(for: assignment.fingerprint, liveHint: assignment.identity, in: [window]) {
        case .exact, .confident:
            return true
        case .ambiguous, .unmatched:
            return false
        }
    }

    func elementsMatch(_ lhs: ManagedWindow, _ rhs: ManagedWindow) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    private func liveWindowID(
        for element: AXUIElement,
        pid: pid_t,
        windowID: UInt32?
    ) -> LiveWindowID {
        if let windowID {
            return .quartz(processIdentifier: pid, windowNumber: windowID)
        }
        return .session(
            processIdentifier: pid,
            id: fallbackSessionID(for: element, pid: pid)
        )
    }

    private func sessionID(
        for element: AXUIElement,
        pid: pid_t,
        windowID: UInt32?
    ) -> UUID? {
        guard windowID == nil else { return nil }
        return fallbackSessionID(for: element, pid: pid)
    }

    private func fallbackSessionID(for element: AXUIElement, pid: pid_t) -> UUID {
        if let existing = fallbackWindowIDsByPID[pid]?.first(where: {
            CFEqual($0.element, element)
        }) {
            return existing.id
        }
        let id = UUID()
        fallbackWindowIDsByPID[pid, default: []].append((element, id))
        return id
    }

    func currentSpaceFrames() -> [LiveWindowID: CGRect] {
        var result: [LiveWindowID: CGRect] = [:]
        for info in cgWindowMetadata(onScreenOnly: true) {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let number = info[kCGWindowNumber as String] as? UInt32,
                  let frame = bounds(from: info) else { continue }
            result[.quartz(processIdentifier: pid, windowNumber: number)] = frame
        }
        return result
    }

    private func windowMetadata(number: UInt32) -> [[String: Any]] {
        CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]] ?? []
    }

    func cgBounds(for window: ManagedWindow) -> CGRect? {
        guard let windowID = window.identity.cgWindowID, let pid = window.identity.processIdentifier else { return nil }
        return windowMetadata(number: windowID)
            .first { info in
                (info[kCGWindowNumber as String] as? UInt32) == windowID
                    && (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
            }
            .flatMap(bounds(from:))
    }

    private func cgWindowMetadata(onScreenOnly: Bool) -> [[String: Any]] {
        var options: CGWindowListOption = [.excludeDesktopElements]
        if onScreenOnly {
            options.insert(.optionOnScreenOnly)
        } else {
            options.insert(.optionAll)
        }
        return CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// Reserve all direct and retained identities before considering any heuristic.
    /// Two AX siblings claiming the same Quartz candidate both stay session-only.
    func resolveInventoryIDs(_ snapshots: [AXWindowSnapshot], pid: pid_t, known: [ManagedWindow],
                             onScreen: [[String: Any]], allSpaces: () -> [[String: Any]]) -> [ResolvedWindowID] {
        let direct = Dictionary(grouping: snapshots.compactMap(\.directID), by: { $0 })
        let occupied = Dictionary(grouping: known, by: \.identity.cgWindowID)
        let reserved = Set(direct.keys).union(occupied.keys.compactMap { $0 })
        let unresolved = ResolvedWindowID(windowID: nil, source: .sessionOnly)
        let proposed = snapshots.map { raw -> ResolvedWindowID in
            if let id = raw.directID {
                guard direct[id]?.count == 1,
                      occupied[id]?.contains(where: { !CFEqual($0.element, raw.element) }) != true
                else { return unresolved }
                return ResolvedWindowID(windowID: id, source: .direct)
            }
            if let prior = known.first(where: { CFEqual($0.element, raw.element) }),
               let id = prior.identity.cgWindowID {
                guard direct[id] == nil else { return unresolved }
                return ResolvedWindowID(windowID: id, source: .publicHeuristic)
            }
            // Event discovery has no sibling inventory. Give its session-only
            // windows the same unique-match check as new windows on a full scan.
            let rows = raw.isMinimized ? allSpaces() : onScreen
            guard let id = publicHeuristicWindowID(for: raw, pid: pid, metadata: rows, excluding: reserved)
            else { return unresolved }
            return ResolvedWindowID(windowID: id, source: .publicHeuristic)
        }
        // The common case needs no second pass. Duplicate direct claims were rejected above.
        if direct.count == snapshots.count { return proposed }
        let claims = Dictionary(grouping: proposed.compactMap(\.windowID), by: { $0 })
        return proposed.map { result in
            guard let id = result.windowID, claims[id]?.count == 1 else { return unresolved }
            return result
        }
    }

    private func publicHeuristicWindowID(for raw: AXWindowSnapshot, pid: pid_t,
                                         metadata: [[String: Any]], excluding reserved: Set<UInt32>) -> UInt32? {
        let frame = raw.frame
        let title = raw.title.flatMap { $0.isEmpty ? nil : $0 }
        guard frame != nil || title != nil else { return nil }
        let matches = metadata.filter { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let id = info[kCGWindowNumber as String] as? UInt32, !reserved.contains(id),
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = bounds(from: info), bounds.width > 1, bounds.height > 1 else { return false }
            if (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
               (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 0 { return false }
            if let frame { return bounds.isClose(to: frame) }
            return (info[kCGWindowName as String] as? String) == title
        }
        if matches.count == 1 { return matches[0][kCGWindowNumber as String] as? UInt32 }
        guard let title else { return nil }
        let titled = matches.filter { ($0[kCGWindowName as String] as? String) == title }
        return titled.count == 1 ? titled[0][kCGWindowNumber as String] as? UInt32 : nil
    }

    private func bounds(from metadata: [String: Any]) -> CGRect? {
        guard let dictionary = metadata[kCGWindowBounds as String] as? [String: Any] else {
            return nil
        }
        return CGRect(dictionaryRepresentation: dictionary as CFDictionary)
    }

    private func normalizedTitleHint(_ title: String?) -> String? {
        guard let title else { return nil }
        let normalized = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        return String(normalized.prefix(160))
    }
}

private extension CGRect {
    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) <= 2
            && abs(minY - other.minY) <= 2
            && abs(width - other.width) <= 2
            && abs(height - other.height) <= 2
    }
}
