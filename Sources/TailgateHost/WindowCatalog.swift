import AppKit
import ScreenCaptureKit
import TailgateCore

public enum WindowCatalog {
    static let hiddenApps: Set<String> = [
        "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui",
        "com.apple.WindowManager", "com.apple.Spotlight", "com.apple.systemuiserver",
        "com.apple.wallpaper.agent", "com.apple.TextInputMenuAgent",
    ]

    public static func shareable() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    }

    static func isShareable(_ w: SCWindow) -> Bool {
        guard w.windowLayer == 0, let app = w.owningApplication else { return false }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return false }
        if hiddenApps.contains(app.bundleIdentifier) { return false }
        if w.frame.width < 120 || w.frame.height < 80 { return false }
        let title = w.title ?? ""
        // Off-screen windows without a title are almost always helper/utility surfaces.
        if !w.isOnScreen && title.isEmpty { return false }
        return true
    }

    public static func find(_ id: CGWindowID) async -> SCWindow? {
        try? await shareable().windows.first { $0.windowID == id }
    }

    public static func list(thumbnails: Bool) async -> [WindowInfo] {
        let content: SCShareableContent
        do { content = try await shareable() } catch {
            Log.warn("catalog: can't list windows (Screen Recording permission?): \(error.localizedDescription)")
            return []
        }
        let windows = content.windows.filter(isShareable)
        var icons: [pid_t: Data] = [:]
        for w in windows {
            guard let app = w.owningApplication, icons[app.processID] == nil else { continue }
            icons[app.processID] = iconPNG(pid: app.processID)
        }
        var thumbs: [CGWindowID: Data] = [:]
        if thumbnails {
            await withTaskGroup(of: (CGWindowID, Data?).self) { group in
                for w in windows where w.isOnScreen {
                    group.addTask { (w.windowID, await thumbnail(w)) }
                }
                for await (id, data) in group { if let data { thumbs[id] = data } }
            }
        }
        return windows.map { info($0, thumbnail: thumbs[$0.windowID], icon: icons[$0.owningApplication!.processID]) }
        .sorted { a, b in
            if a.onScreen != b.onScreen { return a.onScreen }
            if a.app != b.app { return a.app.localizedCaseInsensitiveCompare(b.app) == .orderedAscending }
            return a.title < b.title
        }
    }

    static func info(_ w: SCWindow, thumbnail: Data? = nil, icon: Data? = nil) -> WindowInfo {
        let app = w.owningApplication!
        return WindowInfo(
            id: w.windowID, pid: app.processID, app: app.applicationName,
            bundleID: app.bundleIdentifier, title: w.title ?? "",
            width: w.frame.width, height: w.frame.height, onScreen: w.isOnScreen,
            thumbnail: thumbnail, icon: icon ?? iconPNG(pid: app.processID))
    }

    @MainActor
    public static func displays(thumbnails: Bool) async -> [DisplayInfo] {
        guard let content = try? await shareable() else { return [] }
        let stageID = Stage.shared.displayID
        var out: [DisplayInfo] = []
        for d in content.displays {
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID
            }
            let isStage = d.displayID == stageID
            var name = isStage ? "Tailgate Stage" : (screen?.localizedName ?? "")
            if name.isEmpty { name = CGDisplayIsMain(d.displayID) != 0 ? "Main Display" : "Display \(d.displayID)" }
            var thumb: Data?
            if thumbnails {
                let cfg = SCStreamConfiguration()
                cfg.width = 480
                cfg.height = max(2, Int(480 * Double(d.height) / Double(max(d.width, 1))))
                cfg.showsCursor = false
                if let img = try? await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(display: d, excludingApplications: [], exceptingWindows: []), configuration: cfg) {
                    thumb = NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
                }
            }
            out.append(DisplayInfo(id: d.displayID, name: name, width: Double(d.width), height: Double(d.height),
                                   isMain: CGDisplayIsMain(d.displayID) != 0, isStage: isStage, thumbnail: thumb))
        }
        return out.sorted { ($0.isMain ? 0 : $0.isStage ? 2 : 1) < ($1.isMain ? 0 : $1.isStage ? 2 : 1) }
    }

    static func thumbnail(_ w: SCWindow) async -> Data? {
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        let maxW: CGFloat = 480
        let scale = min(1, maxW / max(w.frame.width, 1)) * 2
        cfg.width = max(2, Int(w.frame.width * scale))
        cfg.height = max(2, Int(w.frame.height * scale))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        let rep = NSBitmapImageRep(cgImage: img)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    nonisolated(unsafe) private static var iconCache: [String: Data] = [:]
    private static let iconLock = NSLock()

    /// 256 px app icon (sharp enough for the viewer's Dock tiles), cached per app.
    static func iconPNG(pid: pid_t) -> Data? {
        guard let running = NSRunningApplication(processIdentifier: pid), let icon = running.icon else { return nil }
        let key = running.bundleURL?.path ?? "pid\(pid)"
        iconLock.lock(); defer { iconLock.unlock() }
        if let d = iconCache[key] { return d }
        let px = 256
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let data = rep.representation(using: .png, properties: [:])
        iconCache[key] = data
        return data
    }
}
