import AppKit

// A Dock stand-in for one app shared from another Mac.
//
// Tailgate generates a small bundle per remote app (the remote app's icon with a Tailgate badge,
// its name, and these Info.plist keys) and runs this executable inside it, so each remote app gets
// its own Dock tile and ⌘-Tab entry. The tile owns no windows: it forwards Dock activity to Tailgate
// over distributed notifications, and Tailgate shows the app's real (streamed) windows.

let info = Bundle.main.infoDictionary ?? [:]
let tileID = info["TailgateTileID"] as? String ?? ""
let mainBundleID = info["TailgateMainBundleID"] as? String ?? "com.zmhllc.tailgate"
let center = DistributedNotificationCenter.default()

func post(_ name: String) {
    center.postNotificationName(.init("com.zmhllc.tailgate.tile.\(name)"), object: tileID, userInfo: nil,
                                deliverImmediately: true)
}

var mainIsRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: mainBundleID).isEmpty }

final class TileDelegate: NSObject, NSApplicationDelegate {
    private var closingOnRequest = false
    private var lastActivation = Date.distantPast
    private var watchdog: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Show the icon exactly as drawn: left to the Dock, a generated icon gets a grey backing plate.
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        center.addObserver(forName: .init("com.zmhllc.tailgate.tile.close"), object: tileID, queue: .main) { [weak self] _ in
            self?.closingOnRequest = true
            NSApp.terminate(nil)
        }
        // Launched from a kept-in-Dock tile while Tailgate isn't running: start Tailgate first.
        var delay = 0.2
        if !mainIsRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mainBundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            delay = 2.5
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.activated() }
        // A tile has no purpose without Tailgate.
        watchdog = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            if !mainIsRunning { NSApp.terminate(nil) }
        }
    }

    private func activated() {
        guard Date().timeIntervalSince(lastActivation) > 0.4 else { return }
        lastActivation = Date()
        // macOS 14+: hand activation to Tailgate so it can bring the app's windows forward.
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: mainBundleID)
        post("activated")
    }

    func applicationDidBecomeActive(_ notification: Notification) { activated() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        activated()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: "New Window", action: #selector(newWindow), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func newWindow() { post("newWindow") }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !closingOnRequest && mainIsRunning { post("quit") }
        return .terminateNow
    }
}

let app = NSApplication.shared
let delegate = TileDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
