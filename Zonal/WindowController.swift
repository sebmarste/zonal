import AppKit
import ApplicationServices
import OSLog

enum WindowPlacementReason: String {
    case zoneDrop
    case restore
    case undo
    case assignment
    case focusTransition
    case zoneReflow
    case unspecified
}

struct WindowPlacementRetryPolicy: Equatable {
    var settleDelay: TimeInterval = 0.12
    var maximumWrites = 2
    var suppressionGrace: TimeInterval = 0.5

    var suppressionDuration: TimeInterval {
        settleDelay * Double(maximumWrites) + suppressionGrace
    }
}

struct WindowSizeConstraints: Equatable {
    var minimumWidth: CGFloat? = nil
    var maximumWidth: CGFloat? = nil
    var minimumHeight: CGFloat? = nil
    var maximumHeight: CGFloat? = nil
}

enum AXPlacementWrite: Equatable {
    case moved
    case resized
    case failed(AXError)
}

struct WindowConstraintMemory {
    private struct Observation {
        let job: AXPlacementJob
        let actual: CGRect
        let observedAt: TimeInterval

        func matches(_ next: AXPlacementJob, actual frame: CGRect) -> Bool {
            job.pid == next.pid && CFEqual(job.element, next.element)
                && job.target == next.target && job.container == next.container
                && actual.matchesPlacement(to: frame, sizeTolerance: 0.01)
        }
    }

    private var candidates: [LiveWindowID: Observation] = [:]
    private var confirmed: [LiveWindowID: Observation] = [:]
    var count: Int { confirmed.count }

    // Only deduplicate an exact, recently verified refusal. A snapped size does
    // not establish a general minimum or maximum across layouts or displays.
    mutating func isKnownRefusal(_ job: AXPlacementJob, current: CGRect?,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        candidates.removeValue(forKey: job.windowID)
        guard let last = confirmed[job.windowID], let current,
              now >= last.observedAt, now - last.observedAt < 5,
              last.matches(job, actual: current) else {
            confirmed.removeValue(forKey: job.windowID)
            return false
        }
        return true
    }

    mutating func observe(_ job: AXPlacementJob, initial: CGRect?, actual: CGRect, write: AXPlacementWrite,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> WindowSizeConstraints? {
        let id = job.windowID
        let previous = candidates.removeValue(forKey: id)
        let requested = job.target
        let refusedWidth = abs(actual.width - requested.width) > 2
        let refusedHeight = abs(actual.height - requested.height) > 2
        // A dropped request may report success. Require evidence that every
        // refused axis actually resized during this job before caching a limit.
        guard write == .resized, let initial, refusedWidth || refusedHeight,
              !refusedWidth || abs(initial.width - actual.width) > 0.01,
              !refusedHeight || abs(initial.height - actual.height) > 0.01,
              actual.size.width > 0, actual.size.height > 0,
              actual.width.isFinite, actual.height.isFinite else { return nil }

        // A constrained window may be intentionally centered or trailing-aligned.
        let origin = WindowPlacementGeometry().position(for: requested, actualSize: actual.size, in: job.container)
        guard abs(actual.minX - origin.x) <= 0.01, abs(actual.minY - origin.y) <= 0.01 else { return nil }
        let observation = Observation(job: job, actual: actual, observedAt: now)
        guard let previous, previous.job.token == job.token, previous.matches(job, actual: actual) else {
            candidates[id] = observation
            return nil
        }
        confirmed[id] = observation
        return WindowSizeConstraints(
            minimumWidth: refusedWidth && actual.width > requested.width ? actual.width : nil,
            maximumWidth: refusedWidth && actual.width < requested.width ? actual.width : nil,
            minimumHeight: refusedHeight && actual.height > requested.height ? actual.height : nil,
            maximumHeight: refusedHeight && actual.height < requested.height ? actual.height : nil
        )
    }

    mutating func forget(_ windowID: LiveWindowID) {
        candidates.removeValue(forKey: windowID)
        confirmed.removeValue(forKey: windowID)
    }

    mutating func retain(_ liveIDs: Set<LiveWindowID>) {
        candidates = candidates.filter { liveIDs.contains($0.key) }
        confirmed = confirmed.filter { liveIDs.contains($0.key) }
    }
}

struct AXPlacementJob: @unchecked Sendable {
    var token: UUID
    var windowID: LiveWindowID
    var pid: pid_t
    var element: AXUIElement
    var target: CGRect
    var container: CGRect?
    var verifyImmediately = false
}

struct AXPlacementResult: @unchecked Sendable {
    var token: UUID
    var windowID: LiveWindowID
    var outcome: WindowPlacementOutcome
    var actual: CGRect?
    var writes: Int
    var learnedConstraint: WindowSizeConstraints?
}

final class AXPlacementResultSink: Sendable {
    let deliver: @Sendable (AXPlacementResult) -> Void

    init(deliver: @escaping @Sendable (AXPlacementResult) -> Void) {
        self.deliver = deliver
    }
}

protocol AXPlacementAccess: Sendable {
    func prepare(_ element: AXUIElement)
    func frame(of element: AXUIElement) -> CGRect?
    /// False means the original Enhanced UI state could not be verified.
    func withBatch(pid: pid_t, needsAdjustment: () -> Bool, perform: () -> Void) -> Bool
    var pendingRestoreCount: Int { get }
    func apply(_ frame: CGRect, container: CGRect?, to element: AXUIElement, isCurrent: () -> Bool) -> AXPlacementWrite
}

extension AXPlacementAccess {
    func withBatch(pid: pid_t, needsAdjustment: () -> Bool, perform: () -> Void) -> Bool {
        perform()
        return true
    }

    var pendingRestoreCount: Int { 0 }
}

final class AXPlacementScheduler: @unchecked Sendable {
    private final class AppLane: @unchecked Sendable {
        let queue: DispatchQueue
        var pending: [LiveWindowID: AXPlacementJob] = [:]
        var isScheduled = false
        // Accessed only on queue. Keep this lane registered until recovery finishes.
        var recoveryID: UUID?

        init(pid: pid_t) {
            queue = DispatchQueue(label: "com.sebmarste.zonal.ax.place.\(pid)", qos: .userInitiated)
        }
    }

    private let lock = NSLock()
    private let policy: WindowPlacementRetryPolicy
    private let sink: AXPlacementResultSink
    private let access: any AXPlacementAccess
    private let waitForSettle: @Sendable (TimeInterval) -> Void
    private let recoveryDelays: [TimeInterval]
    private var lanes: [pid_t: AppLane] = [:]
    private var currentTokens: [LiveWindowID: UUID] = [:]
    private var constraints = WindowConstraintMemory()

    init(policy: WindowPlacementRetryPolicy, sink: AXPlacementResultSink, access: any AXPlacementAccess = SystemAXPlacementAccess(),
         recoveryDelays: [TimeInterval] = [0.25, 1, 4],
         waitForSettle: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.policy = policy
        self.sink = sink
        self.access = access
        self.recoveryDelays = recoveryDelays
        self.waitForSettle = waitForSettle
    }

    func submit(_ job: AXPlacementJob) { submit([job]) }

    // Publish a restore plan atomically so a worker cannot start its first
    // verification wait while the main actor is still submitting siblings.
    func submit(_ jobs: [AXPlacementJob]) {
        var ready: [(pid_t, AppLane)] = []
        lock.lock()
        for job in jobs {
            currentTokens[job.windowID] = job.token
            let lane = lanes[job.pid] ?? AppLane(pid: job.pid)
            lanes[job.pid] = lane
            lane.pending[job.windowID] = job
            if !lane.isScheduled {
                lane.isScheduled = true
                ready.append((job.pid, lane))
            }
        }
        lock.unlock()
        for (pid, lane) in ready {
            lane.queue.async { [weak self, weak lane] in
                guard let self, let lane else { return }
                self.drain(lane, pid: pid)
            }
        }
    }

    func cancel(windowID: LiveWindowID, forgetConstraint: Bool = false) {
        lock.lock()
        currentTokens.removeValue(forKey: windowID)
        for lane in lanes.values { lane.pending.removeValue(forKey: windowID) }
        if forgetConstraint { constraints.forget(windowID) }
        lock.unlock()
    }

    func diagnosticSummary() -> String {
        let restores = access.pendingRestoreCount
        lock.lock()
        defer { lock.unlock() }
        let queued = lanes.values.reduce(0) { $0 + $1.pending.count }
        return "Placement scheduler: lanes=\(lanes.count) queued=\(queued) learnedConstraints=\(constraints.count) pendingEnhancedUI=\(restores)"
    }

    func retainWindows(_ liveIDs: Set<LiveWindowID>) {
        lock.lock()
        defer { lock.unlock() }
        currentTokens = currentTokens.filter { liveIDs.contains($0.key) }
        constraints.retain(liveIDs)
        for lane in lanes.values {
            lane.pending = lane.pending.filter { liveIDs.contains($0.key) }
        }
    }

    private func drain(_ lane: AppLane, pid: pid_t) {
        while true {
            lock.lock()
            let jobs = Array(lane.pending.values)
            lane.pending.removeAll()
            if jobs.isEmpty {
                lane.isScheduled = false
                if lane.recoveryID == nil { lanes.removeValue(forKey: pid) }
                lock.unlock()
                return
            }
            lock.unlock()
            run(jobs, pid: pid, lane: lane)
        }
    }

    // Let a temporarily stalled app recover even when there are no more moves.
    // A successful batch supersedes any timer, and a new batch shares its queue.
    private func scheduleRecovery(pid: pid_t, lane: AppLane, attempt: Int = 0) {
        guard attempt < recoveryDelays.count else {
            Logger(subsystem: "com.sebmarste.zonal", category: "WindowPlacement")
                .error("Enhanced UI restore still unconfirmed for pid=\(pid) after delayed retries")
            return
        }
        let id = UUID()
        lane.recoveryID = id
        lane.queue.asyncAfter(deadline: .now() + recoveryDelays[attempt]) { [self, lane] in
            guard lane.recoveryID == id else { return }
            lane.recoveryID = nil
            let restored = access.withBatch(pid: pid, needsAdjustment: { false }, perform: {})
            ZonalPerformance.shared.record("ax.restoreRetry", pid: pid, detail: "attempt=\(attempt + 1) restored=\(restored)")
            if !restored { scheduleRecovery(pid: pid, lane: lane, attempt: attempt + 1) }
            lock.withLock {
                if !lane.isScheduled && lane.recoveryID == nil { lanes.removeValue(forKey: pid) }
            }
        }
    }

    private func run(_ jobs: [AXPlacementJob], pid: pid_t, lane: AppLane) {
        var pending: [AXPlacementJob] = []
        var initialFrames: [LiveWindowID: CGRect] = [:]
        for job in jobs where isCurrent(job) {
            access.prepare(job.element)
            let current = readFrame(job, stage: "preflight")
            let knownRefusal = lock.withLock {
                currentTokens[job.windowID] == job.token && constraints.isKnownRefusal(job, current: current)
            }
            if PlacementNoOpPolicy.shouldSkip(actual: current, target: job.target) {
                finish(job, .placed, current, writes: 0)
            } else if knownRefusal || policy.maximumWrites == 0 {
                finish(job, .constrained, current, writes: 0)
            } else {
                pending.append(job)
                initialFrames[job.windowID] = current
            }
        }

        for attempt in 0..<policy.maximumWrites {
            guard !pending.isEmpty else { return }
            var written: [(AXPlacementJob, AXPlacementWrite)] = []
            let restored = access.withBatch(pid: pid, needsAdjustment: { pending.contains(where: isCurrent) }) {
                for job in pending {
                    guard isCurrent(job) else {
                        finish(job, .superseded, nil, writes: attempt)
                        continue
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    ZonalPerformance.shared.observePlacement(window: job.windowID, target: job.target)
                    let write = access.apply(job.target, container: job.container, to: job.element,
                                             isCurrent: { self.isCurrent(job) })
                    ZonalPerformance.shared.record("placement.write", pid: pid, window: job.windowID,
                        duration: ProcessInfo.processInfo.systemUptime - start,
                        detail: "attempt=\(attempt + 1) result=\(write)")
                    written.append((job, write))
                }
            }
            if restored { lane.recoveryID = nil }
            else if lane.recoveryID == nil { scheduleRecovery(pid: pid, lane: lane) }

            // Release the application-wide Enhanced UI override before settling.
            // Verify each window independently and retry only unresolved frames.
            pending.removeAll(keepingCapacity: true)
            let writes = attempt + 1
            let delayed = written.filter { job, _ in
                guard isCurrent(job) else {
                    finish(job, .superseded, nil, writes: writes)
                    return false
                }
                if job.verifyImmediately, let actual = readFrame(job, stage: "immediate"),
                   actual.matchesPlacement(to: job.target) {
                    finish(job, .placed, actual, writes: writes)
                    return false
                }
                return true
            }
            if !delayed.isEmpty && policy.settleDelay > 0 {
                let start = ProcessInfo.processInfo.systemUptime
                waitForSettle(policy.settleDelay)
                ZonalPerformance.shared.record("placement.settle", pid: pid,
                    duration: ProcessInfo.processInfo.systemUptime - start, detail: "count=\(delayed.count)")
            }
            for (job, write) in delayed {
                guard isCurrent(job) else {
                    finish(job, .superseded, nil, writes: writes)
                    continue
                }
                guard let actual = readFrame(job, stage: "verification") else {
                    finish(job, .constrained, nil, writes: writes)
                    continue
                }
                if actual.matchesPlacement(to: job.target) {
                    finish(job, .placed, actual, writes: writes)
                    continue
                }
                let learned = lock.withLock {
                    currentTokens[job.windowID] == job.token
                        ? constraints.observe(job, initial: initialFrames[job.windowID], actual: actual, write: write) : nil
                }
                if writes == policy.maximumWrites || learned != nil {
                    finish(job, .constrained, actual, writes: writes, learned: learned)
                } else {
                    pending.append(job)
                }
            }
        }
    }

    private func readFrame(_ job: AXPlacementJob, stage: String) -> CGRect? {
        let start = ProcessInfo.processInfo.systemUptime
        let frame = access.frame(of: job.element)
        ZonalPerformance.shared.record("placement.read", pid: job.pid, window: job.windowID,
            duration: ProcessInfo.processInfo.systemUptime - start,
            detail: "stage=\(stage) available=\(frame != nil)")
        return frame
    }

    private func isCurrent(_ job: AXPlacementJob) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentTokens[job.windowID] == job.token
    }

    private func finish(_ job: AXPlacementJob, _ outcome: WindowPlacementOutcome, _ actual: CGRect?,
                        writes: Int, learned: WindowSizeConstraints? = nil) {
        let current = lock.withLock {
            guard currentTokens[job.windowID] == job.token else { return false }
            currentTokens.removeValue(forKey: job.windowID)
            return true
        }
        let resolved = current ? outcome : .superseded
        ZonalPerformance.shared.record("placement.result", pid: job.pid, window: job.windowID,
            detail: "outcome=\(resolved) writes=\(writes)")
        sink.deliver(AXPlacementResult(token: job.token, windowID: job.windowID, outcome: resolved,
            actual: current ? actual : nil, writes: writes, learnedConstraint: current ? learned : nil))
    }
}

// Self-AX calls enter AppKit directly rather than messaging another process.
enum AXThreadAccess {
    static func perform<T>(for element: AXUIElement, _ operation: () -> T) -> T {
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success,
           pid == ProcessInfo.processInfo.processIdentifier, !Thread.isMainThread {
            return DispatchQueue.main.sync(execute: operation)
        }
        return operation()
    }
}

final class SystemAXPlacementAccess: AXPlacementAccess, @unchecked Sendable {
    // Each PID has a single writer. Retain the original process object on
    // restore failure so a reused PID never inherits another app's override.
    private let lock = NSLock()
    private var pendingRestores: [pid_t: NSRunningApplication] = [:]
    var pendingRestoreCount: Int {
        lock.withLock { pendingRestores.values.filter { !$0.isTerminated }.count }
    }

    func prepare(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, 1)
    }

    func withBatch(pid: pid_t, needsAdjustment: () -> Bool, perform: () -> Void) -> Bool {
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated else {
            lock.withLock { pendingRestores[pid] = nil }
            perform()
            return true
        }
        let pending = lock.withLock {
            pendingRestores = pendingRestores.filter { !$0.value.isTerminated }
            return pendingRestores[pid]?.isEqual(owner) == true
        }
        guard pending || needsAdjustment() else {
            perform()
            return true
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let key = "AXEnhancedUserInterface" as CFString
        let restored = AXFrameAdjustment.perform(
            readEnhancedUI: {
                AXThreadAccess.perform(for: app) {
                    var value: CFTypeRef?
                    let status = ZonalPerformance.shared.measureAX("ax.readEnhancedUI", on: app) {
                        AXUIElementCopyAttributeValue(app, key, &value)
                    }
                    guard status == .success else { return nil }
                    return value as? Bool
                }
            },
            writeEnhancedUI: { enabled in
                AXThreadAccess.perform(for: app) {
                    ZonalPerformance.shared.measureAX(enabled ? "ax.restoreEnhancedUI" : "ax.disableEnhancedUI", on: app) {
                        AXUIElementSetAttributeValue(app, key, enabled ? kCFBooleanTrue : kCFBooleanFalse)
                    }
                }
            },
            restorePending: pending, stillRunning: {
                !owner.isTerminated && NSRunningApplication(processIdentifier: pid)?.isEqual(owner) == true
            }, needsAdjustment: needsAdjustment,
            adjustment: perform
        )
        lock.withLock { pendingRestores[pid] = restored ? nil : owner }
        return restored
    }

    func apply(_ frame: CGRect, container: CGRect?, to element: AXUIElement, isCurrent: () -> Bool) -> AXPlacementWrite {
        AXThreadAccess.perform(for: element) {
            var failure: AXError?
            var resized = false
            func set(_ attribute: String, _ value: AXValue?) -> Bool {
                guard let value else { failure = .illegalArgument; return false }
                let status = ZonalPerformance.shared.measureAX(attribute == kAXSizeAttribute ? "ax.resize" : "ax.move", on: element) {
                    AXUIElementSetAttributeValue(element, attribute as CFString, value)
                }
                if status != .success { failure = status }
                // An app can apply an attribute despite returning an AX error.
                // Keep the geometry sequence, but never learn from this write.
                return true
            }
            WindowPlacementGeometry().apply(frame, container: container,
                readFrame: { self.frame(of: element) },
                setSize: { requested in
                    var size = requested
                    resized = true
                    return set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
                },
                setPosition: { requested in
                    var point = requested
                    _ = set(kAXPositionAttribute, AXValueCreate(.cgPoint, &point))
                }, isCurrent: isCurrent)
            if let failure { return .failed(failure) }
            return resized ? .resized : .moved
        }
    }

    func frame(of element: AXUIElement) -> CGRect? {
        AXThreadAccess.perform(for: element) {
            let names = [kAXPositionAttribute, kAXSizeAttribute]
            var values: CFArray?
            let status = ZonalPerformance.shared.measureAX("ax.readFrame", on: element) {
                AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
            }
            guard status == .success,
                  let attributes = values as? [Any], attributes.count == names.count else { return nil }
            return AXWindowSnapshot(element: element,
                attributes: Dictionary(uniqueKeysWithValues: zip(names, attributes)), directID: nil).frame
        }
    }
}

// AppKit's Enhanced UI animations can undo interleaved size/position writes.
// Placement lanes serialize this short transaction per app; restore its prior mode.
enum AXFrameAdjustment {
    @discardableResult
    static func perform(readEnhancedUI: () -> Bool?, writeEnhancedUI: (Bool) -> AXError,
                        restorePending: Bool = false, stillRunning: () -> Bool = { true },
                        needsAdjustment: () -> Bool = { true },
                        waitForRetry: () -> Void = { Thread.sleep(forTimeInterval: 0.05) },
                        adjustment: () -> Void) -> Bool {
        let enabled = readEnhancedUI() == true
        guard enabled || restorePending else {
            adjustment()
            return true
        }
        // Reading AX may block long enough for every job to be cancelled.
        // Recovery-only calls must never turn off an already restored mode.
        if enabled {
            guard needsAdjustment(), stillRunning() else {
                adjustment()
                return true
            }
            _ = writeEnhancedUI(false)
        }
        adjustment()
        // AppKit sometimes applies a change but returns notImplemented. Check
        // the actual state before repeating an uncertain restoration.
        for attempt in 0..<2 {
            if attempt > 0 { waitForRetry() }
            guard stillRunning() else { return true }
            if attempt > 0 {
                if readEnhancedUI() == true { return true }
                guard stillRunning() else { return true }
            }
            _ = writeEnhancedUI(true)
            if readEnhancedUI() == true { return true }
        }
        return false
    }
}

enum WindowPlacementOutcome: Equatable {
    case placed
    case constrained
    case notSaved
    case cancelledByUser
    case superseded
}

struct WindowPlacementGeometry {
    func apply(_ frame: CGRect, container: CGRect?, readFrame: () -> CGRect?,
               setSize: (CGSize) -> Bool, setPosition: (CGPoint) -> Void, isCurrent: () -> Bool) {
        if let current = readFrame(), !needsResize(from: current.size, to: frame.size) {
            guard isCurrent() else { return }
            setPosition(position(for: frame, actualSize: current.size, in: container))
            return
        }
        guard isCurrent(), setSize(frame.size) else { return }
        let accepted = readFrame()?.size ?? frame.size
        guard isCurrent() else { return }
        // Make room at the requested origin before retrying growth clipped by a screen edge.
        setPosition(frame.origin)
        guard isCurrent(), setSize(frame.size) else { return }
        let finalSize = readFrame()?.size ?? accepted
        guard isCurrent() else { return }
        setPosition(position(for: frame, actualSize: finalSize, in: container))
    }

    func needsResize(from current: CGSize, to target: CGSize) -> Bool {
        // A one-point border edit changes each dimension by two points and still needs a resize.
        abs(current.width - target.width) > 0.01 || abs(current.height - target.height) > 0.01
    }

    func position(for frame: CGRect, actualSize: CGSize, in container: CGRect?) -> CGPoint {
        guard let container else { return frame.origin }

        return CGPoint(
            x: resolvedOrigin(
                targetLeading: frame.minX,
                targetTrailing: frame.maxX,
                targetLength: frame.width,
                actualLength: actualSize.width,
                containerLeading: container.minX,
                containerTrailing: container.maxX
            ),
            y: resolvedOrigin(
                targetLeading: frame.minY,
                targetTrailing: frame.maxY,
                targetLength: frame.height,
                actualLength: actualSize.height,
                containerLeading: container.minY,
                containerTrailing: container.maxY
            )
        )
    }

    private func resolvedOrigin(
        targetLeading: CGFloat,
        targetTrailing: CGFloat,
        targetLength: CGFloat,
        actualLength: CGFloat,
        containerLeading: CGFloat,
        containerTrailing: CGFloat
    ) -> CGFloat {
        // A full-span target touches both edges. Prefer its leading edge so a
        // size request temporarily constrained at the old position can grow
        // on the next size-position-size pass instead of remaining trapped at
        // the trailing edge.
        if isAligned(targetLeading, with: containerLeading) {
            return targetLeading
        }
        if isAligned(targetTrailing, with: containerTrailing) {
            return targetTrailing - actualLength
        }
        if actualLength != targetLength {
            return (targetLeading + targetTrailing) / 2 - actualLength / 2
        }
        return targetLeading
    }

    private func isAligned(_ lhs: CGFloat, with rhs: CGFloat) -> Bool {
        abs(lhs - rhs) < 1
    }
}

struct AXCloseRequest: @unchecked Sendable {
    var element: AXUIElement
}

protocol AXCloseAccess: Sendable {
    func close(_ request: AXCloseRequest) -> Bool
}

struct SystemAXCloseAccess: AXCloseAccess {
    func close(_ request: AXCloseRequest) -> Bool {
        AXThreadAccess.perform(for: request.element) {
            AXUIElementSetMessagingTimeout(request.element, 1)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(request.element, kAXCloseButtonAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
            let button = unsafeBitCast(value, to: AXUIElement.self)
            return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        }
    }
}

struct AXFocusJob: @unchecked Sendable {
    var token: UUID
    var pid: pid_t
    var element: AXUIElement
}

protocol AXFocusAccess: Sendable {
    func focus(_ job: AXFocusJob, isCurrent: () -> Bool)
}

struct SystemAXFocusAccess: AXFocusAccess {
    var setAttribute: @Sendable (AXUIElement, CFString, CFTypeRef) -> AXError = {
        AXUIElementSetAttributeValue($0, $1, $2)
    }
    var raise: @Sendable (AXUIElement) -> AXError = {
        AXUIElementPerformAction($0, kAXRaiseAction as CFString)
    }
    var activateFrontWindow: @Sendable (pid_t) -> Bool = { pid in
        var process = ProcessSerialNumber()
        // These public legacy APIs remain exported but are unavailable to Swift's importer.
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let lookup = dlsym(handle, "GetProcessForPID"),
              let activate = dlsym(handle, "SetFrontProcessWithOptions") else { return false }
        let getProcess = unsafeBitCast(lookup, to: (@convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus).self)
        let setFront = unsafeBitCast(activate, to: (@convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32) -> OSStatus).self)
        guard getProcess(pid, &process) == noErr else { return false }
        // AXFrontmost/AppKit activation can raise sibling windows across other zones.
        return setFront(&process, UInt32(kSetFrontProcessFrontWindowOnly)) == noErr
    }

    func focus(_ job: AXFocusJob, isCurrent: () -> Bool) {
        let logger = Logger(subsystem: "com.sebmarste.zonal", category: "WindowFocus")
        AXThreadAccess.perform(for: job.element) {
            AXUIElementSetMessagingTimeout(job.element, 1)
            let app = AXUIElementCreateApplication(job.pid)
            AXUIElementSetMessagingTimeout(app, 1)
            guard isCurrent() else { return }
            let trace = ZonalPerformance.shared
            trace.measureAX("ax.unminimize", on: job.element) {
                setAttribute(job.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            guard isCurrent() else { return }
            trace.measureAX("ax.setFocusedWindow", on: app) {
                setAttribute(app, kAXFocusedWindowAttribute as CFString, job.element)
            }
            guard isCurrent() else { return }
            trace.measureAX("ax.setMain", on: job.element) {
                setAttribute(job.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            guard isCurrent() else { return }
            let raised = trace.measureAX("ax.raise", on: job.element) { raise(job.element) }
            logger.info("focus.raise pid=\(job.pid) result=\(raised.rawValue)")
            guard raised == .success else { return }
            guard isCurrent() else { return }
            trace.measureAX("ax.setFocused", on: job.element) {
                setAttribute(job.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            guard isCurrent() else { return }
            let activated = activateFrontWindow(job.pid)
            logger.info("focus.activate pid=\(job.pid) accepted=\(activated)")
        }
    }
}

private final class AXFocusCompletion: @unchecked Sendable {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
}

final class AXFocusExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UUID?
    private var queues: [pid_t: DispatchQueue] = [:]
    private let access: any AXFocusAccess

    init(access: any AXFocusAccess = SystemAXFocusAccess()) { self.access = access }

    func submit(_ job: AXFocusJob, completion: @escaping @Sendable () -> Void) {
        lock.lock()
        token = job.token
        let queue = queues[job.pid] ?? DispatchQueue(label: "com.sebmarste.zonal.ax.focus.\(job.pid)", qos: .userInitiated)
        queues[job.pid] = queue
        lock.unlock()
        queue.async { [self] in
            guard isCurrent(job.token) else { return }
            access.focus(job, isCurrent: { self.isCurrent(job.token) })
            if isCurrent(job.token) { completion() }
        }
    }

    func cancel() {
        lock.lock()
        token = nil
        lock.unlock()
    }

    func isCurrent(_ candidate: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token == candidate
    }

    func retainProcesses(_ pids: Set<pid_t>) {
        lock.lock()
        queues = queues.filter { pids.contains($0.key) }
        lock.unlock()
    }
}

@MainActor
final class WindowController {
    var onFocusSubmitted: ((ManagedWindow) -> Void)?
    var onPlacementStarted: ((LiveWindowID, CGRect?, CGRect) -> Void)?
    var onPlacementSettled: ((LiveWindowID) -> Void)?
    var onPlacementVerified: ((LiveWindowID, CGRect) -> Void)?
    private static let logger = Logger(subsystem: "com.sebmarste.zonal", category: "WindowPlacement")
    private static let focusLogger = Logger(subsystem: "com.sebmarste.zonal", category: "WindowFocus")
    private var placementSuppressionUntil: [LiveWindowID: Date] = [:]
    private var placementGenerationByWindowID: [LiveWindowID: UUID] = [:]
    private var placementCompletionByWindowID: [LiveWindowID: (UUID, (WindowPlacementOutcome) -> Void)] = [:]
    private var userInteractionWindowIDs = Set<LiveWindowID>()
    private var recentPlacementDiagnostics: [String] = []
    private var skippedUnchangedPlacements = 0
    private let retryPolicy = WindowPlacementRetryPolicy()
    private let focusExecutor: AXFocusExecutor
    private let closeAccess: any AXCloseAccess
    private let frameProvider: (ManagedWindow) -> CGRect?

    init(focusAccess: any AXFocusAccess = SystemAXFocusAccess(),
         closeAccess: any AXCloseAccess = SystemAXCloseAccess(),
         frameProvider: ((ManagedWindow) -> CGRect?)? = nil) {
        focusExecutor = AXFocusExecutor(access: focusAccess)
        self.closeAccess = closeAccess
        self.frameProvider = frameProvider ?? { WindowController.quartzFrame($0) }
    }
    private lazy var placementScheduler = AXPlacementScheduler(
        policy: retryPolicy,
        sink: AXPlacementResultSink { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                self?.handlePlacementResult(result)
            }
        }
    )

    func focus(_ window: ManagedWindow, completion: (@MainActor () -> Void)? = nil) {
        guard let pid = window.identity.processIdentifier else { completion?(); return }
        let token = UUID()
        let delivery = AXFocusCompletion { completion?() }
        onFocusSubmitted?(window)
        focusExecutor.submit(AXFocusJob(token: token, pid: pid, element: window.element)) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.focusExecutor.isCurrent(token) else { return }
                delivery.action()
            }
        }
    }

    func close(_ window: ManagedWindow, completion: @escaping (Bool) -> Void) {
        let request = AXCloseRequest(element: window.element)
        let access = closeAccess
        Task {
            let accepted = await Task.detached { access.close(request) }.value
            completion(accepted)
        }
    }

    func cancelPendingFocus() { focusExecutor.cancel() }

    struct Placement {
        let window: ManagedWindow
        let target: CGRect
        let container: CGRect?
        let reason: WindowPlacementReason
        let completion: ((WindowPlacementOutcome) -> Void)?
    }

    func move(
        _ window: ManagedWindow,
        to frame: CGRect,
        in container: CGRect? = nil,
        reason: WindowPlacementReason = .unspecified,
        completion: ((WindowPlacementOutcome) -> Void)? = nil
    ) {
        move([Placement(window: window, target: frame, container: container, reason: reason, completion: completion)])
    }

    func move(_ placements: [Placement]) {
        let jobs = placements.compactMap { preparePlacement($0) }
        // A superseded completion may have submitted another placement.
        placementScheduler.submit(jobs.filter { placementGenerationByWindowID[$0.windowID] == $0.token })
    }

    private func preparePlacement(_ placement: Placement) -> AXPlacementJob? {
        let window = placement.window, frame = placement.target, reason = placement.reason
        let completion = placement.completion
        guard !isUserInteracting(with: window) else {
            Self.logger.info(
                "placement.skip reason=\(reason.rawValue, privacy: .public) window=\(window.id) activeGesture=true"
            )
            completion?(.cancelledByUser)
            return nil
        }
        let initialFrame = self.frame(of: window)
        // The worker verifies no-op placement from live AX bounds. Cached or
        // Quartz preflight bounds must never report an unverified success.
        Self.logger.info(
            "placement.begin reason=\(reason.rawValue, privacy: .public) window=\(window.id) x=\(frame.minX) y=\(frame.minY) w=\(frame.width) h=\(frame.height)"
        )
        if initialFrame?.matchesPlacement(to: frame) != true { onPlacementStarted?(window.id, initialFrame, frame) }
        recordPlacementDiagnostic(
            status: "begin",
            window: window,
            reason: reason,
            target: frame,
            actual: initialFrame
        )
        let generation = UUID()
        let pending = placementCompletionByWindowID.removeValue(forKey: window.id)
        if placementGenerationByWindowID[window.id] != nil {
            placementScheduler.cancel(windowID: window.id)
        }
        placementGenerationByWindowID[window.id] = generation
        if let completion {
            placementCompletionByWindowID[window.id] = (generation, completion)
        }
        placementSuppressionUntil[window.id] = Date().addingTimeInterval(retryPolicy.suppressionDuration)
        pending?.1(.superseded)
        guard let pid = window.identity.processIdentifier else {
            finishPlacement(for: window.id, generation: generation, outcome: .constrained)
            return nil
        }
        return AXPlacementJob(
            token: generation,
            windowID: window.id,
            pid: pid,
            element: window.element,
            target: frame,
            container: placement.container,
            verifyImmediately: reason == .focusTransition || reason == .zoneReflow
        )
    }

    func beginUserInteraction(with window: ManagedWindow) {
        Self.logger.info("gesture.guard.begin window=\(window.id)")
        userInteractionWindowIDs.insert(window.id)
        placementScheduler.cancel(windowID: window.id, forgetConstraint: true)
        placementGenerationByWindowID.removeValue(forKey: window.id)
        placementSuppressionUntil.removeValue(forKey: window.id)
        if let pending = placementCompletionByWindowID.removeValue(forKey: window.id) {
            pending.1(.cancelledByUser)
        }
        onPlacementSettled?(window.id)
    }

    func endUserInteraction(with window: ManagedWindow) {
        Self.logger.info("gesture.guard.end window=\(window.id)")
        userInteractionWindowIDs.remove(window.id)
    }

    var hasActiveUserInteraction: Bool {
        !userInteractionWindowIDs.isEmpty
    }

    func detailedDiagnosticLines() -> [String] {
        [placementScheduler.diagnosticSummary(), "Unchanged placements skipped: \(skippedUnchangedPlacements)", "Recent placements:"] + (recentPlacementDiagnostics.isEmpty
            ? ["none"]
            : recentPlacementDiagnostics)
    }

    private func handlePlacementResult(_ result: AXPlacementResult) {
        guard placementGenerationByWindowID[result.windowID] == result.token else { return }
        Self.logger.info("handoff.stage=placementVerified window=\(result.windowID) writes=\(result.writes) uptime=\(ProcessInfo.processInfo.systemUptime)")
        if result.writes == 0 && result.outcome == .placed { skippedUnchangedPlacements += 1 }
        if let actual = result.actual { onPlacementVerified?(result.windowID, actual) }
        let status = result.outcome == .placed ? "placed" : "constrained"
        if let learnedConstraint = result.learnedConstraint {
            Self.logger.info(
                "placement.constraint window=\(result.windowID) value=\(String(describing: learnedConstraint), privacy: .public)"
            )
        }
        if let pending = placementCompletionByWindowID[result.windowID],
           pending.0 == result.token {
            recentPlacementDiagnostics.append(
                "\(Date().formatted(.iso8601)) status=\(status) window=\(result.windowID) writes=\(result.writes) actual=\(result.actual.map(Self.frameDescription) ?? "unavailable")"
            )
            if recentPlacementDiagnostics.count > 20 {
                recentPlacementDiagnostics.removeFirst(recentPlacementDiagnostics.count - 20)
            }
        }
        finishPlacement(
            for: result.windowID,
            generation: result.token,
            outcome: result.outcome
        )
    }

    private func isUserInteracting(with window: ManagedWindow) -> Bool {
        userInteractionWindowIDs.contains(window.id)
    }

    private func finishPlacement(
        for windowID: LiveWindowID,
        generation: UUID,
        outcome: WindowPlacementOutcome
    ) {
        guard placementGenerationByWindowID[windowID] == generation else { return }
        placementGenerationByWindowID.removeValue(forKey: windowID)
        placementSuppressionUntil[windowID] = Date().addingTimeInterval(retryPolicy.suppressionGrace)
        if let pending = placementCompletionByWindowID[windowID], pending.0 == generation {
            placementCompletionByWindowID.removeValue(forKey: windowID)
            pending.1(outcome)
        }
        // A completion may start another placement; only release the final one.
        if placementGenerationByWindowID[windowID] == nil { onPlacementSettled?(windowID) }
    }

    func frame(of window: ManagedWindow) -> CGRect? { frameProvider(window) }

    private static func quartzFrame(_ window: ManagedWindow) -> CGRect? {
        guard let pid = window.identity.processIdentifier,
              let number = window.identity.cgWindowID else { return window.observedFrame }
        let rows = CGWindowListCopyWindowInfo([.optionIncludingWindow], number) as? [[String: Any]] ?? []
        return rows.first {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == number
        }.flatMap {
            guard let bounds = $0[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }

    func hasPendingPlacement(to window: ManagedWindow) -> Bool {
        placementGenerationByWindowID[window.id] != nil
    }

    func isApplyingPlacement(to window: ManagedWindow) -> Bool {
        if placementGenerationByWindowID[window.id] != nil { return true }
        guard let until = placementSuppressionUntil[window.id] else { return false }
        if until > Date() {
            return true
        }
        placementSuppressionUntil.removeValue(forKey: window.id)
        return false
    }

    func isMinimized(_ window: ManagedWindow) -> Bool {
        window.isMinimized
    }

    func isFullScreen(_ window: ManagedWindow) -> Bool {
        window.isFullScreen
    }

    func retainWindows(_ windows: [ManagedWindow]) {
        let liveIDs = Set(windows.map(\.id))
        placementScheduler.retainWindows(liveIDs)
        focusExecutor.retainProcesses(Set(windows.compactMap { $0.identity.processIdentifier }))
        if windows.isEmpty { focusExecutor.cancel() }
        placementSuppressionUntil = placementSuppressionUntil.filter { liveIDs.contains($0.key) }
        userInteractionWindowIDs.formIntersection(liveIDs)
        let removed = placementGenerationByWindowID.keys.filter { !liveIDs.contains($0) }
        for id in removed {
            placementGenerationByWindowID.removeValue(forKey: id)
            placementCompletionByWindowID.removeValue(forKey: id)?.1(.superseded)
        }
    }

    private func recordPlacementDiagnostic(
        status: String,
        window: ManagedWindow,
        reason: WindowPlacementReason,
        target: CGRect,
        actual: CGRect?
    ) {
        let actualDescription = actual.map(Self.frameDescription) ?? "unavailable"
        recentPlacementDiagnostics.append(
            "\(Date().formatted(.iso8601)) status=\(status) reason=\(reason.rawValue) app=\(window.identity.bundleIdentifier) target=\(Self.frameDescription(target)) actual=\(actualDescription)"
        )
        if recentPlacementDiagnostics.count > 20 {
            recentPlacementDiagnostics.removeFirst(recentPlacementDiagnostics.count - 20)
        }
    }

    private static func frameDescription(_ frame: CGRect) -> String {
        "x:\(Int(frame.minX.rounded())) y:\(Int(frame.minY.rounded())) w:\(Int(frame.width.rounded())) h:\(Int(frame.height.rounded()))"
    }


}
