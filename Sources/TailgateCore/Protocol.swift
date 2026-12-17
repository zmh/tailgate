import Foundation

public enum TailgateConfig {
    public static let controlPort: UInt16 = 7420
    public static let mediaPort: UInt16 = 7421
    public static let protocolVersion = 2
}

public struct WindowInfo: Codable, Identifiable, Hashable, Sendable {
    public var id: UInt32            // CGWindowID on the host
    public var pid: Int32
    public var app: String
    public var bundleID: String?
    public var title: String
    public var width: Double         // points
    public var height: Double
    public var onScreen: Bool
    public var thumbnail: Data?      // JPEG
    public var icon: Data?           // PNG

    public init(id: UInt32, pid: Int32, app: String, bundleID: String?, title: String,
                width: Double, height: Double, onScreen: Bool, thumbnail: Data?, icon: Data?) {
        self.id = id; self.pid = pid; self.app = app; self.bundleID = bundleID; self.title = title
        self.width = width; self.height = height; self.onScreen = onScreen
        self.thumbnail = thumbnail; self.icon = icon
    }
}

public struct DisplayInfo: Codable, Identifiable, Hashable, Sendable {
    public var id: UInt32            // CGDirectDisplayID on the host
    public var name: String
    public var width: Double         // points
    public var height: Double
    public var isMain: Bool
    public var isStage: Bool
    public var thumbnail: Data?

    public init(id: UInt32, name: String, width: Double, height: Double, isMain: Bool, isStage: Bool, thumbnail: Data?) {
        self.id = id; self.name = name; self.width = width; self.height = height
        self.isMain = isMain; self.isStage = isStage; self.thumbnail = thumbnail
    }

    /// Portal "window IDs" for displays carry this tag so they never collide with CGWindowIDs.
    public static let portalTag: UInt32 = 0x8000_0000
}

public struct AppInfo: Codable, Identifiable, Hashable, Sendable {
    /// Bundle identifier, or the app's path when it has none.
    public var id: String
    public var name: String
    public var path: String
    public var icon: Data?        // PNG
    public var running: Bool

    public init(id: String, name: String, path: String, icon: Data?, running: Bool) {
        self.id = id; self.name = name; self.path = path; self.icon = icon; self.running = running
    }
}

public struct InputEvent: Codable, Sendable {
    public enum Kind: UInt8, Codable, Sendable {
        case mouseMove, mouseDown, mouseUp, mouseDrag, scroll, keyDown, keyUp, flagsChanged
    }
    public var kind: Kind
    public var portal: UInt32
    /// Normalized 0...1 position inside the window content.
    public var x: Double = 0
    public var y: Double = 0
    /// 0 = left, 1 = right, 2+ = other
    public var button: Int = 0
    /// Click count for mouse down/up; 1 = autorepeat for key down.
    public var clicks: Int = 0
    public var dx: Double = 0
    public var dy: Double = 0
    /// CGScrollPhase / CGMomentumScrollPhase raw values.
    public var scrollPhase: UInt32 = 0
    public var momentumPhase: UInt32 = 0
    public var keyCode: UInt16 = 0
    /// CGEventFlags raw value (NSEvent.ModifierFlags share the same bit layout).
    public var flags: UInt64 = 0

    public init(kind: Kind, portal: UInt32) { self.kind = kind; self.portal = portal }
}

public struct ClipboardItem: Codable, Sendable {
    public var origin: String
    public var text: String?
    public var png: Data?
    public init(origin: String, text: String?, png: Data?) { self.origin = origin; self.text = text; self.png = png }
}

public enum ControlMessage: Codable, Sendable {
    case hello(name: String, version: Int)
    case welcome(name: String, version: Int, mediaToken: UInt32)
    case listWindows(thumbnails: Bool)
    case windowList([WindowInfo])
    case open(windowID: UInt32, width: Double, height: Double, scale: Double)
    case opened(portal: UInt32, windowID: UInt32, title: String, app: String, width: Double, height: Double)
    case openFailed(windowID: UInt32, reason: String)
    case resize(portal: UInt32, width: Double, height: Double)
    case resized(portal: UInt32, width: Double, height: Double)
    case close(portal: UInt32)
    case closed(portal: UInt32, reason: String)
    case focus(portal: UInt32)
    case input(InputEvent)
    case requestKeyframe(portal: UInt32)
    case setAudio(portal: UInt32, enabled: Bool)
    case clipboard(ClipboardItem)
    case ping(t: Double)
    case pong(t: Double)
    case titleChanged(portal: UInt32, title: String)
    /// Where the remote window's close…zoom buttons sit, in points from its top-left corner, so the
    /// viewer can put its own buttons exactly on top of them.
    case titleButtons(portal: UInt32, x: Double, y: Double, width: Double, height: Double)
    case displayList([DisplayInfo])
    /// Whole-display portals: set the (virtual) display's resolution in points; 0×0 = default.
    case setDisplayResolution(portal: UInt32, width: Double, height: Double)
    /// The host's current cursor (PNG, size and hotspot in points), for the viewer's local pointer.
    case cursor(png: Data, width: Double, height: Double, hotX: Double, hotY: Double)
    case openDisplay(displayID: UInt32)
    /// Ask for one app's icon at 512 px (for Dock tiles); `appID` is a bundle ID or app path.
    case iconRequest(appID: String)
    case icon(appID: String, png: Data?)
    case listApps
    case appList([AppInfo])
    /// Launch an app (bundle ID or path) or open a new window in it; the host replies
    /// with `launched` carrying the new window, which the viewer then opens.
    case launch(appID: String, newWindow: Bool)
    case launched(appID: String, window: WindowInfo)
    case launchFailed(appID: String, reason: String)
    case error(String)
}
