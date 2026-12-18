import AppKit
import Synchronization
import XCTest
@testable import Zonal

final class WindowObservationTests: XCTestCase {
    // Run explicitly in the signed test host. The ordinary suite never prompts
    // or starts the real window manager, hotkeys or event monitors.
    @MainActor
    func testRequestLiveTestPermissions() throws {
        guard ProcessInfo.processInfo.environment["ZONAL_REQUEST_TEST_PERMISSIONS"] == "1" else {
            throw XCTSkip("Opt-in permission setup for the signed test host")
        }
        let permissions = PermissionsController()
        if !permissions.isAccessibilityTrusted { permissions.requestAccessibilityTrust() }
        if !permissions.isInputMonitoringGranted { permissions.requestInputMonitoring() }
        if !permissions.isAccessibilityTrusted { permissions.openAccessibilitySettings() }
        else if !permissions.isInputMonitoringGranted { permissions.openInputMonitoringSettings() }
        print("Zonal test permissions: AX=\(permissions.isAccessibilityTrusted) input=\(permissions.isInputMonitoringGranted)")
    }

    func testMalformedFocusAttributeDoesNotClearConfirmedFocus() {
        XCTAssertFalse(AXFocusRead.classify(error: .success, element: "invalid" as CFString).isComplete)
    }

    @MainActor
    func testLiveCrossApplicationPlacementAndFocus() async throws {
        guard let path = ProcessInfo.processInfo.environment["ZONAL_WINDOW_FIXTURE"] else {
            throw XCTSkip("Opt-in two-process test via scripts/check-live-windows")
        }
        let permissions = PermissionsController()
        print("Zonal test permissions: AX=\(permissions.isAccessibilityTrusted) input=\(permissions.isInputMonitoringGranted)")
        XCTAssertTrue(permissions.isInputMonitoringGranted, "Input Monitoring is missing for the signed test host")
        guard permissions.isAccessibilityTrusted else { return XCTFail("Accessibility is missing for the signed test host") }
        let bundle = try XCTUnwrap(Bundle(path: path))
        guard bundle.bundleIdentifier == "com.sebmarste.zonal.window-fixture" else { return XCTFail("Wrong fixture") }
        let ready = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let process = Process()
        process.executableURL = try XCTUnwrap(bundle.executableURL)
        process.arguments = [ready.path]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let pid = process.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        let resolver = WindowIDResolver()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var numbers: [UInt32] = []
        var handles: [UInt32: AXUIElement] = [:]
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard let data = try? Data(contentsOf: ready) else { continue }
            numbers = try JSONDecoder().decode([UInt32].self, from: data)
            guard numbers.count == 2, Set(numbers).count == 2,
                  let elements = commandAttribute(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            handles.removeAll()
            for element in elements {
                var owner: pid_t = 0
                guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                      let number = resolver.resolve(element: element, publicFallback: { nil }).windowID,
                      numbers.contains(number) else { continue }
                guard handles[number] == nil else { return XCTFail("Ambiguous fixture identity") }
                handles[number] = element
            }
            if handles.count == 2 { break }
        }
        guard process.isRunning, handles.count == 2 else { return XCTFail("Missing fixture windows") }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let jobs = try numbers.enumerated().map { index, number in
            AXPlacementJob(token: UUID(), windowID: .quartz(processIdentifier: pid, windowNumber: number),
                pid: pid, element: try XCTUnwrap(handles[number]),
                target: CGRect(x: floor(screen.frame.midX) - 330 + CGFloat(index) * 340,
                               y: floor(screen.frame.height / 2) - 120, width: 320, height: 240), container: nil)
        }
        let results = try await verifyPlacementBatch(jobs)
        for job in jobs {
            let result = try XCTUnwrap(results.first { $0.token == job.token })
            XCTAssertEqual(result.outcome, .placed)
            XCTAssertEqual(result.actual, job.target)
        }
        let executor = AXFocusExecutor()
        for job in jobs {
            guard process.isRunning else { return XCTFail("Fixture exited") }
            let focus = AXFocusJob(token: UUID(), pid: pid, element: job.element)
            await withCheckedContinuation { continuation in
                executor.submit(focus) { continuation.resume() }
            }
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while ContinuousClock.now < limit {
                if let observed = AXFocusRead.read(application: app).element, CFEqual(observed, job.element) { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertTrue(CFEqual(try XCTUnwrap(AXFocusRead.read(application: app).element), job.element))
        }
        try await verifyFixtureMenu(process, ready: ready)
    }

    @MainActor
    private func verifyFixtureMenu(_ process: Process, ready: URL) async throws {
        let pid = process.processIdentifier
        let marker = ready.appendingPathExtension("menu")
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        guard agents.count == 1, let agent = agents.first?.processIdentifier,
              process.isRunning, let actions = NativeMenuMirrorDiscovery.applicationActions(owner: pid),
              actions.count == 1, let (target, identifier) = actions.first, target.owner == pid else {
            return XCTFail("No unique app-owned fixture status item")
        }
        let item = NativeMenuMirrorItem(id: UUID(), slot: target.element, frame: .zero, target: target,
            owner: pid, label: "Zonal Test", nativeIdentifier: identifier,
            ownerBundleIdentifier: "com.sebmarste.zonal.window-fixture")
        let read = NativeMenuMirrorDiscovery.readMenu(for: item, agentPID: agent)
        XCTAssertEqual(read.local?.rows.compactMap(\.title), ["Check fixture"])
        XCTAssertEqual(read.local?.rows.first?.mark, .checked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Discovery opened the menu")
        guard process.isRunning else { return XCTFail("Fixture exited") }
        let oldRow = try XCTUnwrap(read.local?.rows.first)
        try Data().write(to: ready.appendingPathExtension("update"), options: .atomic)
        let closed = NativeMenuMirrorDiscovery.localMenu(for: item, agentPID: agent)
        print("Fixture menu refreshed before opening: \(closed?.rows.first?.title == "Updated fixture")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let attempt = NativeMenuMirrorDiscovery.activate(item, agentPID: agent, preferShowMenu: true)
        print("Fixture menu: action=\(target.action) route=\(attempt.route)")
        XCTAssertEqual(attempt.result, .success)
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "App did not confirm opening its menu")
        XCTAssertFalse(attempt.mayClickNative)
        let refreshed = NativeMenuMirrorDiscovery.localMenu(for: item, agentPID: agent)
        XCTAssertEqual(refreshed?.rows.first?.title, "Updated fixture")
        XCTAssertEqual(refreshed?.rows.first?.mark, .off)
        XCTAssertNil(NativeMenuMirrorDiscovery.select(oldRow, in: item, agentPID: agent),
                     "A menuNeedsUpdate change must invalidate the old selection")
    }

    @MainActor
    func testLivePlacementBatchVerifiesTwoOwnedWindows() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_LIVE_PLACEMENT_CHECK"] == "1" else {
            throw XCTSkip("Opt-in native placement fixture")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let origin = CGPoint(x: floor(screen.visibleFrame.midX) - 330,
                             y: floor(screen.frame.maxY - screen.visibleFrame.midY) - 120)
        let windows = [0, 1].map { index in
            let window = NSWindow(contentRect: CGRect(x: 100 + 50 * index, y: 120, width: 280, height: 160),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.title = "Placement fixture \(index)"
            window.orderFrontRegardless()
            return window
        }
        defer { windows.forEach { $0.close() } }
        try await Task.sleep(for: .milliseconds(150))
        var value: CFTypeRef?
        let pid = getpid()
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &value)
        guard status == .success, let elements = value as? [AXUIElement] else {
            throw XCTSkip("Self Accessibility unavailable (\(status.rawValue))")
        }
        let resolver = WindowIDResolver()
        let jobs = try windows.enumerated().map { index, window in
            let number = UInt32(window.windowNumber)
            let matches = elements.filter { resolver.resolve(element: $0) { nil }.windowID == number }
            guard matches.count == 1, let element = matches.first else {
                throw XCTSkip("No unique AX match for the fixture window")
            }
            let target = CGRect(x: origin.x + 340 * CGFloat(index), y: origin.y, width: 320, height: 240)
            return AXPlacementJob(token: UUID(), windowID: .quartz(processIdentifier: pid, windowNumber: number),
                                  pid: pid, element: element, target: target, container: nil)
        }
        let completed = try await verifyPlacementBatch(jobs)
        for (window, job) in zip(windows, jobs) {
            let result = try XCTUnwrap(completed.first { $0.token == job.token })
            XCTAssertEqual(result.outcome, .placed)
            XCTAssertEqual(window.frame, WindowOutlineCoordinatePolicy().appKitFrame(for: job.target, mainScreenFrame: screen.frame))
        }
    }

    @MainActor
    private func verifyPlacementBatch(_ jobs: [AXPlacementJob]) async throws -> [AXPlacementResult] {
        let results = Mutex<[AXPlacementResult]>([])
        let sink = AXPlacementResultSink { result in results.withLock { $0.append(result) } }
        let scheduler = AXPlacementScheduler(policy: .init(), sink: sink)
        let trace = ZonalPerformance.shared
        trace.begin()
        defer { if trace.isRecording { _ = trace.finish() } }
        scheduler.submit(jobs)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while results.withLock({ $0.count }) < jobs.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let completed = results.withLock { $0 }
        XCTAssertEqual(completed.count, jobs.count)
        try await Task.sleep(for: .milliseconds(550))
        let report = try XCTUnwrap(trace.finish())
        XCTAssertTrue(report.summary.contains("server.match  ×2"), report.summary)
        XCTAssertTrue(report.summary.contains("placement.settle  ×1"), report.summary)
        XCTAssertTrue(report.summary.contains("ax.resize"), report.summary)
        return completed
    }

    func testFocusIntentRetirementRequiresAnExactNewObservation() {
        var history = FocusIntentHistory()
        let a = AXUIElementCreateApplication(41001)
        let b = AXUIElementCreateApplication(41002)
        history.submit(a, at: 0)
        history.submit(b, at: 0.1)
        XCTAssertEqual(history.classify(a, at: 0.2), .possibleLateEcho)
        XCTAssertEqual(history.observed(a, at: 0.21), .possibleLateEcho)
        XCTAssertEqual(history.classify(b, at: 0.22), .requested)
        XCTAssertEqual(history.observed(b, at: 0.23), .requested)
        XCTAssertEqual(history.classify(b, at: 0.24), .possibleLateEcho)
        history.submit(a, at: 0.25)
        XCTAssertEqual(history.classify(a, at: 0.26), .requested)
        history.retire(at: 0.27)
        XCTAssertEqual(history.classify(a, at: 0.28), .possibleLateEcho)
        XCTAssertEqual(history.classify(a, at: 1.28), .external)
        XCTAssertEqual(history.classify(b, at: 1.28), .external)
    }

    func testFocusIntentHistoryBoundedAndDiscardsOldClock() {
        let windows = (0...16).map { AXUIElementCreateApplication(42000 + Int32($0)) }
        var history = FocusIntentHistory()
        for window in windows { history.submit(window, at: 5) }
        XCTAssertEqual(history.classify(windows[0], at: 5), .external)
        XCTAssertEqual(history.classify(windows[1], at: 5), .possibleLateEcho)
        XCTAssertEqual(history.classify(windows[16], at: 4), .external)
    }

    func testAppSurfaceFixturesRequireBundleRoleAndStructuralEvidence() {
        var snapshot = AXWindowSnapshot(element: AXUIElementCreateSystemWide(),
            attributes: [kAXRoleAttribute: kAXWindowRole, kAXSubroleAttribute: "Quick Look"], directID: 9)
        func reason(_ bundle: String, _ level: Int? = nil) -> String? {
            WindowQuirkPolicy.exclusionReason(bundleIdentifier: bundle, snapshot: snapshot, level: level)
        }
        XCTAssertEqual(reason("com.apple.finder"), "finder-quick-look")
        XCTAssertNil(reason("com.example.editor"))
        snapshot.attributes[kAXSubroleAttribute] = kAXDialogSubrole
        XCTAssertNil(reason("com.apple.finder"))
        XCTAssertNil(reason("com.apple.automator.xpc.runner"))
        snapshot.attributes[kAXModalAttribute] = true
        XCTAssertEqual(reason("com.apple.automator.xpc.runner"), "automator-modal")
        XCTAssertNil(reason("com.apple.Automator"))
        snapshot.attributes[kAXSubroleAttribute] = kAXStandardWindowSubrole
        for (bundle, title) in [("org.mozilla.firefox", "Picture-in-Picture"),
                                ("app.zen-browser.zen", "Picture-in-Picture"),
                                ("net.librewolf.librewolf", "Picture-in-Picture"),
                                ("com.google.Chrome", "Picture-in-picture"),
                                ("com.brave.Browser", "Picture-in-picture"),
                                ("com.microsoft.edgemac", "Picture in Picture")] {
            snapshot.attributes[kAXTitleAttribute] = title
            XCTAssertEqual(reason(bundle, 3), "browser-picture-in-picture")
            XCTAssertNil(reason(bundle, 0))
            XCTAssertNil(reason(bundle))
            XCTAssertNil(reason("com.example.browser", 3))
            snapshot.attributes[kAXTitleAttribute] = title + " — document"
            XCTAssertNil(reason(bundle, 3))
        }
        snapshot.attributes[kAXSubroleAttribute] = "Quick Look"
        snapshot.attributes[kAXRoleAttribute] = kAXButtonRole
        XCTAssertNil(reason("com.apple.finder"))
    }

    func testOrdinaryDocumentsSkipExtraWindowServerLookup() {
        let snapshot = AXWindowSnapshot(element: AXUIElementCreateSystemWide(),
            attributes: [kAXRoleAttribute: kAXWindowRole, kAXTitleAttribute: "Document"], directID: nil)
        func unexpectedRead() -> Int? { XCTFail("Unnecessary lookup"); return nil }
        XCTAssertNil(WindowQuirkPolicy.exclusionReason(bundleIdentifier: "com.google.Chrome",
                                                      snapshot: snapshot, level: unexpectedRead()))
    }

    func testPerformanceTraceIsOptInBoundedAndAnonymous() throws {
        let time = Mutex<TimeInterval>(12)
        let trace = ZonalPerformance(capacity: 3, clock: { time.withLock { $0 } })
        let id = LiveWindowID.quartz(processIdentifier: 41234, windowNumber: 92345)
        trace.record("ignored")
        XCTAssertNil(trace.finish())
        trace.begin()
        trace.record("placement", window: id, duration: 0.008)
        trace.record("placement", window: id, duration: 0.012)
        trace.record("focus", pid: 41234)
        trace.record("omitted")
        time.withLock { $0 = 27 }
        trace.record("tooLate")
        let report = try XCTUnwrap(trace.finish())
        XCTAssertEqual(report.count, 3)
        XCTAssertEqual(report.dropped, 1)
        XCTAssertTrue(report.text.contains("app1 window1"))
        XCTAssertTrue(report.text.contains("p95 12.00 ms"))
        for token in ["ignored", "tooLate", "41234", "92345"] { XCTAssertFalse(report.text.contains(token)) }
        XCTAssertFalse(trace.isRecording)
        trace.begin()
        XCTAssertEqual(trace.finish()?.count, 0)
    }

    func testAccessibilityTimingPreservesStatusAndIgnoresEarlierCaptures() throws {
        let time = Mutex<TimeInterval>(10)
        let trace = ZonalPerformance(clock: { time.withLock { $0 } })
        let element = AXUIElementCreateApplication(41001)
        XCTAssertEqual(trace.measureAX("disabled", on: element) { .failure }, .failure)
        trace.begin()
        let error = trace.measureAX("ax.resize", on: element) {
            time.withLock { $0 += 0.125 }
            return .cannotComplete
        }
        XCTAssertEqual(error, .cannotComplete)
        let report = try XCTUnwrap(trace.finish())
        XCTAssertTrue(report.text.contains("ax.resize app1 125.00 ms status=\(error.rawValue)"))
        XCTAssertFalse(report.text.contains("41001"))
        trace.begin()
        trace.measureAX("old", on: element) {
            time.withLock { $0 += 1 }
            trace.begin()
            return .success
        }
        XCTAssertEqual(trace.finish()?.count, 0)
    }

    func testParallelTraceWritersShareOneCapacity() {
        let trace = ZonalPerformance(capacity: 96)
        trace.begin()
        DispatchQueue.concurrentPerform(iterations: 400) { i in trace.record("read", pid: pid_t(i)) }
        let report = trace.finish()
        XCTAssertEqual(report?.count, 96)
        XCTAssertEqual(report?.dropped, 304)
    }

    func testServerProbeSupersedesOldTargetAndRejectsLateDelivery() throws {
        let target = CGRect(x: 0, y: 0, width: 800, height: 600)
        let first = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let count = Mutex(0)
        let queue = DispatchQueue(label: "probe-test")
        let trace = ZonalPerformance(queue: queue, readFrame: { pid, number in
            XCTAssertEqual(pid, 44)
            XCTAssertEqual(number, 77)
            if count.withLock({ $0 += 1; return $0 }) == 1 {
                first.signal()
                _ = release.wait(timeout: .now() + 2)
            } else {
                second.signal()
            }
            return target
        })
        let id = LiveWindowID.quartz(processIdentifier: 44, windowNumber: 77)
        trace.begin()
        trace.observePlacement(window: id, target: target)
        XCTAssertEqual(first.wait(timeout: .now() + 2), .success)
        trace.observePlacement(window: id, target: target)
        release.signal()
        XCTAssertEqual(second.wait(timeout: .now() + 2), .success)
        queue.sync {}
        let report = try XCTUnwrap(trace.finish())
        XCTAssertEqual(report.count, 1)
        XCTAssertTrue(report.text.contains("server.match"))
    }

    @MainActor
    func testPerformancePanelCanStopAndClearWithoutSaving() async throws {
        let capture = PerformanceCapture(recorder: ZonalPerformance())
        capture.start()
        XCTAssertEqual(capture.secondsRemaining, 15)
        capture.stop()
        XCTAssertEqual(capture.secondsRemaining, 0)
        for _ in 0..<200 where capture.report == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(capture.report?.count, 1)
        capture.clear()
        XCTAssertNil(capture.report)
    }
}
