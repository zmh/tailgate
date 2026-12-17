import AppKit
import ImageIO
import TailgateCore
import UniformTypeIdentifiers

/// Gives each remote app its own Dock tile on this Mac.
///
/// For every app shared from a host, Tailgate writes a tiny bundle to
/// ~/Library/Application Support/Tailgate/DockTiles/ — the remote app's name, its icon with a
/// Tailgate badge, and the `TailgateTile` helper as its executable — and runs it while that app has
/// windows open here. The tile forwards Dock clicks, ⌘-Tab, "New Window" and Quit back to Tailgate
/// as distributed notifications. Kept in the Dock, it relaunches the app on the host when clicked.
@MainActor
public final class DockTiles {
    public static let shared = DockTiles()

    private struct Tile {
        let id: String
        let host: String
        let appID: String
        var portals: Set<UInt32> = []
        weak var connection: HostConnection?
        var process: NSRunningApplication?
    }

    private var tiles: [String: Tile] = [:]
    private var largeIcons: [String: Data] = [:]
    private var tileForPortal: [UInt32: String] = [:]
    private let center = DistributedNotificationCenter.default()
    private static let notePrefix = "com.zmhllc.tailgate.tile."

    public static var isEnabled: Bool { UserDefaults.standard.object(forKey: "dockTiles") as? Bool ?? true }

    private init() {
        for name in ["activated", "quit", "newWindow"] {
            center.addObserver(forName: .init(Self.notePrefix + name), object: nil, queue: .main) { note in
                // Any process of this user can post these, so the ID is checked before it names a folder.
                guard let id = note.object as? String, Self.isValidID(id) else { return }
                MainActor.assumeIsolated { DockTiles.shared.handle(name, tileID: id) }
            }
        }
    }

    // MARK: Portal lifecycle

    func portalOpened(_ portal: UInt32, info: WindowInfo, connection: HostConnection) {
        guard Self.isEnabled else { return }
        let appID = info.bundleID ?? info.app
        let id = Self.tileID(host: connection.host, appID: appID)
        var tile = tiles[id] ?? Tile(id: id, host: connection.host, appID: appID)
        tile.connection = connection
        tile.portals.insert(portal)
        tileForPortal[portal] = id
        let needsLaunch = tile.process == nil || tile.process?.isTerminated == true
        if needsLaunch { tile.process = nil }
        tiles[id] = tile
        guard needsLaunch else { return }
        let start = { [weak self] (icon: Data?) in
            guard let self, self.tiles[id]?.portals.isEmpty == false, self.tiles[id]?.process == nil else { return }
            guard let url = self.ensureBundle(id: id, name: info.app, host: connection.host,
                                              hostName: connection.hostName, appID: appID, icon: icon) else { return }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, err in
                if let err { Log.warn("dock tile \(info.app): \(err.localizedDescription)") }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { DockTiles.shared.tiles[id]?.process = app }
                }
            }
        }
        if let cached = largeIcons[appID] {
            start(cached)
        } else {
            connection.fetchLargeIcon(appID: appID) { [weak self] png in
                if let png { self?.largeIcons[appID] = png }
                start(png ?? info.icon)
            }
        }
    }

    func portalClosed(_ portal: UInt32) {
        guard let id = tileForPortal.removeValue(forKey: portal), var tile = tiles[id] else { return }
        tile.portals.remove(portal)
        tiles[id] = tile
        if tile.portals.isEmpty { closeTile(id) }
    }

    private func closeTile(_ id: String) {
        center.postNotificationName(.init(Self.notePrefix + "close"), object: id, userInfo: nil, deliverImmediately: true)
        tiles[id]?.process = nil
        if tiles[id]?.portals.isEmpty ?? true { tiles[id] = nil }
    }

    /// Quit every tile (Tailgate is quitting).
    public func closeAll() {
        for id in tiles.keys { closeTile(id) }
    }

    // MARK: Messages from tiles

    private func handle(_ name: String, tileID id: String) {
        // A tile can outlive our memory of it (kept in the Dock, or Tailgate relaunched): recover from its bundle.
        Log.debug("dock tile \(id): \(name)")
        guard let tile = tiles[id] ?? restoreTile(id) else { return }
        let conn = tile.connection ?? ViewerModel.shared.connection(for: tile.host)
        switch name {
        case "activated":
            let controllers = tile.portals.compactMap { conn.controller(for: $0) }
            if controllers.isEmpty {
                conn.launch(appID: tile.appID, newWindow: false)
            } else {
                for c in controllers {
                    if c.window?.isMiniaturized == true { c.window?.deminiaturize(nil) }
                    c.window?.orderFront(nil)
                }
                controllers.last?.window?.makeKeyAndOrderFront(nil)
            }
            NSApp.activate()
        case "newWindow":
            conn.launch(appID: tile.appID, newWindow: true)
        case "quit":
            for c in tile.portals.compactMap({ conn.controller(for: $0) }) { c.window?.close() }
            tiles[id]?.process = nil
        default:
            break
        }
    }

    private func restoreTile(_ id: String) -> Tile? {
        guard let bundle = Self.existingBundle(id: id),
              let dict = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let host = dict["TailgateHost"] as? String, let appID = dict["TailgateAppID"] as? String else { return nil }
        let tile = Tile(id: id, host: host, appID: appID)
        tiles[id] = tile
        return tile
    }

    // MARK: Bundles

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tailgate/DockTiles", isDirectory: true)
    }

    /// Tile IDs are base-36 numbers (see `tileID`); nothing else is accepted from a notification.
    static func isValidID(_ id: String) -> Bool {
        (1...13).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
    }

    static func tileID(host: String, appID: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in "\(host)|\(appID)".utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 36)
    }

    /// The Dock labels a tile with its bundle's file name, so each tile is "<App name>.app" in a folder of its own.
    private static func bundleURL(id: String, name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("\(safe.isEmpty ? "App" : safe).app")
    }

    private static func existingBundle(id: String) -> URL? {
        guard isValidID(id) else { return nil }
        let folder = directory.appendingPathComponent(id, isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { $0.pathExtension == "app" }
    }

    private static var helperURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TailgateTile")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Create (or refresh) the tile bundle. Returns nil if the helper isn't available (e.g. `swift run`).
    private func ensureBundle(id: String, name: String, host: String, hostName: String, appID: String, icon: Data?) -> URL? {
        guard let helper = Self.helperURL else {
            Log.warn("dock tiles: helper not found in app bundle; skipping")
            return nil
        }
        let fm = FileManager.default
        let app = Self.bundleURL(id: id, name: name)
        let contents = app.appendingPathComponent("Contents")
        // Earlier builds named the bundle after the tile's ID, which is what the Dock then showed.
        try? fm.removeItem(at: Self.directory.appendingPathComponent("\(id).app"))
        let version = "4-\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0")-\(icon?.count ?? 0)-\(Self.helperStamp(helper))"
        if let existing = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
           existing["TailgateTileVersion"] as? String == version, existing["CFBundleName"] as? String == name {
            return app
        }
        do {
            try? fm.removeItem(at: Self.directory.appendingPathComponent(id, isDirectory: true))
            try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try fm.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
            try fm.copyItem(at: helper, to: contents.appendingPathComponent("MacOS/TailgateTile"))
            Self.writeIcon(Self.badgedIcon(icon), to: contents.appendingPathComponent("Resources/AppIcon.icns"))
            let main = Bundle.main.bundleIdentifier ?? "com.zmhllc.tailgate"
            let plist: [String: Any] = [
                "CFBundleExecutable": "TailgateTile",
                "CFBundleIdentifier": "\(main).tile.\(id)",
                "CFBundleName": name,
                "CFBundleDisplayName": name,
                "CFBundleIconFile": "AppIcon",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "14.0",
                "NSHighResolutionCapable": true,
                "NSPrincipalClass": "NSApplication",
                "TailgateTileID": id,
                "TailgateTileVersion": version,
                "TailgateHost": host,
                "TailgateHostName": hostName,
                "TailgateAppID": appID,
                "TailgateMainBundleID": main,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            // Ad-hoc sign the generated bundle so it launches cleanly (it is created locally, not downloaded).
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", app.path]
            sign.standardError = Pipe()
            try sign.run()
            sign.waitUntilExit()
            LSRegisterURL(app as CFURL, true)
            return app
        } catch {
            Log.warn("dock tiles: couldn't create tile for \(name): \(error.localizedDescription)")
            return nil
        }
    }

    private static func helperStamp(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return "\((attrs?[.size] as? Int) ?? 0)"
    }

    /// The remote app's icon with a Tailgate badge overlapping its bottom-right corner.
    static func badgedIcon(_ png: Data?) -> NSImage {
        let base = png.flatMap { NSImage(data: $0) } ?? NSWorkspace.shared.icon(for: .application)
        let badge = NSApp.applicationIconImage ?? NSImage()
        return NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            base.draw(in: rect)
            let side = rect.width * 0.42
            let inset = rect.width * 0.035
            let b = NSRect(x: rect.maxX - inset - side, y: rect.minY + inset, width: side, height: side)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.set()
            badge.draw(in: b)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }

    static func writeIcon(_ image: NSImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, 3, nil) else { return }
        for px in [128, 256, 512] {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
            NSGraphicsContext.restoreGraphicsState()
            if let cg = rep.cgImage { CGImageDestinationAddImage(dest, cg, nil) }
        }
        CGImageDestinationFinalize(dest)
    }
}
