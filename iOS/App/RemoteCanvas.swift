import AVFoundation
import SwiftUI
import TailgateCore
import TailgateMedia

/// Shows a remote window or screen and turns touches, a trackpad or mouse, and keyboards into the
/// Mac's mouse and key events.
///
/// Touch: tap to click, tap with two fingers to right-click, drag to scroll, touch and hold then drag
/// to drag. Pinch to zoom in and move around with two fingers; that stays on this device.
final class RemoteCanvas: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    let session: RemoteSession
    /// How much room there is for the picture, reported while no keyboard is in the way.
    var onArea: ((CGSize) -> Void)?
    var onKeyboardChange: ((Bool) -> Void)?

    var videoSize: CGSize {
        didSet { if videoSize != oldValue { layoutVideo() } }
    }
    var cursor: (image: UIImage, hotSpot: CGPoint)? {
        didSet {
            cursorView.image = cursor?.image
            cursorView.sizeToFit()
            if (cursor == nil) != (oldValue == nil) { pointerInteraction.invalidate() }
        }
    }

    private let scroll = UIScrollView()
    private let video: VideoView
    private let cursorView = UIImageView()
    private let proxy = KeyProxy()
    private lazy var accessory = KeyBar(canvas: self)
    private lazy var pointerInteraction = UIPointerInteraction(delegate: self)

    /// Modifiers latched from the bar above the on-screen keyboard; they apply to the next key or click.
    private(set) var stickyFlags: UInt64 = 0
    private var hardwareFlags: UInt64 = 0
    private var flags: UInt64 { stickyFlags | hardwareFlags }

    private var lastClick: (at: CGPoint, time: TimeInterval, count: Int)?
    private var momentum: CADisplayLink?
    private var velocity = CGPoint.zero
    private var lastMomentumTime: CFTimeInterval = 0
    private var repeatTimer: Timer?
    private var repeatingKey: UInt16?
    private var keyboardUp = false
    private var observers: [NSObjectProtocol] = []

    init(session: RemoteSession) {
        self.session = session
        videoSize = session.videoSize
        video = VideoView(videoLayer: session.sink.layer)
        super.init(frame: .zero)
        backgroundColor = .black

        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delaysContentTouches = false
        // One finger belongs to the Mac; moving around a zoomed picture takes two.
        scroll.panGestureRecognizer.minimumNumberOfTouches = 2
        scroll.panGestureRecognizer.allowedScrollTypesMask = []
        scroll.addSubview(video)
        addSubview(scroll)

        cursorView.isHidden = true
        cursorView.isUserInteractionEnabled = false
        addSubview(cursorView)

        proxy.canvas = self
        proxy.accessory = accessory
        addSubview(proxy)

        let touch = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        let pointer = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = touch
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.allowedTouchTypes = touch
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.3
        hold.allowedTouchTypes = touch
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = touch

        let click = UILongPressGestureRecognizer(target: self, action: #selector(pointerPressed(_:)))
        click.minimumPressDuration = 0
        click.allowableMovement = .greatestFiniteMagnitude
        click.allowedTouchTypes = pointer
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []

        for g in [tap, twoFingerTap, hold, pan, click, hover, wheel] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
        addInteraction(pointerInteraction)

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keyboardUp = true }
            },
            center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.keyboardUp = false
                    // A ⌘ or ⌃ latched on the key bar must not stay on once the bar that shows it is gone.
                    self.releaseSticky()
                    // Dismissed by the system rather than our button: take the keys back.
                    if !self.isKeyboardShown, self.window != nil { self.becomeFirstResponder() }
                    self.onKeyboardChange?(self.isKeyboardShown)
                    self.reportArea()
                }
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseEverything() }
            },
        ]
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        momentum?.invalidate()
        repeatTimer?.invalidate()
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        if scroll.frame != bounds {
            scroll.setZoomScale(1, animated: false)
            scroll.frame = bounds
            layoutVideo()
        }
    }

    private func layoutVideo() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        scroll.setZoomScale(1, animated: false)
        let fit = AVMakeRect(aspectRatio: videoSize, insideRect: bounds).size
        video.frame = CGRect(origin: .zero, size: fit)
        scroll.contentSize = fit
        centerVideo()
        reportArea()
    }

    private func centerVideo() {
        let content = scroll.contentSize, room = scroll.bounds.size
        let x = max(0, (room.width - content.width) / 2), y = max(0, (room.height - content.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func reportArea() {
        if let area { onArea?(area) }
    }

    /// The room for the picture; nil while a keyboard is taking some of it.
    var area: CGSize? { keyboardUp || window == nil ? nil : bounds.size }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { video }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerVideo() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
    }

    // MARK: Pointer events

    private func position(_ g: UIGestureRecognizer) -> (x: Double, y: Double) {
        let p = g.location(in: video)
        return (Double(max(0, min(1, p.x / max(video.bounds.width, 1)))), Double(max(0, min(1, p.y / max(video.bounds.height, 1)))))
    }

    private func mouse(_ kind: InputEvent.Kind, at p: (x: Double, y: Double), button: Int = 0, clicks: Int = 0, extra: UInt64 = 0) {
        var e = session.event(kind)
        e.x = p.x; e.y = p.y; e.button = button; e.clicks = clicks
        e.flags = flags | extra
        session.send(e)
    }

    /// 1 for a click, 2 for a double-click… counted the way a Mac does: quick, and in the same place.
    private func clickCount(_ g: UIGestureRecognizer) -> Int {
        let at = g.location(in: self), now = ProcessInfo.processInfo.systemUptime
        var count = 1
        if let last = lastClick, now - last.time < 0.4, hypot(at.x - last.at.x, at.y - last.at.y) < 28 { count = last.count + 1 }
        lastClick = (at, now, count)
        return count
    }

    private func click(_ g: UIGestureRecognizer, button: Int) {
        stopMomentum(sendEnd: true)
        let p = position(g), n = button == 0 ? clickCount(g) : 1
        mouse(.mouseMove, at: p)
        mouse(.mouseDown, at: p, button: button, clicks: n)
        mouse(.mouseUp, at: p, button: button, clicks: n)
        releaseSticky()
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) { click(g, button: 0) }
    @objc private func twoFingerTapped(_ g: UITapGestureRecognizer) { click(g, button: 1) }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let p = position(g)
        switch g.state {
        case .began:
            stopMomentum(sendEnd: true)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            mouse(.mouseMove, at: p)
            mouse(.mouseDown, at: p, clicks: 1)
        case .changed:
            mouse(.mouseDrag, at: p)
        case .ended, .cancelled, .failed:
            mouse(.mouseUp, at: p, clicks: 1)
            releaseSticky()
        default: break
        }
    }

    @objc private func pointerPressed(_ g: UILongPressGestureRecognizer) {
        let p = position(g), mods = KeyMap.flags(g.modifierFlags)
        if g.state == .began { pointerButton = g.buttonMask.contains(.secondary) ? 1 : 0 }
        let button = pointerButton
        switch g.state {
        case .began:
            stopMomentum(sendEnd: true)
            lastPointerClicks = button == 0 ? clickCount(g) : 1
            mouse(.mouseDown, at: p, button: button, clicks: lastPointerClicks, extra: mods)
        case .changed:
            mouse(.mouseDrag, at: p, button: button, extra: mods)
            moveCursor(to: g.location(in: self))
        case .ended, .cancelled, .failed:
            mouse(.mouseUp, at: p, button: button, clicks: lastPointerClicks, extra: mods)
            releaseSticky()
        default: break
        }
    }
    private var lastPointerClicks = 1
    private var pointerButton = 0

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            mouse(.mouseMove, at: position(g))
            moveCursor(to: g.location(in: self))
        default:
            cursorView.isHidden = true
        }
    }

    private func moveCursor(to p: CGPoint) {
        guard let cursor else { cursorView.isHidden = true; return }
        cursorView.isHidden = false
        cursorView.frame.origin = CGPoint(x: p.x - cursor.hotSpot.x, y: p.y - cursor.hotSpot.y)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        // The Mac's own pointer is drawn in its place.
        cursor == nil ? nil : .hidden()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g is UIHoverGestureRecognizer || other is UIHoverGestureRecognizer
    }

    // MARK: Scrolling

    /// Points on the Mac for each point a finger moves here, so content tracks the finger.
    private var scrollScale: CGFloat {
        let shown = video.frame.width
        return shown > 1 && session.remoteSize.width > 1 ? max(0.5, min(6, session.remoteSize.width / shown)) : 1
    }

    private func scroll(_ d: CGPoint, at p: (x: Double, y: Double), phase: UInt32 = 0, momentum: UInt32 = 0) {
        var e = session.event(.scroll)
        e.x = p.x; e.y = p.y; e.dx = Double(d.x); e.dy = Double(d.y)
        e.scrollPhase = phase; e.momentumPhase = momentum
        e.flags = flags
        session.send(e)
    }

    private var scrollAt = (x: 0.5, y: 0.5)

    @objc private func panned(_ g: UIPanGestureRecognizer) { handleScroll(g, scale: scrollScale) }
    @objc private func wheeled(_ g: UIPanGestureRecognizer) { handleScroll(g, scale: 1) }

    private func handleScroll(_ g: UIPanGestureRecognizer, scale: CGFloat) {
        switch g.state {
        case .began:
            stopMomentum(sendEnd: true)
            scrollAt = position(g)
            mouse(.mouseMove, at: scrollAt)
            g.setTranslation(.zero, in: self)
            scroll(.zero, at: scrollAt, phase: 1)
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            scroll(CGPoint(x: t.x * scale, y: t.y * scale), at: scrollAt, phase: 2)
        case .ended:
            scroll(.zero, at: scrollAt, phase: 4)
            let v = g.velocity(in: self)
            startMomentum(CGPoint(x: v.x * scale, y: v.y * scale))
        case .cancelled, .failed:
            scroll(.zero, at: scrollAt, phase: 8)
        default: break
        }
    }

    /// Keep scrolling after the finger lifts, slowing down the way scrolling does on iOS.
    private func startMomentum(_ v: CGPoint) {
        guard hypot(v.x, v.y) > 120 else { return }
        // A flick mostly along one axis stays on it.
        velocity = abs(v.y) > abs(v.x) * 3 ? CGPoint(x: 0, y: v.y) : abs(v.x) > abs(v.y) * 3 ? CGPoint(x: v.x, y: 0) : v
        lastMomentumTime = CACurrentMediaTime()
        scroll(.zero, at: scrollAt, momentum: 1)
        let link = CADisplayLink(target: self, selector: #selector(momentumStep(_:)))
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    @objc private func momentumStep(_ link: CADisplayLink) {
        let now = CACurrentMediaTime(), dt = min(0.05, now - lastMomentumTime)
        lastMomentumTime = now
        scroll(CGPoint(x: velocity.x * dt, y: velocity.y * dt), at: scrollAt, momentum: 2)
        let decay = pow(0.998, dt * 1000)
        velocity.x *= decay; velocity.y *= decay
        if hypot(velocity.x, velocity.y) < 25 { stopMomentum(sendEnd: true) }
    }

    private func stopMomentum(sendEnd: Bool) {
        guard momentum != nil else { return }
        momentum?.invalidate()
        momentum = nil
        if sendEnd { scroll(.zero, at: scrollAt, momentum: 3) }
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    /// Returns false when none of the presses was a key the Mac knows.
    func handle(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key, let code = KeyMap.keyCode(key.keyCode) else { continue }
            handled = true
            if let mod = KeyMap.modifier(key.keyCode) {
                if mod == KeyMap.capsLock {
                    guard down else { continue }
                    hardwareFlags ^= mod
                } else if down {
                    hardwareFlags |= mod
                } else {
                    hardwareFlags &= ~mod
                }
                var e = session.event(.flagsChanged)
                e.keyCode = code; e.flags = flags
                session.send(e)
            } else {
                var e = session.event(down ? .keyDown : .keyUp)
                e.keyCode = code; e.flags = flags
                session.send(e)
                if down {
                    startRepeat(code)
                    releaseSticky()
                } else if repeatingKey == code {
                    stopRepeat()
                }
            }
        }
        return handled
    }

    private func startRepeat(_ code: UInt16) {
        stopRepeat()
        guard flags & KeyMap.command == 0 else { return }
        repeatingKey = code
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.045, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let code = self.repeatingKey else { return }
                        var e = self.session.event(.keyDown)
                        e.keyCode = code; e.flags = self.flags; e.clicks = 1
                        self.session.send(e)
                    }
                }
            }
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatingKey = nil
    }

    /// Leaving the app mid-shortcut: the key-up never arrives, so let go of everything on the Mac.
    private func releaseEverything() {
        stopRepeat()
        stopMomentum(sendEnd: true)
        guard hardwareFlags & ~KeyMap.capsLock != 0 else { return }
        hardwareFlags &= KeyMap.capsLock
        var e = session.event(.flagsChanged)
        e.keyCode = 55; e.flags = flags
        session.send(e)
    }

    // MARK: On-screen keyboard

    var isKeyboardShown: Bool { proxy.isFirstResponder }

    func setKeyboard(shown: Bool) {
        if shown { proxy.becomeFirstResponder() } else { becomeFirstResponder(); releaseSticky() }
        onKeyboardChange?(isKeyboardShown)
    }

    /// Text from the on-screen keyboard (or dictation).
    func typed(_ text: String) {
        let keys = text.map { KeyMap.key(for: $0) }
        if keys.contains(where: { $0 == nil }) {
            session.type(text)
        } else {
            for k in keys.compactMap({ $0 }) { tapKey(k.code, shift: k.shift, keepSticky: true) }
        }
        releaseSticky()
    }

    /// Press and release one key, with whatever modifiers are latched.
    func tapKey(_ code: UInt16, shift: Bool = false, keepSticky: Bool = false) {
        let f = flags | (shift ? KeyMap.shift : 0)
        if f & ~KeyMap.capsLock == hardwareFlags & ~KeyMap.capsLock {
            for kind in [InputEvent.Kind.keyDown, .keyUp] {
                var e = session.event(kind)
                e.keyCode = code; e.flags = f
                session.send(e)
            }
        } else {
            session.sendShortcut(keyCode: code, flags: f)
        }
        if !keepSticky { releaseSticky() }
    }

    func toggleSticky(_ flag: UInt64) {
        stickyFlags ^= flag
        accessory.update()
    }

    private func releaseSticky() {
        guard stickyFlags != 0 else { return }
        stickyFlags = 0
        accessory.update()
    }
}

/// Hosts the video layer; the scroll view zooms this view.
private final class VideoView: UIView {
    private let videoLayer: CALayer

    init(videoLayer: CALayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        layer.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
}

/// First responder while the on-screen keyboard is up.
private final class KeyProxy: UIView, UIKeyInput {
    weak var canvas: RemoteCanvas?
    var accessory: UIView?

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessory }
    var hasText: Bool { true }
    func insertText(_ text: String) { canvas?.typed(text) }
    func deleteBackward() { canvas?.tapKey(51) }

    // A hardware keyboard's keys go to the Mac as the keys they are, not as the text they would type.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if canvas?.handle(presses, down: true) != true { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if canvas?.handle(presses, down: false) != true { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if canvas?.handle(presses, down: false) != true { super.pressesCancelled(presses, with: event) }
    }
}

/// The row above the on-screen keyboard with the keys it lacks: Escape, Tab, modifiers and arrows.
private final class KeyBar: UIInputView {
    private weak var canvas: RemoteCanvas?
    private var toggles: [(UIButton, UInt64)] = []

    init(canvas: RemoteCanvas) {
        self.canvas = canvas
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 52), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = .flexibleWidth

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center

        func key(_ title: String?, symbol: String? = nil, label: String, _ action: @escaping (RemoteCanvas) -> Void) -> UIButton {
            var config = UIButton.Configuration.glass()
            config.title = title
            config.image = symbol.map { UIImage(systemName: $0, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))! }
            config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 11, bottom: 8, trailing: 11)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
                var a = a; a.font = .systemFont(ofSize: 15, weight: .medium); return a
            }
            let b = UIButton(configuration: config, primaryAction: UIAction { [weak canvas] _ in
                UIDevice.current.playInputClick()
                if let canvas { action(canvas) }
            })
            b.accessibilityLabel = label
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
            return b
        }

        func modifier(_ title: String, _ flag: UInt64, label: String) -> UIButton {
            let b = key(title, label: label) { $0.toggleSticky(flag) }
            b.changesSelectionAsPrimaryAction = false
            toggles.append((b, flag))
            return b
        }

        let keys: [UIView] = [
            key("esc", label: "Escape") { $0.tapKey(53) },
            key(nil, symbol: "arrow.right.to.line", label: "Tab") { $0.tapKey(48) },
            modifier("⌘", KeyMap.command, label: "Command"),
            modifier("⌥", KeyMap.option, label: "Option"),
            modifier("⌃", KeyMap.control, label: "Control"),
            modifier("⇧", KeyMap.shift, label: "Shift"),
            key(nil, symbol: "arrow.left", label: "Left") { $0.tapKey(123) },
            key(nil, symbol: "arrow.down", label: "Down") { $0.tapKey(125) },
            key(nil, symbol: "arrow.up", label: "Up") { $0.tapKey(126) },
            key(nil, symbol: "arrow.right", label: "Right") { $0.tapKey(124) },
            key(nil, symbol: "delete.forward", label: "Forward Delete") { $0.tapKey(117) },
        ]
        keys.forEach(stack.addArrangedSubview)

        let scroller = UIScrollView()
        scroller.showsHorizontalScrollIndicator = false
        scroller.addSubview(stack)
        let hide = key(nil, symbol: "keyboard.chevron.compact.down", label: "Hide Keyboard") { $0.setKeyboard(shown: false) }

        for v in [scroller, stack, hide] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(scroller)
        addSubview(hide)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 52),
            scroller.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroller.topAnchor.constraint(equalTo: topAnchor),
            scroller.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroller.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -6),
            hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: scroller.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroller.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroller.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroller.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroller.frameLayoutGuide.heightAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Show which modifiers are latched.
    func update() {
        let sticky = canvas?.stickyFlags ?? 0
        for (button, flag) in toggles {
            let on = sticky & flag != 0
            guard button.isSelected != on else { continue }
            button.isSelected = on
            var config = on ? UIButton.Configuration.prominentGlass() : UIButton.Configuration.glass()
            if on { config.baseForegroundColor = .white }
            config.title = button.configuration?.title
            config.contentInsets = button.configuration?.contentInsets ?? .zero
            config.titleTextAttributesTransformer = button.configuration?.titleTextAttributesTransformer
            button.configuration = config
        }
    }
}

// MARK: SwiftUI

/// Lets the toolbar reach the canvas: the keyboard button lives in SwiftUI, the keyboard in UIKit.
@MainActor
final class CanvasControls: ObservableObject {
    fileprivate(set) weak var canvas: RemoteCanvas?
    @Published fileprivate(set) var keyboardShown = false

    func toggleKeyboard() { canvas?.setKeyboard(shown: !keyboardShown) }
    /// The room the picture has right now; nil while a keyboard is up.
    var area: CGSize? { canvas?.area }
}

struct RemoteCanvasView: UIViewRepresentable {
    let session: RemoteSession
    let controls: CanvasControls
    var videoSize: CGSize
    var cursor: (image: UIImage, hotSpot: CGPoint)?
    var onArea: (CGSize) -> Void

    func makeUIView(context: Context) -> RemoteCanvas {
        let v = RemoteCanvas(session: session)
        controls.canvas = v
        v.onKeyboardChange = { [weak controls] shown in controls?.keyboardShown = shown }
        return v
    }

    func updateUIView(_ v: RemoteCanvas, context: Context) {
        v.videoSize = videoSize
        if v.cursor?.image !== cursor?.image { v.cursor = cursor }
        v.onArea = onArea
    }
}
