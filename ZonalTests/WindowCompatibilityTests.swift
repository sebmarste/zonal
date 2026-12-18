import AppKit
import Synchronization
import XCTest
@testable import Zonal

@MainActor
final class WindowCompatibilityTests: XCTestCase {
    func testChromeForTesting() async throws {
        guard let path = ProcessInfo.processInfo.environment["ZONAL_COMPAT_CHROME"] else {
            throw XCTSkip("Opt-in Chrome for Testing placement")
        }
        let bundle = try XCTUnwrap(Bundle(path: path))
        guard bundle.bundleIdentifier == "com.google.chrome.for.testing", AXIsProcessTrusted() else {
            return XCTFail("Expected Chrome for Testing and a trusted test host")
        }
        let nonce = "Zonal-\(UUID())"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(nonce)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let child = Process()
        defer { if !child.isRunning { XCTAssertNoThrow(try FileManager.default.removeItem(at: directory)) } }
        let page = directory.appendingPathComponent("fixture.html")
        try Data("<title>\(nonce)</title>Window placement fixture".utf8).write(to: page)
        child.executableURL = try XCTUnwrap(bundle.executableURL)
        child.arguments = ["--user-data-dir=\(directory.path)/profile", "--no-first-run", "--no-default-browser-check",
                           "--disable-background-networking", "--disable-sync", "--app=\(page.absoluteString)"]
        child.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "PATH", "TMPDIR", "USER", "LANG"].contains($0.key)
        }
        try child.run()
        var failure: Error?
        do {
            try await exercise(pid: child.processIdentifier, nonce: nonce, name: "Chrome") { child.isRunning }
        } catch { failure = error }
        // Chrome flushes profile files on exit and can recreate a directory
        // removed immediately after the close request.
        if child.isRunning { child.terminate() }
        let end = ContinuousClock.now + .seconds(3)
        while child.isRunning, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(child.isRunning, "Isolated browser did not exit")
        if let failure { throw failure }
    }

    func testTextEdit() async throws {
        guard ProcessInfo.processInfo.environment["ZONAL_COMPAT_TEXTEDIT"] == "1" else {
            throw XCTSkip("Opt-in TextEdit placement")
        }
        let identifier = "com.apple.TextEdit"
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty else {
            throw XCTSkip("TextEdit already in use")
        }
        guard AXIsProcessTrusted() else { return XCTFail("Accessibility is missing for the signed test host") }
        let nonce = "Zonal-\(UUID())"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(nonce).txt")
        try Data("Window placement fixture".utf8).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        // Send an Open Documents event to a fresh instance, bypassing saved state and recent items.
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.addsToRecentItems = false
        options.promptsUserIfNeeded = false
        options.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        let app = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                    configuration: options)
        guard app.bundleIdentifier == identifier else { return XCTFail("Unexpected application") }
        try await exercise(pid: app.processIdentifier, nonce: nonce, name: "TextEdit") { !app.isTerminated }
        if !app.isTerminated,
           let windows = commandAttribute(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement],
           windows.isEmpty {
            app.terminate()
        }
    }

    private func exercise(pid: pid_t, nonce: String, name: String, running: () -> Bool) async throws {
        let app = AXUIElementCreateApplication(pid)
        let resolver = WindowIDResolver()
        func exactWindow() -> (AXUIElement, UInt32)? {
            guard running(), let windows = commandAttribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
            let matches = windows.filter { (commandAttribute($0, kAXTitleAttribute) as? String)?.contains(nonce) == true }
            var owner: pid_t = 0
            guard matches.count == 1, let element = matches.first,
                  AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let id = resolver.resolve(element: element, publicFallback: { nil }).windowID,
                  quartzFrame(pid, id) != nil else { return nil }
            return (element, id)
        }
        let limit = ContinuousClock.now + .seconds(12)
        var match = exactWindow()
        while running(), match == nil, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(100))
            match = exactWindow()
        }
        let (element, id) = try XCTUnwrap(match, "\(name) fixture identity unavailable")
        func stillCurrent() -> Bool {
            guard let (current, number) = exactWindow() else { return false }
            return number == id && CFEqual(current, element)
        }
        defer {
            if stillCurrent() { _ = SystemAXCloseAccess().close(.init(element: element)) }
        }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let x = floor(screen.visibleFrame.midX), y = floor(screen.frame.maxY - screen.visibleFrame.midY)
        let results = Mutex<[UUID: AXPlacementResult]>([:])
        let scheduler = AXPlacementScheduler(policy: .init(), sink: AXPlacementResultSink { result in
            results.withLock { $0[result.token] = result }
        })
        for target in [CGRect(x: x - 350, y: y - 220, width: 640, height: 400),
                       CGRect(x: x - 320, y: y - 210, width: 700, height: 450)] {
            guard stillCurrent() else { return XCTFail("\(name) window changed before placement") }
            let job = AXPlacementJob(token: UUID(), windowID: .quartz(processIdentifier: pid, windowNumber: id),
                                     pid: pid, element: element, target: target, container: nil)
            let start = ContinuousClock.now
            scheduler.submit(job)
            while running(), ContinuousClock.now < start + .seconds(5) {
                if results.withLock({ $0[job.token] != nil }), quartzFrame(pid, id)?.matchesPlacement(to: target) == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            scheduler.cancel(windowID: job.windowID)
            let result = try XCTUnwrap(results.withLock { $0[job.token] })
            XCTAssertEqual(result.outcome, .placed)
            XCTAssertTrue(stillCurrent())
            let actual = try XCTUnwrap(quartzFrame(pid, id))
            XCTAssertTrue(actual.matchesPlacement(to: target), "\(name) expected \(target), observed \(actual)")
            print("Zonal compatibility \(name) placement \(actual) in \(start.duration(to: .now)), writes=\(result.writes)")
        }
    }

    private func quartzFrame(_ pid: pid_t, _ id: UInt32) -> CGRect? {
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              rows.count == 1, let row = rows.first, row[kCGWindowOwnerPID as String] as? pid_t == pid,
              row[kCGWindowNumber as String] as? UInt32 == id,
              let bounds = row[kCGWindowBounds as String] as? [String: Any] else { return nil }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }
}
