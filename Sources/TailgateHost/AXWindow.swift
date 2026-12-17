import AppKit
import ApplicationServices
import CVirtualDisplay
import TailgateCore

/// Accessibility handle on a specific window (matched by CGWindowID).
public final class AXWindow {
    public let element: AXUIElement
    public let app: AXUIElement
    public let pid: pid_t
    public let windowID: CGWindowID

    init(element: AXUIElement, app: AXUIElement, pid: pid_t, windowID: CGWindowID) {
        self.element = element; self.app = app; self.pid = pid; self.windowID = windowID
        // The window is asked for its frame and title twice a second on the main thread. Without this
        // an app that hangs would hold each of those calls for the default six seconds.
        AXUIElementSetMessagingTimeout(element, 1.0)
    }

    public static func find(pid: pid_t, windowID: CGWindowID) -> AXWindow? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for w in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(w, &wid) == .success, wid == windowID {
                return AXWindow(element: w, app: app, pid: pid, windowID: windowID)
            }
        }
        return nil
    }

    private func attr<T>(_ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    public var position: CGPoint? {
        guard let v: AXValue = attr(kAXPositionAttribute) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v, .cgPoint, &p) ? p : nil
    }

    public var size: CGSize? {
        guard let v: AXValue = attr(kAXSizeAttribute) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v, .cgSize, &s) ? s : nil
    }

    public var frame: CGRect? {
        guard let p = position, let s = size else { return nil }
        return CGRect(origin: p, size: s)
    }

    public var title: String? { attr(kAXTitleAttribute) }

    /// The close…zoom buttons' frame relative to the window's top-left corner; nil for windows without them.
    public var titleButtonsFrame: CGRect? {
        guard let origin = position else { return nil }
        func frame(_ name: String) -> CGRect? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success, let ref,
                  CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            let button = ref as! AXUIElement
            var pv: CFTypeRef?, sv: CFTypeRef?
            guard AXUIElementCopyAttributeValue(button, kAXPositionAttribute as CFString, &pv) == .success,
                  AXUIElementCopyAttributeValue(button, kAXSizeAttribute as CFString, &sv) == .success,
                  let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
            var p = CGPoint.zero, sz = CGSize.zero
            guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { return nil }
            return CGRect(x: p.x - origin.x, y: p.y - origin.y, width: sz.width, height: sz.height)
        }
        guard let close = frame(kAXCloseButtonAttribute), let zoom = frame(kAXZoomButtonAttribute) else { return nil }
        return close.union(zoom)
    }

    @discardableResult
    public func setPosition(_ p: CGPoint) -> Bool {
        var p = p
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, v) == .success
    }

    @discardableResult
    public func setSize(_ s: CGSize) -> Bool {
        var s = s
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, v) == .success
    }

    public func setFrame(_ r: CGRect) {
        // Position, size, position: some apps clamp size against the current screen.
        setPosition(r.origin)
        setSize(r.size)
        setPosition(r.origin)
    }

    public var isMinimized: Bool { (attr(kAXMinimizedAttribute) as Bool?) ?? false }
    public var isFullScreen: Bool { (attr("AXFullScreen") as Bool?) ?? false }

    public func unminimize() {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    public func exitFullScreen() {
        AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, kCFBooleanFalse)
    }

    /// Bring the window to the front and make its app active so keystrokes land in it.
    public func raise() {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: pid)?.activate()
    }
}
