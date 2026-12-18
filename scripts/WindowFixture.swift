import AppKit

// Disposable process for check-live-windows. It never opens a user document.
let app = NSApplication.shared
let background = CommandLine.arguments.contains("--background")
let count = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2]) ?? 2 : 2
guard (2...100).contains(count) else { exit(2) }
app.setActivationPolicy(background ? .accessory : .regular)
let ready = URL(fileURLWithPath: CommandLine.arguments[1])
let windows = (0..<count).map { index in
    let window = NSWindow(contentRect: CGRect(x: 80 + index % 8 * 35, y: 120 + index / 8 * 20, width: 280, height: 160),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.title = "Zonal test window"
    window.animationBehavior = .none
    if background {
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.orderBack(nil)
    } else {
        window.orderFrontRegardless()
    }
    return window
}
let item = background ? nil : NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
item?.button?.title = "Zonal Test"
final class FixtureMenuDelegate: NSObject, NSMenuDelegate {
    let update: URL

    init(update: URL) { self.update = update }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard FileManager.default.fileExists(atPath: update.path), let item = menu.items.first else { return }
        item.title = "Updated fixture"
        item.state = .off
    }
}

let menu = NSMenu()
let menuDelegate = FixtureMenuDelegate(update: ready.appendingPathExtension("update"))
menu.delegate = menuDelegate
// AppKit can call menuWillOpen while answering AXChildren, before tracking.
let probe = NotificationCenter.default.addObserver(
    forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main
) { _ in
    try? Data("opened".utf8).write(to: ready.appendingPathExtension("menu"), options: .atomic)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { menu.cancelTracking() }
}
let action = menu.addItem(withTitle: "Check fixture", action: #selector(NSWindow.orderFront(_:)), keyEquivalent: "")
action.target = windows[0]
action.state = .on
item?.menu = menu
if !background {
    windows[1].makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
    try? JSONEncoder().encode(windows.map(\.windowNumber)).write(to: ready, options: .atomic)
}
// Stop even if the XCTest host exits unexpectedly.
let parent = getppid()
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    if getppid() != parent { exit(0) }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(0) }
app.run()
