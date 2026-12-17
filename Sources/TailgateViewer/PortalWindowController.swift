import AppKit
import TailgateCore
import TailgateMedia

extension Notification.Name {
    public static let tailgateToggleStats = Notification.Name("TailgateToggleStats")
    public static let tailgateToggleSound = Notification.Name("TailgateToggleSound")
}

/// Lets the controller see events before AppKit's title bar does.
final class PortalWindow: NSWindow {
    /// Return true to consume the event.
    var eventFilter: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if eventFilter?(event) == true { return }
        super.sendEvent(event)
    }
}

/// A native window showing one remote window.
///
/// An app window has no chrome of its own: the picture fills the whole window, and this window's close,
/// minimise and zoom buttons sit on top of the remote window's. A whole display keeps a title bar and toolbar.
@MainActor
final class PortalWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let portalID: UInt32
    let windowID: UInt32
    let isDisplay: Bool
    weak var connection: HostConnection?

    let sink = VideoSink()
    /// Only touched on `mediaQueue`.
    private nonisolated(unsafe) let reassembler = FrameReassembler()
    private let mediaQueue = DispatchQueue(label: "tailgate.portal.media", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []
    private var tickTimer: DispatchSourceTimer?
    private lazy var audio = AudioPlayer()
    private var audioOn = false
    private var lastKeyframeRequest: CFAbsoluteTime = 0

    private let portalView: PortalView
    private let statsView = NSVisualEffectView()
    private let statsLabel = NSTextField(labelWithString: "")
    private var statsTimer: Timer?
    private var lastStats = (frames: 0, bytes: 0, at: CFAbsoluteTimeGetCurrent())
    private var resizeWork: DispatchWorkItem?
    private var lastSentSize: CGSize
    private var closingFromRemote = false

    // The bar that drops down at the top of a full-screen desktop.
    private var spaceBar: NSView?
    private var spaceBarTop: NSLayoutConstraint?
    private weak var spaceSoundButton: NSButton?
    private var spaceMonitor: Any?
    private var spaceBarShown = false
    private var spaceBarReveal: DispatchWorkItem?
    private var spaceBarHide: DispatchWorkItem?

    private static let audioItem = NSToolbarItem.Identifier("audio")
    private static let resolutionItem = NSToolbarItem.Identifier("resolution")
    private static let spaceItem = NSToolbarItem.Identifier("space")

    /// Whole-display portals: follow the viewer window size, or a fixed resolution scaled to fit.
    static let fixedResolutions: [CGSize] = [
        CGSize(width: 1280, height: 800), CGSize(width: 1440, height: 900), CGSize(width: 1680, height: 1050),
        CGSize(width: 1920, height: 1200), CGSize(width: 2560, height: 1600),
    ]
    private var fixedResolution: CGSize? {
        get {
            guard let s = UserDefaults.standard.string(forKey: "displayResolution"), s != "match" else { return nil }
            let p = s.split(separator: "x").compactMap { Double($0) }
            return p.count == 2 ? CGSize(width: p[0], height: p[1]) : nil
        }
        set {
            UserDefaults.standard.set(newValue.map { "\(Int($0.width))x\(Int($0.height))" } ?? "match", forKey: "displayResolution")
        }
    }
    private var lastResolutionSent: CGSize = .zero
    private static let statsItem = NSToolbarItem.Identifier("stats")

    init(portalID: UInt32, windowID: UInt32, title: String, hostName: String, size: CGSize, connection: HostConnection,
         isDisplay: Bool = false) {
        self.portalID = portalID
        self.windowID = windowID
        self.isDisplay = isDisplay
        self.connection = connection
        self.portalView = PortalView(sink: sink, portalID: portalID, isDisplay: isDisplay)
        self.lastSentSize = size

        let window = PortalWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = title
        window.subtitle = hostName
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 240, height: 160)
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = .windowBackgroundColor
        window.titlebarSeparatorStyle = .none
        if isDisplay {
            window.tabbingMode = .preferred
            window.tabbingIdentifier = "tailgate.portal"
        } else {
            // The remote window brings its own title bar; ours is invisible and only carries the buttons.
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.tabbingMode = .disallowed
            window.backgroundColor = .black
        }
        window.acceptsMouseMovedEvents = true
        super.init(window: window)

        let container = NSView()
        container.wantsLayer = true
        window.contentView = container
        portalView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(portalView)
        // A display's picture sits below the title bar; an app window's fills the window.
        NSLayoutConstraint.activate([
            portalView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            portalView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            portalView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            portalView.topAnchor.constraint(equalTo: isDisplay ? container.safeAreaLayoutGuide.topAnchor : container.topAnchor),
        ])
        setUpStats(in: container)
        if isDisplay { setUpToolbar(window) }
        // Size the window so the picture area equals the remote window.
        let chrome = window.frame.height - videoAreaSize.height
        window.setContentSize(NSSize(width: size.width, height: size.height + chrome))
        if !isDisplay {
            window.eventFilter = { [weak self] e in self?.filterTitleBarEvent(e) ?? false }
            if let close = window.standardWindowButton(.closeButton) {
                // AppKit puts the buttons back whenever it lays the title bar out.
                close.postsFrameChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: close, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutTitleButtons() }
                })
            }
        }

        portalView.send = { [weak connection] ev in connection?.send(.input(ev)) }
        portalView.onSpotlight = { [weak connection] in connection?.openSpotlight() }
        portalView.onMayClose = { [weak connection] in connection?.checkStillOpen(windowID) }
        reassembler.onFrame = { [sink] data, _ in sink.handle(data) }
        reassembler.onNeedKeyframe = { [weak self] in self?.needKeyframe() }
        reassembler.onNack = { [weak connection] seq, indices in connection?.sendNack(portal: portalID, seq: seq, indices: indices) }
        sink.onNeedKeyframe = { [weak self] in self?.needKeyframe() }

        let t = DispatchSource.makeTimerSource(queue: mediaQueue)
        t.schedule(deadline: .now() + 0.01, repeating: 0.01)
        t.setEventHandler { [weak self] in self?.reassembler.tick() }
        t.resume()
        tickTimer = t

        window.delegate = self
        observers.append(NotificationCenter.default.addObserver(forName: .tailgateToggleStats, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isKeyWindow == true else { return }
                self.toggleStats()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .tailgateToggleSound, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isKeyWindow == true else { return }
                self.setAudio(!self.audioOn)
            }
        })
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        guard let window else { return }
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(portalView)
        if isDisplay { applyResolutionMode(); return }
        // If the viewer clamped the size (small screen), tell the host to match.
        let s = videoAreaSize
        if abs(s.width - lastSentSize.width) > 2 || abs(s.height - lastSentSize.height) > 2 { scheduleResize(immediate: true) }
    }

    // MARK: Media (called from the UDP thread)

    nonisolated func receiveVideo(_ h: MediaHeader, _ payload: Data) {
        mediaQueue.async { [weak self] in
            payload.withUnsafeBytes { self?.reassembler.add(h, payload: $0) }
        }
    }

    private nonisolated func needKeyframe() {
        let now = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard now - self.lastKeyframeRequest > 0.15 else { return }
            self.lastKeyframeRequest = now
            self.connection?.send(.requestKeyframe(portal: self.portalID))
        }
    }

    /// The part of the window the picture fills.
    private var videoAreaSize: CGSize {
        guard let window else { return .zero }
        return isDisplay ? window.contentLayoutRect.size : (window.contentView?.bounds.size ?? window.contentLayoutRect.size)
    }

    // MARK: Title bar of an app window

    /// The remote window's close…zoom buttons, in points from its top-left corner; nil until the host says.
    private var remoteButtons: CGRect?
    /// A press in the title strip that is not yet a click (goes to the remote app) or a drag (moves this window).
    private var pendingTitleDown: NSEvent?

    /// The host says where the remote window's buttons are; put ours exactly over them.
    func setTitleButtons(_ r: CGRect) {
        guard !isDisplay, let window, r.width > 20, r.height > 6, r.minX >= 0, r.minX < 80, r.midY > 4, r.midY < 48 else { return }
        remoteButtons = r
        // A blank toolbar is how AppKit makes the title bar tall enough for buttons that sit lower.
        let style: NSWindow.ToolbarStyle? = r.midY > 22.5 ? .unified : r.midY > 16.5 ? .unifiedCompact : nil
        let frame = window.frame
        if let style {
            if window.toolbar == nil {
                let tb = NSToolbar(identifier: "tailgate.portal.blank")
                tb.allowsUserCustomization = false
                window.toolbar = tb
            }
            window.toolbarStyle = style
        } else {
            window.toolbar = nil
        }
        if window.frame != frame { window.setFrame(frame, display: true) }
        window.standardWindowButton(.closeButton)?.superview?.layoutSubtreeIfNeeded()
        layoutTitleButtons()
    }

    private func layoutTitleButtons() {
        guard !isDisplay, let window, let r = remoteButtons, !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton), let bar = close.superview else { return }
        // Each button is placed outright from the remote ones' frame (close to zoom, as the host
        // measured it), never relative to where AppKit has it now: this runs again whenever one of
        // them moves, and after a title bar change AppKit puts some back but not others, so anything
        // worked out from their current positions can leave them scattered.
        let step = (r.width - r.height) / 2             // centre to centre; the buttons are r.height wide
        let spacing = (16...28).contains(step) ? step : 20
        for (i, b) in [close, mini, zoom].enumerated() {
            let c = bar.convert(NSPoint(x: r.midX + CGFloat(i - 1) * spacing, y: window.frame.height - r.midY), from: nil)
            let target = NSPoint(x: (c.x - b.frame.width / 2).rounded(), y: (c.y - b.frame.height / 2).rounded())
            if abs(b.frame.minX - target.x) > 0.5 || abs(b.frame.minY - target.y) > 0.5 { b.setFrameOrigin(target) }
        }
    }

    /// Whether a point (window coordinates) is in the strip that stands in for the remote window's title bar.
    private func inTitleStrip(_ p: NSPoint) -> Bool {
        guard let window else { return false }
        let size = window.frame.size
        var strip = size.height - window.contentLayoutRect.height
        if let r = remoteButtons { strip = max(strip, min(60, r.minY + r.maxY)) }
        // Leave the outer few points to AppKit, for resizing from the edges.
        guard p.x > 4, p.x < size.width - 4, p.y < size.height - 4, p.y >= size.height - strip else { return false }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let b = window.standardWindowButton(kind), b.convert(b.bounds, to: nil).insetBy(dx: -4, dy: -4).contains(p) {
                return false
            }
        }
        return true
    }

    /// The title strip belongs to the remote app, except that dragging it moves this window. A press there
    /// is held back until it turns out to be a click (sent on to the app) or a drag (kept here).
    private func filterTitleBarEvent(_ e: NSEvent) -> Bool {
        guard let window, !window.styleMask.contains(.fullScreen) else { return false }
        switch e.type {
        case .leftMouseDragged:
            guard let down = pendingTitleDown else { return false }
            if hypot(e.locationInWindow.x - down.locationInWindow.x, e.locationInWindow.y - down.locationInWindow.y) > 3 {
                pendingTitleDown = nil
                window.performDrag(with: down)
            }
            return true
        case .leftMouseUp:
            guard let down = pendingTitleDown else { return false }
            pendingTitleDown = nil
            portalView.mouseDown(with: down)
            portalView.mouseUp(with: e)
            return true
        case .leftMouseDown:
            guard inTitleStrip(e.locationInWindow) else { return false }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            pendingTitleDown = e
            return true
        case .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel:
            guard inTitleStrip(e.locationInWindow) else { return false }
            switch e.type {
            case .rightMouseDown: portalView.rightMouseDown(with: e)
            case .rightMouseUp: portalView.rightMouseUp(with: e)
            case .otherMouseDown: portalView.otherMouseDown(with: e)
            case .otherMouseUp: portalView.otherMouseUp(with: e)
            default: portalView.scrollWheel(with: e)
            }
            return true
        default:
            return false
        }
    }

    // MARK: Toolbar

    private func setUpToolbar(_ window: NSWindow) {
        let tb = NSToolbar(identifier: "tailgate.portal.toolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        tb.allowsUserCustomization = false
        window.toolbar = tb
        window.toolbarStyle = .unifiedCompact
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        isDisplay ? [.flexibleSpace, Self.spaceItem, Self.resolutionItem, Self.audioItem, Self.statsItem]
                  : [.flexibleSpace, Self.audioItem, Self.statsItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.resolutionItem {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Resolution"
            item.toolTip = "Display resolution"
            item.image = NSImage(systemSymbolName: "rectangle.arrowtriangle.2.outward", accessibilityDescription: "Resolution")
            item.menu = makeResolutionMenu()
            item.showsIndicator = true
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.isBordered = true
        item.target = self
        if id == Self.audioItem {
            item.label = "Sound"
            item.toolTip = "Play this app's sound on this Mac"
            item.image = NSImage(systemSymbolName: "speaker.slash", accessibilityDescription: "Sound off")
            item.action = #selector(toggleAudio(_:))
        } else if id == Self.spaceItem {
            item.label = "Show as Space"
            item.toolTip = "Show this desktop as a Space: swipe between it and this Mac’s desktops"
            item.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "Show as Space")
            item.action = #selector(toggleSpace(_:))
        } else if id == Self.statsItem {
            item.label = "Stream Info"
            item.toolTip = "Show stream info"
            item.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "Stream info")
            item.action = #selector(toggleStatsAction(_:))
        }
        return item
    }

    @objc private func toggleAudio(_ sender: Any?) { setAudio(!audioOn) }

    private func setAudio(_ on: Bool) {
        guard on != audioOn else { return }
        audioOn = on
        if audioOn { audio.start() } else { audio.stop() }
        window?.toolbar?.items.first { $0.itemIdentifier == Self.audioItem }?.image =
            NSImage(systemSymbolName: audioOn ? "speaker.wave.2.fill" : "speaker.slash",
                    accessibilityDescription: audioOn ? "Sound on" : "Sound off")
        spaceSoundButton?.image = NSImage(systemSymbolName: audioOn ? "speaker.wave.2.fill" : "speaker.slash",
                                          accessibilityDescription: audioOn ? "Sound on" : "Sound off")
        connection?.setAudioRouting(portal: portalID, player: audioOn ? audio : nil)
        connection?.send(.setAudio(portal: portalID, enabled: audioOn))
    }

    @objc private func toggleStatsAction(_ sender: Any?) { toggleStats() }

    // MARK: Stats

    private func setUpStats(in container: NSView) {
        statsView.material = .hudWindow
        statsView.blendingMode = .withinWindow
        statsView.state = .active
        statsView.wantsLayer = true
        statsView.layer?.cornerRadius = 8
        statsView.isHidden = true
        statsView.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        statsLabel.textColor = .labelColor
        statsLabel.maximumNumberOfLines = 0
        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        statsView.addSubview(statsLabel)
        container.addSubview(statsView)
        NSLayoutConstraint.activate([
            statsLabel.leadingAnchor.constraint(equalTo: statsView.leadingAnchor, constant: 10),
            statsLabel.trailingAnchor.constraint(equalTo: statsView.trailingAnchor, constant: -10),
            statsLabel.topAnchor.constraint(equalTo: statsView.topAnchor, constant: 7),
            statsLabel.bottomAnchor.constraint(equalTo: statsView.bottomAnchor, constant: -7),
            statsView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            statsView.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 12),
        ])
    }

    private func toggleStats() {
        statsView.isHidden.toggle()
        statsTimer?.invalidate()
        statsTimer = nil
        guard !statsView.isHidden else { return }
        updateStats()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
    }

    private func updateStats() {
        let now = CFAbsoluteTimeGetCurrent()
        let frames = sink.framesShown, bytes = sink.bytesIn
        let dt = max(0.001, now - lastStats.at)
        let fps = Double(frames - lastStats.frames) / dt
        let mbps = Double(bytes - lastStats.bytes) * 8 / dt / 1_000_000
        lastStats = (frames, bytes, now)
        let vs = sink.videoSize
        let rtt = connection?.rtt.map { String(format: "%.0f ms", $0 * 1000) } ?? "—"
        statsLabel.stringValue = """
        \(Int(vs.width))×\(Int(vs.height))   \(String(format: "%.0f", fps)) fps
        \(String(format: "%.1f", mbps)) Mbps   RTT \(rtt)
        Recovered \(reassembler.recoveredFrames)   Lost \(reassembler.lostFrames)   Decode errors \(sink.decodeFailures)
        """
    }

    // MARK: Space (a display view in full screen)

    /// Show the remote desktop full screen. macOS gives a full-screen window its own Space, so the usual
    /// swipe (or ⌃←/⌃→) moves between this Mac's desktops and the remote one.
    func enterSpace() {
        guard isDisplay, let window, !window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }

    @objc private func toggleSpace(_ sender: Any?) { window?.toggleFullScreen(nil) }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        // The remote desktop has its own menu bar and Dock at the screen edges; this Mac's must not slide over them.
        isDisplay ? [.fullScreen, .hideMenuBar, .hideDock, .autoHideToolbar] : proposed
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        if isDisplay { window?.backgroundColor = .black }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        window?.makeFirstResponder(portalView)
        if isDisplay { startSpaceBar() }
        scheduleResize(immediate: true)
    }

    func windowWillExitFullScreen(_ notification: Notification) { stopSpaceBar() }

    func windowDidExitFullScreen(_ notification: Notification) {
        window?.backgroundColor = isDisplay ? .windowBackgroundColor : .black
        layoutTitleButtons()
        scheduleResize(immediate: true)
    }

    // MARK: Space bar

    /// Full screen hides this window's title bar and this Mac's menu bar, so nothing on screen would
    /// lead back out. Resting the pointer on the top edge drops this bar down instead.
    private func makeSpaceBar(in container: NSView) -> NSView {
        func button(_ symbol: String, _ tip: String, _ action: Selector, title: String? = nil) -> NSButton {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage()
            let b = title.map { NSButton(title: $0, image: image, target: self, action: action) }
                ?? NSButton(image: image, target: self, action: action)
            b.isBordered = false
            b.imagePosition = title == nil ? .imageOnly : .imageLeading
            b.contentTintColor = .labelColor
            b.font = .systemFont(ofSize: 13, weight: .medium)
            b.toolTip = tip
            b.setContentHuggingPriority(.required, for: .horizontal)
            return b
        }
        let name = NSTextField(labelWithString: connection?.hostName ?? window?.title ?? "")
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        name.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        let divider = NSBox()
        divider.boxType = .separator
        let sound = button(audioOn ? "speaker.wave.2.fill" : "speaker.slash", "Play or mute this Mac’s sound", #selector(toggleAudio(_:)))
        spaceSoundButton = sound
        let stack = NSStackView(views: [
            name, divider,
            button("arrow.down.right.and.arrow.up.left", "Leave full screen (⌃⌘F)", #selector(toggleSpace(_:)), title: "Exit Full Screen"),
            sound,
            button("gauge.with.dots.needle.33percent", "Show stream info", #selector(toggleStatsAction(_:))),
            button("xmark", "Close this desktop", #selector(closeFromSpaceBar(_:))),
        ])
        stack.orientation = .horizontal
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let bar: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 20
            glass.contentView = stack
            bar = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .hudWindow
            blur.blendingMode = .withinWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 20
            blur.layer?.cornerCurve = .continuous
            blur.layer?.masksToBounds = true
            blur.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: blur.leadingAnchor), stack.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
                stack.topAnchor.constraint(equalTo: blur.topAnchor), stack.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            ])
            bar = blur
        }
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.alphaValue = 0
        container.addSubview(bar)
        let top = bar.topAnchor.constraint(equalTo: container.topAnchor, constant: -48)
        spaceBarTop = top
        NSLayoutConstraint.activate([
            top, bar.heightAnchor.constraint(equalToConstant: 40),
            bar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])
        return bar
    }

    @objc private func closeFromSpaceBar(_ sender: Any?) { window?.close() }

    private func startSpaceBar() {
        guard spaceMonitor == nil, let container = window?.contentView else { return }
        if spaceBar == nil { spaceBar = makeSpaceBar(in: container) }
        container.layoutSubtreeIfNeeded()
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in
            MainActor.assumeIsolated { self?.pointerMoved(e) }
            return e
        }
        // Show it once on the way in, so it is clear where the way out is.
        setSpaceBar(shown: true)
        scheduleSpaceBarHide(after: 3)
    }

    private func stopSpaceBar() {
        if let m = spaceMonitor { NSEvent.removeMonitor(m) }
        spaceMonitor = nil
        spaceBarReveal?.cancel(); spaceBarReveal = nil
        spaceBarHide?.cancel(); spaceBarHide = nil
        spaceBarShown = false
        spaceBarTop?.constant = -48
        spaceBar?.alphaValue = 0
    }

    private func pointerMoved(_ e: NSEvent) {
        guard let window, e.window === window, let container = window.contentView, let bar = spaceBar else { return }
        let p = e.locationInWindow
        let fromTop = container.bounds.height - p.y
        if spaceBarShown {
            // Stays while the pointer is on it or still up at the edge; a little slack makes it easy to reach.
            if bar.frame.insetBy(dx: -30, dy: -24).contains(p) || fromTop <= 4 {
                spaceBarHide?.cancel(); spaceBarHide = nil
            } else if spaceBarHide == nil {
                scheduleSpaceBarHide(after: 0.5)
            }
        } else if fromTop <= 2 {
            // The remote Mac's menu bar is up here too: only a pointer that rests on the edge asks for the bar.
            guard spaceBarReveal == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.spaceBarReveal = nil
                self?.setSpaceBar(shown: true)
            }
            spaceBarReveal = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        } else {
            spaceBarReveal?.cancel(); spaceBarReveal = nil
        }
    }

    private func scheduleSpaceBarHide(after delay: TimeInterval) {
        spaceBarHide?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.spaceBarHide = nil
            self?.setSpaceBar(shown: false)
        }
        spaceBarHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setSpaceBar(shown: Bool) {
        guard shown != spaceBarShown, let bar = spaceBar else { return }
        spaceBarShown = shown
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            spaceBarTop?.animator().constant = shown ? 10 : -48
            bar.animator().alphaValue = shown ? 1 : 0
        }
    }

    // MARK: Window delegate

    func windowDidResize(_ notification: Notification) { layoutTitleButtons(); scheduleResize(immediate: false) }
    func windowDidEndLiveResize(_ notification: Notification) { scheduleResize(immediate: true) }

    private func scheduleResize(immediate: Bool) {
        if isDisplay {
            // Match-window mode: re-size the host's virtual display once the user settles.
            guard fixedResolution == nil else { return }
            resizeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let window = self.window, !window.inLiveResize else { return }
                self.resizeWork = nil
                self.sendResolution(videoAreaSize)
            }
            resizeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0.05 : 0.35), execute: work)
            return
        }
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            defer { self.resizeWork = nil }
            let s = self.videoAreaSize
            guard abs(s.width - self.lastSentSize.width) > 1 || abs(s.height - self.lastSentSize.height) > 1 else { return }
            self.lastSentSize = s
            self.connection?.send(.resize(portal: self.portalID, width: s.width.rounded(), height: s.height.rounded()))
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.12), execute: work)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        connection?.send(.focus(portal: portalID))
        SystemShortcutTap.shared.focus(portalView)
        layoutTitleButtons()
    }

    func windowDidResignKey(_ notification: Notification) {
        portalView.releaseModifiers()
        SystemShortcutTap.shared.unfocus(portalView)
        pendingTitleDown = nil
        layoutTitleButtons()
    }

    func windowWillClose(_ notification: Notification) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        stopSpaceBar()
        SystemShortcutTap.shared.unfocus(portalView)
        tickTimer?.cancel()
        statsTimer?.invalidate()
        if audioOn { audio.stop() }
        if !closingFromRemote { connection?.send(.close(portal: portalID)) }
        connection?.portalClosed(portalID)
    }

    func remoteClosed(reason: String) {
        closingFromRemote = true
        Log.info("viewer: portal \(portalID) closed by host: \(reason)")
        window?.close()
    }

    func setTitle(_ title: String) { window?.title = title }

    func setCursor(_ c: NSCursor) { portalView.cursor = c }

    private func sendResolution(_ size: CGSize) {
        let s = CGSize(width: size.width.rounded(), height: size.height.rounded())
        guard abs(s.width - lastResolutionSent.width) > 1 || abs(s.height - lastResolutionSent.height) > 1 else { return }
        lastResolutionSent = s
        connection?.send(.setDisplayResolution(portal: portalID, width: s.width, height: s.height))
    }

    private func applyResolutionMode() {
        guard let window else { return }
        if let fixed = fixedResolution {
            window.contentAspectRatio = fixed
            // Keep the window's width, adopt the fixed aspect ratio.
            let w = videoAreaSize.width
            let chrome = window.frame.height - videoAreaSize.height
            var f = window.frame
            let top = f.maxY
            f.size.height = (w * fixed.height / fixed.width).rounded() + chrome
            f.origin.y = top - f.size.height
            window.setFrame(f, display: true)
            sendResolution(fixed)
        } else {
            // Setting resize increments is what clears an aspect ratio. Never assign a zero aspect ratio:
            // AppKit then computes a NaN frame when the window is tiled or snapped, and throws.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            window.resizeIncrements = NSSize(width: 1, height: 1)
            sendResolution(videoAreaSize)
        }
        updateResolutionMenu()
    }

    @objc private func chooseResolution(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? NSValue { fixedResolution = v.sizeValue } else { fixedResolution = nil }
        lastResolutionSent = .zero
        applyResolutionMode()
    }

    private var resolutionMenu: NSMenu?

    private func updateResolutionMenu() {
        let fixed = fixedResolution
        for item in resolutionMenu?.items ?? [] {
            if let v = item.representedObject as? NSValue { item.state = fixed == v.sizeValue ? .on : .off }
            else if item.action != nil { item.state = fixed == nil ? .on : .off }
        }
    }

    private func makeResolutionMenu() -> NSMenu {
        let menu = NSMenu(title: "Resolution")
        let match = NSMenuItem(title: "Match Window Size", action: #selector(chooseResolution(_:)), keyEquivalent: "")
        match.target = self
        menu.addItem(match)
        menu.addItem(.separator())
        let header = NSMenuItem(title: "Scaled", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for r in Self.fixedResolutions {
            let item = NSMenuItem(title: "\(Int(r.width)) × \(Int(r.height))", action: #selector(chooseResolution(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSValue(size: r)
            menu.addItem(item)
        }
        resolutionMenu = menu
        updateResolutionMenu()
        return menu
    }

    /// Fixed-resolution mode: keep the window's aspect matched to what the host reports.
    func displayResized(to size: CGSize) {
        guard isDisplay, fixedResolution != nil, size.width > 0, size.height > 0 else { return }
        window?.contentAspectRatio = size
    }

    /// The host reports the window's real size (apps can refuse sizes). Match it so there are no black bars.
    func remoteResized(to size: CGSize) {
        if isDisplay { displayResized(to: size); return }
        guard !isDisplay, let window, !window.inLiveResize, resizeWork == nil || resizeWork!.isCancelled || lastSentSize == size else {
            return
        }
        let current = videoAreaSize
        guard abs(current.width - size.width) > 1.5 || abs(current.height - size.height) > 1.5 else { return }
        if window.styleMask.contains(.fullScreen) { return }
        let chrome = window.frame.height - current.height
        var frame = window.frame
        let top = frame.maxY
        frame.size = CGSize(width: size.width, height: size.height + chrome)
        frame.origin.y = top - frame.size.height
        lastSentSize = size
        window.setFrame(frame, display: true, animate: false)
    }
}
