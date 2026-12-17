import AppKit
import AVFoundation
import TailgateCore
import TailgateMedia

/// Displays a remote window and forwards mouse / keyboard / scroll input to the host.
final class PortalView: NSView {
    let sink: VideoSink
    let portalID: UInt32
    let isDisplay: Bool
    var send: ((InputEvent) -> Void)?
    /// ⌘Space in a single-window view.
    var onSpotlight: (() -> Void)?
    /// ⌘W or ⌘Q was sent: the remote window may be about to go away.
    var onMayClose: (() -> Void)?
    private var modifiersDown = false
    /// Local pointer, shaped like the host's current cursor.
    var cursor: NSCursor = .arrow {
        didSet {
            window?.invalidateCursorRects(for: self)
            if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
                cursor.set()
            }
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
    private var trackingArea: NSTrackingArea?

    init(sink: VideoSink, portalID: UInt32, isDisplay: Bool) {
        self.isDisplay = isDisplay
        self.sink = sink
        self.portalID = portalID
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { sink.layer }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    // MARK: Coordinates

    private func videoRect() -> CGRect {
        let vs = sink.videoSize
        guard vs.width > 0, vs.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: vs, insideRect: bounds)
    }

    private func event(_ kind: InputEvent.Kind, _ e: NSEvent) -> InputEvent {
        var ev = InputEvent(kind: kind, portal: portalID)
        let p = convert(e.locationInWindow, from: nil)
        let r = videoRect()
        ev.x = Double(max(0, min(1, (p.x - r.minX) / max(r.width, 1))))
        ev.y = Double(max(0, min(1, (p.y - r.minY) / max(r.height, 1))))
        ev.flags = UInt64(e.modifierFlags.rawValue)
        return ev
    }

    private func mouse(_ kind: InputEvent.Kind, _ e: NSEvent, button: Int) {
        var ev = event(kind, e)
        ev.button = button
        if kind == .mouseDown || kind == .mouseUp { ev.clicks = e.clickCount }
        send?(ev)
    }

    // MARK: Mouse

    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); mouse(.mouseDown, e, button: 0) }
    override func mouseUp(with e: NSEvent) { mouse(.mouseUp, e, button: 0) }
    override func mouseDragged(with e: NSEvent) { mouse(.mouseDrag, e, button: 0) }
    override func rightMouseDown(with e: NSEvent) { mouse(.mouseDown, e, button: 1) }
    override func rightMouseUp(with e: NSEvent) { mouse(.mouseUp, e, button: 1) }
    override func rightMouseDragged(with e: NSEvent) { mouse(.mouseDrag, e, button: 1) }
    override func otherMouseDown(with e: NSEvent) { mouse(.mouseDown, e, button: max(2, e.buttonNumber)) }
    override func otherMouseUp(with e: NSEvent) { mouse(.mouseUp, e, button: max(2, e.buttonNumber)) }
    override func otherMouseDragged(with e: NSEvent) { mouse(.mouseDrag, e, button: max(2, e.buttonNumber)) }
    override func mouseMoved(with e: NSEvent) { send?(event(.mouseMove, e)) }
    override func mouseEntered(with e: NSEvent) { cursor.set() }

    override func scrollWheel(with e: NSEvent) {
        var ev = event(.scroll, e)
        var dx = Double(e.scrollingDeltaX), dy = Double(e.scrollingDeltaY)
        if !e.hasPreciseScrollingDeltas { dx *= 12; dy *= 12 }
        ev.dx = dx
        ev.dy = dy
        ev.scrollPhase = Self.cgPhase(e.phase)
        ev.momentumPhase = Self.cgMomentum(e.momentumPhase)
        send?(ev)
    }

    static func cgPhase(_ p: NSEvent.Phase) -> UInt32 {
        if p.contains(.mayBegin) { return 128 }
        if p.contains(.began) { return 1 }
        if p.contains(.changed) || p.contains(.stationary) { return 2 }
        if p.contains(.ended) { return 4 }
        if p.contains(.cancelled) { return 8 }
        return 0
    }

    static func cgMomentum(_ p: NSEvent.Phase) -> UInt32 {
        if p.contains(.began) { return 1 }
        if p.contains(.changed) { return 2 }
        if p.contains(.ended) || p.contains(.cancelled) { return 3 }
        return 0
    }

    // MARK: Keyboard

    private func key(_ kind: InputEvent.Kind, _ e: NSEvent) {
        var ev = InputEvent(kind: kind, portal: portalID)
        ev.keyCode = e.keyCode
        ev.flags = UInt64(e.modifierFlags.rawValue)
        if kind == .keyDown && e.isARepeat { ev.clicks = 1 }
        send?(ev)
    }

    override func keyDown(with e: NSEvent) { key(.keyDown, e) }
    override func keyUp(with e: NSEvent) {
        if e.modifierFlags.contains(.command) { return } // already sent from performKeyEquivalent
        key(.keyUp, e)
    }
    override func flagsChanged(with e: NSEvent) {
        modifiersDown = !e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        key(.flagsChanged, e)
    }

    /// Focus moved away mid-shortcut (⌘Tab): the key-up lands elsewhere, so release modifiers on the host.
    func releaseModifiers() {
        guard modifiersDown else { return }
        modifiersDown = false
        var ev = InputEvent(kind: .flagsChanged, portal: portalID)
        ev.keyCode = 55 // ⌘
        send?(ev)
    }

    /// A display view in full screen: the remote desktop is a Space of its own.
    var isSpace: Bool { isDisplay && window?.styleMask.contains(.fullScreen) == true }

    var hasKeyboardFocus: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    /// Send a shortcut to the host if it belongs there. Returns false when it belongs to this Mac.
    func forwardShortcut(_ e: NSEvent) -> Bool {
        switch ShortcutRouting.destination(modifiers: e.modifierFlags, keyCode: e.keyCode,
                                           character: e.charactersIgnoringModifiers?.lowercased() ?? "", isDisplay: isDisplay,
                                           isSpace: isSpace) {
        case .local:
            return false
        case .hostSpotlight:
            if !e.isARepeat { onSpotlight?() }
        case .host:
            key(.keyDown, e)
            key(.keyUp, e) // AppKit doesn't deliver key-up while ⌘ is held
            if !isDisplay, e.modifierFlags.contains(.command), ["w", "q"].contains(e.charactersIgnoringModifiers?.lowercased()) {
                onMayClose?()
            }
        }
        return true
    }

    /// ⌘-shortcuts, when the system-wide tap isn't available (no Accessibility permission).
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, hasKeyboardFocus, e.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: e)
        }
        return forwardShortcut(e) || super.performKeyEquivalent(with: e)
    }
}
