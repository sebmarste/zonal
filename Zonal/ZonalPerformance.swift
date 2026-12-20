import AppKit
import Combine
import Synchronization

/// Only active during an explicit capture. No titles, frames, bundle identifiers or absolute times in reports.
final class ZonalPerformance: Sendable {
    static let shared = ZonalPerformance()
    static let interval: TimeInterval = 15

    struct Report: Sendable {
        let count: Int
        let dropped: Int
        let summary: String
        let text: String
    }

    private struct Sample {
        let elapsed: TimeInterval
        let event: String
        let duration: TimeInterval?
        let subject: String
        let detail: String
    }

    private struct Capture {
        let start: TimeInterval
        var samples: [Sample] = []
        var dropped = 0
        var processes: [pid_t: Int] = [:]
        var windows: [LiveWindowID: Int] = [:]
        var probes: [LiveWindowID: UUID] = [:]

        mutating func append(_ event: String, at now: TimeInterval, pid: pid_t?, window: LiveWindowID?,
                             duration: TimeInterval?, detail: String, capacity: Int) {
            guard now >= start, now - start < ZonalPerformance.interval else { return }
            guard samples.count < capacity else { dropped += 1; return }
            var owner = pid
            var subject = ""
            if let window {
                switch window {
                case let .quartz(processIdentifier, _), let .session(processIdentifier, _): owner = processIdentifier
                }
                let index = windows[window] ?? windows.count + 1
                windows[window] = index
                subject = " window\(index)"
            }
            if let owner {
                let index = processes[owner] ?? processes.count + 1
                processes[owner] = index
                subject = " app\(index)" + subject
            }
            samples.append(Sample(elapsed: now - start, event: event, duration: duration, subject: subject, detail: detail))
        }

        func report() -> Report {
            func ms(_ seconds: TimeInterval) -> String {
                String(format: "%.2f", seconds * 1000)
            }
            let groups = Dictionary(grouping: samples, by: \.event)
            let summary = groups.keys.sorted().map { event in
                let rows = groups[event] ?? []
                let intervals = rows.compactMap(\.duration).sorted()
                var line = "\(event)  ×\(rows.count)"
                if let maximum = intervals.last {
                    let p95 = intervals[Int(ceil(Double(intervals.count) * 0.95)) - 1]
                    line += "  p95 \(ms(p95)) ms  max \(ms(maximum)) ms"
                }
                return line
            }.joined(separator: "\n")
            let timeline = samples.map { sample in
                let duration = sample.duration.map { " \(ms($0)) ms" } ?? ""
                let detail = sample.detail.isEmpty ? "" : " \(sample.detail)"
                return "+\(ms(sample.elapsed)) ms  \(sample.event)\(sample.subject)\(duration)\(detail)"
            }.joined(separator: "\n")
            let header = "Zonal performance · \(samples.count) events · \(dropped) omitted"
            return Report(count: samples.count, dropped: dropped, summary: summary,
                          text: [header, summary, timeline].joined(separator: "\n\n"))
        }
    }

    private let enabled = Atomic(false)
    private let capture = Mutex<Capture?>(nil)
    private let capacity: Int
    private let clock: @Sendable () -> TimeInterval
    private let queue: DispatchQueue
    private let readFrame: @Sendable (pid_t, UInt32) -> CGRect?

    init(capacity: Int = 4096,
         queue: DispatchQueue = DispatchQueue(label: "com.sebmarste.zonal.trace", qos: .utility),
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         readFrame: @escaping @Sendable (pid_t, UInt32) -> CGRect? = ZonalPerformance.quartzFrame) {
        self.capacity = capacity
        self.clock = clock
        self.queue = queue
        self.readFrame = readFrame
    }

    var isRecording: Bool { enabled.load(ordering: .relaxed) }

    func begin() {
        capture.withLock { state in
            state = Capture(start: clock())
            enabled.store(true, ordering: .relaxed)
        }
    }

    private func takeSnapshot() -> Capture? {
        capture.withLock { state in
            enabled.store(false, ordering: .relaxed)
            defer { state = nil }
            return state
        }
    }

    func finish() -> Report? { takeSnapshot()?.report() }

    func finish(completion: @escaping @MainActor @Sendable (Report) -> Void) {
        guard let snapshot = takeSnapshot() else { return }
        queue.async {
            let report = snapshot.report()
            DispatchQueue.main.async { completion(report) }
        }
    }

    // Callers supply fixed event names and numeric counters only.
    func record(_ event: String, pid: pid_t? = nil, window: LiveWindowID? = nil,
                duration: TimeInterval? = nil, detail: @autoclosure () -> String = "") {
        guard isRecording else { return }
        let detail = detail()
        capture.withLock {
            $0?.append(event, at: clock(), pid: pid, window: window, duration: duration,
                       detail: detail, capacity: capacity)
        }
    }

    @discardableResult
    func measureAX(_ event: String, on element: AXUIElement, _ operation: () -> AXError) -> AXError {
        guard isRecording else { return operation() }
        var pid: pid_t = 0
        let owner = AXUIElementGetPid(element, &pid) == .success ? pid : nil
        let start = clock()
        let result = operation()
        let end = clock()
        capture.withLock { state in
            guard let baseline = state?.start, start >= baseline else { return }
            state?.append(event, at: end, pid: owner, window: nil, duration: end - start,
                          detail: "status=\(result.rawValue)", capacity: capacity)
        }
        return result
    }

    /// Probe only the target's Quartz ID. A later write supersedes its earlier sample.
    func observePlacement(window: LiveWindowID, target: CGRect) {
        guard isRecording, case let .quartz(pid, number) = window else { return }
        let start = clock()
        let token = UUID()
        let accepted = capture.withLock { state in
            guard let baseline = state?.start, start >= baseline, start - baseline < Self.interval,
                  (state?.samples.count ?? capacity) < capacity else { return false }
            state?.probes[window] = token
            return true
        }
        guard accepted else { return }
        @Sendable func sample(_ attempt: Int) {
            queue.asyncAfter(deadline: .now() + [0.008, 0.016, 0.032, 0.064, 0.128, 0.25][attempt]) { [self] in
                guard capture.withLock({ $0?.probes[window] == token }) else { return }
                let frame = readFrame(pid, number)
                let matched = frame?.matchesPlacement(to: target) == true
                let retry = capture.withLock { state in
                    guard state?.probes[window] == token else { return false }
                    let now = clock()
                    if !matched, attempt < 5, now - start < 0.5 { return true }
                    state?.probes.removeValue(forKey: window)
                    state?.append(matched ? "server.match" : "server.unconfirmed", at: now, pid: pid,
                                  window: window, duration: now - start, detail: "", capacity: capacity)
                    return false
                }
                if retry { sample(attempt + 1) }
            }
        }
        sample(0)
    }

    private static func quartzFrame(pid: pid_t, number: UInt32) -> CGRect? {
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let row = rows.first(where: {
                  ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid &&
                  ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == number
              }), let bounds = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }
}

/// Keep capture alive across Settings navigation. The timer only runs while recording.
@MainActor
final class PerformanceCapture: ObservableObject {
    @Published private(set) var secondsRemaining = 0
    @Published private(set) var report: ZonalPerformance.Report?
    private var timer: Timer?
    private var lastTick: TimeInterval = 0
    private var end: TimeInterval = 0
    private let recorder: ZonalPerformance
    private var generation = 0

    init(recorder: ZonalPerformance = .shared) { self.recorder = recorder }

    func start() {
        guard timer == nil else { return }
        clear()
        lastTick = ProcessInfo.processInfo.systemUptime
        end = lastTick + ZonalPerformance.interval
        secondsRemaining = Int(ZonalPerformance.interval)
        recorder.begin()
        recorder.record("capture.started")
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastTick >= 0.05 { recorder.record("main.runloop-gap", duration: now - lastTick) }
        lastTick = now
        let remaining = Int(ceil(end - now))
        if remaining <= 0 { stop() }
        else if remaining != secondsRemaining { secondsRemaining = remaining }
    }

    func stop() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        secondsRemaining = 0
        recorder.finish { [weak self, generation] report in
            guard let self, self.generation == generation else { return }
            self.report = report
        }
    }

    func clear() {
        generation &+= 1
        report = nil
    }
}
