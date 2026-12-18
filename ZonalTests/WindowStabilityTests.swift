import AppKit
import Synchronization
import XCTest
@testable import Zonal

/// Runs only through check-live-windows. Reuse the production workers across
/// process turnover so an idle period cannot mask stale per-process state.
@MainActor
final class WindowStabilityTests: XCTestCase {
    private let pool = AXApplicationExecutorPool()
    private let resolver = WindowIDResolver()
    private enum SessionChange: Error { case locked }
    private var desktopAvailable: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }
    private final class Results: Sendable {
        let values = Mutex<[AXPlacementResult]>([])
    }
    private let results = Results()
    private lazy var scheduler = AXPlacementScheduler(policy: .init(), sink: AXPlacementResultSink { [results] value in
        results.values.withLock { $0.append(value) }
    })

    private func scan(_ pid: pid_t) async -> AXEnumerationBatch {
        await withCheckedContinuation { continuation in
            pool.enumerateWindows(for: [pid], resolver: resolver) { continuation.resume(returning: $0) }
        }
    }

    private func exercise(_ bundle: Bundle, count: Int, foreground: Bool, stall: Bool) async throws {
        let ready = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let child = Process()
        child.executableURL = try XCTUnwrap(bundle.executableURL)
        child.arguments = [ready.path, String(count)] + (foreground ? [] : ["--background"])
        try child.run()
        let pid = child.processIdentifier
        defer {
            scheduler.retainWindows([])
            if child.isRunning { child.terminate() }
            try? FileManager.default.removeItem(at: ready)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while child.isRunning, !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let ids = try JSONDecoder().decode([UInt32].self, from: Data(contentsOf: ready))
        guard child.isRunning, ids.count == count, Set(ids).count == count, !ids.contains(0) else {
            return XCTFail("Invalid fixture window identities")
        }
        let start = ProcessInfo.processInfo.systemUptime
        let batch = await scan(pid)
        let scanMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
        if !foreground && !desktopAvailable { throw SessionChange.locked }
        let windows = try XCTUnwrap(batch.snapshot(pid: pid)?.windows)
        let jobs = try ids.enumerated().map { index, id in
            let matches = windows.filter { $0.directID == id }
            let window = try XCTUnwrap(matches.count == 1 ? matches.first : nil)
            var owner: pid_t = 0
            guard AXUIElementGetPid(window.element, &owner) == .success, owner == pid else {
                throw NSError(domain: "Wrong fixture owner", code: 1)
            }
            return AXPlacementJob(token: UUID(), windowID: .quartz(processIdentifier: pid, windowNumber: id),
                pid: pid, element: window.element,
                target: CGRect(x: 60 + (index % 10) * 20, y: 80 + (index / 10) * 20, width: 320, height: 240),
                container: nil)
        }
        var events = 0
        let worker = AXObserverWorker { _, _, _, _, _ in events += 1 }
        defer { worker.stop() }
        var raw: AXObserver?
        XCTAssertEqual(AXObserverCreate(pid, AXObserverWorker.callback, &raw), .success)
        let observer = try XCTUnwrap(raw)
        let app = AXUIElementCreateApplication(pid)
        let notification = kAXWindowResizedNotification as CFString
        XCTAssertEqual(AXObserverAddNotification(observer, app, notification,
            Unmanaged.passUnretained(worker).toOpaque()), .success)
        worker.setInstalled(true, observer: observer)
        defer { worker.setInstalled(false, observer: observer) }
        guard child.isRunning else { return XCTFail("Fixture exited before placement") }
        results.values.withLock { $0.removeAll(keepingCapacity: true) }
        let begin = ProcessInfo.processInfo.systemUptime
        scheduler.submit(jobs)
        let limit = ContinuousClock.now + .seconds(15)
        while results.values.withLock({ $0.count }) < count, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = (ProcessInfo.processInfo.systemUptime - begin) * 1000
        if !foreground && !desktopAvailable { throw SessionChange.locked }
        let completed = results.values.withLock { $0 }
        XCTAssertEqual(completed.count, count)
        let verified = jobs.filter { job in
            completed.contains { $0.token == job.token && $0.outcome == .placed && $0.actual == job.target }
        }.count
        XCTAssertEqual(verified, count)
        XCTAssertGreaterThan(events, 0)
        print("ZONAL_BATCH count=\(count) verified=\(verified) events=\(events) scanMs=\(Int(scanMS)) placementMs=\(Int(elapsed))")
        if foreground {
            let focus = AXFocusExecutor()
            let focusStart = ProcessInfo.processInfo.systemUptime
            for i in 0..<20 {
                guard child.isRunning else { return XCTFail("Fixture exited during focus verification") }
                let target = jobs[i % count].element
                await withCheckedContinuation { continuation in
                    focus.submit(.init(token: UUID(), pid: pid, element: target)) { continuation.resume() }
                }
                let until = ContinuousClock.now + .seconds(1)
                while ContinuousClock.now < until {
                    if let current = AXFocusRead.read(application: app).element, CFEqual(current, target) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(CFEqual(try XCTUnwrap(AXFocusRead.read(application: app).element), target))
            }
            print("ZONAL_FOCUS count=20 elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - focusStart) * 1000))")
        }
        if stall {
            guard child.isRunning, child.suspend() else { return XCTFail("Could not stall disposable fixture") }
            let blocked = await scan(pid)
            let resumed = child.resume()
            XCTAssertTrue(resumed)
            XCTAssertNil(blocked.snapshot(pid: pid))
            let cooldown = await scan(pid)
            XCTAssertNil(cooldown.snapshot(pid: pid))
            try await Task.sleep(for: .milliseconds(2200))
            let recovered = await scan(pid)
            XCTAssertEqual(recovered.snapshot(pid: pid)?.windows.count, count)
        }
    }

    // Keep exercising deferred writes during lock, without sending AX requests
    // to the desktop. Each tenth window drops its first write.
    private func exerciseScheduler() async throws {
        let access = BatchPlacementAccess()
        let jobs = (1...100).map { access.job(UInt32($0), behavior: $0 % 10 == 0 ? .acceptsRetry : .accepts) }
        let output = Results()
        let simulated = AXPlacementScheduler(policy: .init(), sink: AXPlacementResultSink { value in
            output.values.withLock { $0.append(value) }
        }, access: access, waitForSettle: { _ in access.settle() })
        simulated.submit(jobs)
        let limit = ContinuousClock.now + .seconds(5)
        while output.values.withLock({ $0.count }) < jobs.count, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        let completed = output.values.withLock { $0 }
        XCTAssertEqual(access.writesAtWait, [100, 10])
        XCTAssertEqual(completed.count, jobs.count)
        XCTAssertEqual(Set(completed.filter { $0.outcome == .placed }.map(\.token)), Set(jobs.map(\.token)))
    }

    func testDeferredBatchDuringLock() async throws {
        try await exerciseScheduler()
    }

    func testLiveWindowStability() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["ZONAL_WINDOW_FIXTURE"], let mode = env["ZONAL_STABILITY_MODE"] else {
            throw XCTSkip("Opt-in signed stability checks")
        }
        let bundle = try XCTUnwrap(Bundle(path: path))
        guard bundle.bundleIdentifier == "com.sebmarste.zonal.window-fixture", AXIsProcessTrusted() else {
            return XCTFail("A trusted test host and a disposable helper are required")
        }
        if mode == "stress" {
            for size in [10, 30, 100] {
                for pass in 0..<3 {
                    try await exercise(bundle, count: size, foreground: size == 10, stall: size == 10 && pass == 0)
                }
            }
            return
        }
        let seconds = try XCTUnwrap(Int(mode))
        guard (1...259200).contains(seconds) else { return XCTFail("Invalid soak duration") }
        let end = Date().addingTimeInterval(Double(seconds))
        var cycle = 0
        repeat {
            cycle += 1
            let tick = Date()
            try await exerciseScheduler()
            var live = false
            if desktopAvailable {
                do {
                    try await exercise(bundle, count: 10, foreground: false, stall: false)
                    live = true
                } catch SessionChange.locked {
                    print("ZONAL_LOCK interrupted live check")
                }
            }
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
            var info = mach_task_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
                }
            }
            XCTAssertEqual(status, KERN_SUCCESS)
            print("ZONAL_SOAK time=\(Int(tick.timeIntervalSince1970)) cycle=\(cycle) pid=\(getpid()) live=\(live) rssBytes=\(info.resident_size) cpuSeconds=\(cpu) \(scheduler.diagnosticSummary())")
            if (testRun?.failureCount ?? 0) > 0 { return }
            let delay = min(end, tick.addingTimeInterval(seconds < 120 ? 3 : 60)).timeIntervalSinceNow
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        } while Date() < end
        print("ZONAL_SOAK_DONE cycles=\(cycle)")
    }
}
