import AppKit
import ScreenCaptureKit
import TailgateCore

/// Installed apps on the host, and launching them / opening new windows for the viewer.
enum AppCatalog {
    private static let searchDirs = [
        "/Applications", "/Applications/Utilities",
        "/System/Applications", "/System/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
    ]
    private static let finderPath = "/System/Library/CoreServices/Finder.app"
    nonisolated(unsafe) private static var iconCache: [String: Data] = [:]
    /// `list()` runs off the main thread, and two requests can overlap (two viewers, or Reload twice).
    private static let iconLock = NSLock()

    static func list() -> [AppInfo] {
        var seen = Set<String>()
        var out: [AppInfo] = []
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var paths = [finderPath]
        for dir in searchDirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") { paths.append((dir as NSString).appendingPathComponent(item)) }
        }
        for path in paths {
            let bundle = Bundle(path: path)
            if let ui = bundle?.object(forInfoDictionaryKey: "LSUIElement") as? Bool, ui { continue }
            if bundle?.bundleIdentifier == Bundle.main.bundleIdentifier { continue }
            let id = bundle?.bundleIdentifier ?? path
            guard seen.insert(id).inserted else { continue }
            let name = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
            out.append(AppInfo(id: id, name: name, path: path, icon: icon(path), running: running.contains(id)))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// A 512 px icon for a bundle ID or path, for the viewer's Dock tiles.
    static func largeIcon(appID: String) -> Data? {
        guard let url = appURL(appID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let px = 512
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private static func icon(_ path: String) -> Data? {
        iconLock.lock()
        let cached = iconCache[path]
        iconLock.unlock()
        if let cached { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        let size = NSSize(width: 128, height: 128)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let data = rep.representation(using: .png, properties: [:])
        iconLock.lock()
        iconCache[path] = data
        iconLock.unlock()
        return data
    }

    enum LaunchError: LocalizedError {
        case notFound, noWindow(String)
        var errorDescription: String? {
            switch self {
            case .notFound: return "That app isn't installed on the host."
            case .noWindow(let name): return "\(name) didn't open a window."
            }
        }
    }

    private static func appURL(_ appID: String) -> URL? {
        if appID.hasPrefix("/") { return URL(fileURLWithPath: appID) }
        if appID == "com.apple.finder" { return URL(fileURLWithPath: finderPath) }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: appID)
    }

    private static func windowIDs(bundleID: String?) async -> Set<CGWindowID> {
        guard let content = try? await WindowCatalog.shareable() else { return [] }
        return Set(content.windows.filter { $0.owningApplication?.bundleIdentifier == bundleID }.map(\.windowID))
    }

    /// Launch (or activate) the app and wait for a new window to appear.
    @MainActor
    static func launch(appID: String, newWindow: Bool) async throws -> WindowInfo {
        guard let url = appURL(appID) else { throw LaunchError.notFound }
        let bundleID = Bundle(url: url)?.bundleIdentifier
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        let before = await windowIDs(bundleID: bundleID)
        let wasRunning = bundleID.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty } ?? false

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        Log.info("launch: \(name) (running=\(wasRunning), newWindow=\(newWindow))")

        // Finder always has a (desktop) presence, so ask it for a window explicitly;
        // for other running apps, ⌘N when the viewer asked for a new window.
        var sentNewWindow = false
        if bundleID == "com.apple.finder" || (wasRunning && newWindow) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            sendNewWindowShortcut(to: app)
            sentNewWindow = true
        }

        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if let content = try? await WindowCatalog.shareable() {
                let fresh = content.windows.filter {
                    $0.owningApplication?.bundleIdentifier == bundleID && !before.contains($0.windowID) &&
                        $0.isOnScreen && WindowCatalog.isShareable($0)
                }
                if let w = fresh.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                    return WindowCatalog.info(w)
                }
                // Running app that just came forward without a new window: reuse its front window,
                // or ask for a new one if it has none visible.
                if Date().timeIntervalSince(start) > 1.5 && !sentNewWindow {
                    if !newWindow, let existing = content.windows.first(where: {
                        $0.owningApplication?.bundleIdentifier == bundleID && $0.isOnScreen && WindowCatalog.isShareable($0)
                    }) {
                        return WindowCatalog.info(existing)
                    }
                    sendNewWindowShortcut(to: app)
                    sentNewWindow = true
                }
            }
        }
        throw LaunchError.noWindow(name)
    }

    private static func sendNewWindowShortcut(to app: NSRunningApplication) {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 45 /* N */, keyDown: down) else { continue }
            e.flags = .maskCommand
            e.postToPid(app.processIdentifier)
        }
    }
}
