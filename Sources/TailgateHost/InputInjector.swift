import AppKit
import CoreGraphics
import TailgateCore

/// Posts synthesized input on the host.
///
/// Two delivery paths:
/// - **HID tap** (`.cghidEventTap`): the most faithful, but macOS routes it to the login session that
///   owns the console. With fast user switching, or a Screen Sharing session for another user,
///   HID events land in the *other* user's session.
/// - **Session tap** (`.cgSessionEventTap`): enters *this process's* login session, so it reaches
///   windows in a background session too. Used automatically when this session isn't on the console.
///   (Posting straight to an app with `postToPid` does not work in a background session.)
enum InputInjector {
    static let source = CGEventSource(stateID: .hidSystemState)
    private static var scrollRemainder = CGPoint.zero

    /// CGEventField raw values for the window under the pointer (not exposed by name in Swift).
    private static let windowUnderPointer = CGEventField(rawValue: 91)!
    private static let windowUnderPointerThatCanHandle = CGEventField(rawValue: 92)!

    // MARK: Session state

    nonisolated(unsafe) private static var consoleCache: (value: Bool, at: CFAbsoluteTime) = (true, 0)

    /// Whether HID-posted events reach this login session. Cached for a second.
    static var sessionOwnsConsole: Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if now - consoleCache.at > 1 {
            let d = CGSessionCopyCurrentDictionary() as? [String: Any]
            consoleCache = ((d?[kCGSessionOnConsoleKey as String] as? Bool) ?? false, now)
        }
        return consoleCache.value
    }

    /// Session-tap delivery when this session can't receive HID events (or when forced for testing).
    static var useSessionTap: Bool {
        switch ProcessInfo.processInfo.environment["TAILGATE_INPUT"] {
        case "session": return true
        case "hid": return false
        default: return !sessionOwnsConsole
        }
    }

    // MARK: Injection

    /// - Parameters:
    ///   - frame: the shared window's (or display's) bounds in global top-left coordinates.
    ///   - target: the app and window under the pointer, when known; nil = hit-test (whole-display views).
    static func inject(_ e: InputEvent, frame: CGRect, target: (pid: pid_t, window: CGWindowID)? = nil) {
        let p = CGPoint(x: frame.minX + CGFloat(e.x) * frame.width,
                        y: frame.minY + CGFloat(e.y) * frame.height)
        guard let ev = makeEvent(e, at: p) else { return }
        ev.flags = CGEventFlags(rawValue: e.flags)
        if useSessionTap {
            tagWindow(ev, kind: e.kind, at: p, target: target)
            ev.post(tap: .cgSessionEventTap)
        } else {
            ev.post(tap: .cghidEventTap)
        }
    }

    private static func makeEvent(_ e: InputEvent, at p: CGPoint) -> CGEvent? {
        switch e.kind {
        case .mouseMove:
            return mouse(.mouseMoved, p, .left)
        case .mouseDown, .mouseUp, .mouseDrag:
            let (type, button) = mouseType(e.kind, e.button)
            guard let ev = mouse(type, p, button) else { return nil }
            if e.kind != .mouseDrag { ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, e.clicks))) }
            if e.button >= 2 { ev.setIntegerValueField(.mouseEventButtonNumber, value: Int64(e.button)) }
            return ev
        case .scroll:
            // The deltas come off the network; out of range they would not fit the event's integers.
            scrollRemainder.x += CGFloat(max(-10_000, min(10_000, e.dx)))
            scrollRemainder.y += CGFloat(max(-10_000, min(10_000, e.dy)))
            let ix = Int32(scrollRemainder.x.rounded(.towardZero))
            let iy = Int32(scrollRemainder.y.rounded(.towardZero))
            scrollRemainder.x -= CGFloat(ix)
            scrollRemainder.y -= CGFloat(iy)
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) else { return nil }
            ev.location = p
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: e.dy)
            ev.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: e.dx)
            ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: e.dy / 10)
            ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: e.dx / 10)
            ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(e.scrollPhase))
            ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(e.momentumPhase))
            return ev
        case .keyDown, .keyUp:
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(e.keyCode), keyDown: e.kind == .keyDown) else { return nil }
            if e.kind == .keyDown && e.clicks == 1 { ev.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            return ev
        case .flagsChanged:
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(e.keyCode), keyDown: true) else { return nil }
            ev.type = .flagsChanged
            return ev
        }
    }

    private static func tagWindow(_ ev: CGEvent, kind: InputEvent.Kind, at p: CGPoint, target: (pid: pid_t, window: CGWindowID)?) {
        switch kind {
        case .keyDown, .keyUp, .flagsChanged: return
        default:
            guard let t = target ?? windowAt(p) else { return }
            ev.setIntegerValueField(windowUnderPointer, value: Int64(t.window))
            ev.setIntegerValueField(windowUnderPointerThatCanHandle, value: Int64(t.window))
        }
    }

    /// The front-most on-screen window containing `p` (global top-left coordinates) in this session.
    static func windowAt(_ p: CGPoint) -> (pid: pid_t, window: CGWindowID)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let me = getpid()
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let num = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as! CFDictionary?,
                  let r = CGRect(dictionaryRepresentation: b), r.contains(p),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            return (pid, num)
        }
        return nil
    }

    private static func mouse(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton) -> CGEvent? {
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: b)
    }

    private static func mouseType(_ k: InputEvent.Kind, _ button: Int) -> (CGEventType, CGMouseButton) {
        switch (k, button) {
        case (.mouseDown, 0): return (.leftMouseDown, .left)
        case (.mouseUp, 0): return (.leftMouseUp, .left)
        case (.mouseDrag, 0): return (.leftMouseDragged, .left)
        case (.mouseDown, 1): return (.rightMouseDown, .right)
        case (.mouseUp, 1): return (.rightMouseUp, .right)
        case (.mouseDrag, 1): return (.rightMouseDragged, .right)
        case (.mouseDown, _): return (.otherMouseDown, .center)
        case (.mouseUp, _): return (.otherMouseUp, .center)
        default: return (.otherMouseDragged, .center)
        }
    }
}
