import AppKit
import ScreenCaptureKit
import TailgateCore

enum PortalError: LocalizedError {
    case windowNotFound, captureFailed(String), cancelled
    var errorDescription: String? {
        switch self {
        case .windowNotFound: return "That window is no longer available."
        case .captureFailed(let s): return "Couldn't capture the window: \(s)"
        case .cancelled: return "The window was closed before it finished opening."
        }
    }
}

/// One shared window: owns its placement on the Stage, input, and media pipeline.
@MainActor
final class HostPortal {
    let id: UInt32
    let windowID: CGWindowID
    private(set) var pid: pid_t = 0
    private(set) var app = ""
    private(set) var title = ""
    let pipeline: MediaPipeline
    weak var session: HostSession?

    private var ax: AXWindow?
    /// The window's close…zoom buttons, in points from its top-left corner (read once: they don't move).
    private(set) var titleButtonsFrame: CGRect?

    /// Keep the buttons' patch of the picture painted over as the window changes size.
    private func updateButtonCover() {
        guard displayID == nil, let b = titleButtonsFrame, frame.width > 0, frame.height > 0 else {
            pipeline.capture.cover = nil
            return
        }
        // Where the app put its buttons, and where a standard title bar has them: an app that moves its
        // buttons (Electron's do) still gets the capsule drawn in the standard place.
        let r = b.insetBy(dx: -4, dy: -7).union(CGRect(x: 4, y: 1, width: 60, height: 26))
        pipeline.capture.cover = CGRect(x: r.minX / frame.width, y: max(0, r.minY) / frame.height,
                                        width: r.width / frame.width, height: r.height / frame.height)
    }
    var originalFrame: CGRect?
    private(set) var frame: CGRect = .zero
    private var scale: CGFloat = 2
    private var onStage = false
    private var pollTimer: Timer?
    private var keyframeRequests = 0
    private var lastPacketCounts = (sent: 0, resent: 0)
    private var quietTicks = 0
    private var closed = false
    /// Non-nil when this portal shows a whole display instead of one window.
    private(set) var displayID: CGDirectDisplayID?

    init(id: UInt32, windowID: CGWindowID, session: HostSession) {
        self.id = id
        self.windowID = windowID
        self.session = session
        pipeline = MediaPipeline(portal: id, token: session.token)
        pipeline.capture.onAspectMismatch = { [weak self] in
            DispatchQueue.main.async { Task { await self?.syncFrame(force: true) } }
        }
        pipeline.onStopped = { [weak self] err in
            DispatchQueue.main.async { self?.session?.portalEnded(self, reason: err?.localizedDescription ?? "Window closed") }
        }
    }

    var displayTitle: String { displayID != nil ? title : (title.isEmpty ? app : "\(app) — \(title)") }

    /// Share an entire display. No moving/resizing; input maps onto the display's bounds.
    func openDisplay(_ id: CGDirectDisplayID, name: String) async throws -> CGSize {
        guard let content = try? await WindowCatalog.shareable(),
              let d = content.displays.first(where: { $0.displayID == id }) else { throw PortalError.windowNotFound }
        displayID = id
        app = "Display"
        title = name
        frame = CGDisplayBounds(id)
        if let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 { scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width) }
        let (pw, ph) = pixelSize(frame.size)
        do {
            try await pipeline.start(display: d, width: pw, height: ph)
        } catch {
            throw PortalError.captureFailed(error.localizedDescription)
        }
        if closed { pipeline.stop(); throw PortalError.cancelled }
        Log.info("portal \(self.id): opened display \(id) \(Int(frame.width))x\(Int(frame.height))pt @\(scale)x")
        return frame.size
    }

    /// Opening takes a while (the Stage may have to be created), and the portal can be closed meanwhile:
    /// the viewer disconnects, the host stops sharing, another Mac takes the window. `close` has already
    /// put the window back by then, so opening must stop there rather than move it or start capturing.
    private func stopIfClosed() throws {
        if closed { throw PortalError.cancelled }
    }

    func open(requested: CGSize) async throws -> CGSize {
        guard let win = await WindowCatalog.find(windowID), let owner = win.owningApplication else { throw PortalError.windowNotFound }
        try stopIfClosed()
        pid = owner.processID
        app = owner.applicationName
        title = win.title ?? ""

        ax = AXWindow.find(pid: pid, windowID: windowID)
        if ax == nil { Log.warn("portal \(id): no AX handle (Accessibility permission?); streaming without move/resize") }
        if let ax {
            if ax.isMinimized { ax.unminimize(); try? await Task.sleep(nanoseconds: 600_000_000) }
            if ax.isFullScreen { ax.exitFullScreen(); try? await Task.sleep(nanoseconds: 1_000_000_000) }
            try stopIfClosed()
            if originalFrame == nil { originalFrame = WindowJournal.original(windowID: windowID) ?? ax.frame }
            if let of = originalFrame { WindowJournal.record(windowID: windowID, pid: pid, frame: of) }
        }

        let target = requested.width > 50 && requested.height > 50 ? requested : win.frame.size
        var stageReady = false
        if ax != nil, Stage.shared.isEnabled { stageReady = await Stage.shared.ensure() != nil }
        try stopIfClosed()
        if let ax, stageReady, let usable = Stage.shared.usableRect() {
            let size = CGSize(width: min(target.width, usable.width), height: min(target.height, usable.height))
            ax.setFrame(CGRect(origin: usable.origin, size: size))
            Log.info("portal \(id): target \(target) usable \(usable) → set \(size), got \(String(describing: ax.frame))")
            onStage = true
            scale = Stage.shared.scale
        } else {
            if let ax {
                let vis = Self.screen(containing: ax.frame ?? win.frame)?.visibleFrame.size ?? target
                ax.setSize(CGSize(width: min(target.width, vis.width), height: min(target.height, vis.height)))
            }
            scale = Self.screen(containing: ax?.frame ?? win.frame)?.backingScaleFactor ?? 2
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        try stopIfClosed()
        frame = ax?.frame ?? win.frame
        ax?.raise()
        session?.server?.focusedPortal = self

        titleButtonsFrame = ax?.titleButtonsFrame
        updateButtonCover()
        let (pw, ph) = pixelSize(frame.size)
        do {
            try await pipeline.start(window: win, width: pw, height: ph)
        } catch {
            if !closed { restore() }
            throw PortalError.captureFailed(error.localizedDescription)
        }
        if closed { pipeline.stop(); throw PortalError.cancelled }
        startPolling()
        Log.info("portal \(id): opened \(displayTitle) \(Int(frame.width))x\(Int(frame.height))pt @\(scale)x stage=\(onStage)")
        return frame.size
    }

    private func pixelSize(_ s: CGSize) -> (Int, Int) {
        // What the encoder can keep up with at 60 fps (an M4 manages 60 fps up to about 14 megapixels);
        // "Sharper" in Settings trades frame rate for every pixel of a 6K screen.
        let maxPixels = Double(ProcessInfo.processInfo.environment["TAILGATE_MAX_PIXELS"] ?? "")
            ?? (UserDefaults.standard.object(forKey: "maxMegapixels") as? Double ?? 14.8) * 1_000_000
        var sc = Double(scale)
        let area = Double(s.width * s.height)
        if area * sc * sc > maxPixels { sc = (maxPixels / area).squareRoot() }
        let w = max(64, Int(Double(s.width) * sc) & ~1)
        let h = max(64, Int(Double(s.height) * sc) & ~1)
        return (w, h)
    }

    static func screen(containing r: CGRect) -> NSScreen? {
        guard let primary = NSScreen.screens.first else { return nil }
        // Convert top-left global → AppKit bottom-left.
        let p = CGPoint(x: r.midX, y: primary.frame.height - r.midY)
        return NSScreen.screens.first { $0.frame.contains(p) } ?? NSScreen.main
    }

    /// Whole-display portals on the Stage can change the display's resolution.
    func setDisplayResolution(_ size: CGSize) async -> CGSize {
        guard let d = displayID, !closed else { return frame.size }
        guard d == Stage.shared.displayID else { return frame.size } // real displays keep their mode
        let target = size.width > 0 && size.height > 0 ? size : Stage.shared.pointSize
        _ = await Stage.shared.setResolution(target)
        await syncFrame(force: true)
        return frame.size
    }

    var isStageDisplay: Bool { displayID != nil && displayID == Stage.shared.displayID }

    func resize(to requested: CGSize) async -> CGSize {
        guard displayID == nil, let ax, !closed else { return frame.size }
        var size = requested
        if onStage, let usable = Stage.shared.usableRect() {
            size = CGSize(width: min(size.width, usable.width), height: min(size.height, usable.height))
            ax.setFrame(CGRect(origin: usable.origin, size: size))
        } else {
            ax.setSize(size)
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await syncFrame()
        return frame.size
    }

    /// Re-read the window frame (apps may clamp or resize themselves) and adapt the capture.
    func syncFrame(force: Bool = false) async {
        if let d = displayID {
            let b = CGDisplayBounds(d)
            guard !b.isEmpty else { return }
            if force || b.size != frame.size {
                frame = b
                if let mode = CGDisplayCopyDisplayMode(d), mode.width > 0 { scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width) }
                let (pw, ph) = pixelSize(b.size)
                await pipeline.update(width: pw, height: ph)
                session?.channel.send(.resized(portal: id, width: b.width, height: b.height))
            } else { frame = b }
            return
        }
        guard let ax, let f = ax.frame else { return }
        let sizeChanged = force || abs(f.width - frame.width) > 0.5 || abs(f.height - frame.height) > 0.5
        frame = f
        if sizeChanged {
            updateButtonCover()
            let (pw, ph) = pixelSize(f.size)
            await pipeline.update(width: pw, height: ph)
            session?.channel.send(.resized(portal: id, width: f.width, height: f.height))
        }
        if let t = ax.title, t != title {
            title = t
            session?.channel.send(.titleChanged(portal: id, title: displayTitle))
            session?.server?.refreshPublished()
        }
    }

    private func startPolling() {
        var tick = 0
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.syncFrame() }
                tick += 1
                if tick % 2 == 0 { self.adaptBitrate() }
            }
        }
    }

    private func adaptBitrate() {
        let enc = pipeline.encoder
        // Resent packets are loss the viewer recovered from without a keyframe; a steady stream of
        // them still means the path can't carry this much.
        let counts = pipeline.packetCounts
        let sent = counts.sent - lastPacketCounts.sent, resent = counts.resent - lastPacketCounts.resent
        lastPacketCounts = counts
        let lossy = resent > max(10, sent / 25)
        if keyframeRequests >= 2 || lossy {
            enc.setBitrate(Int(Double(enc.bitrate) * 0.7))
            Log.info("portal \(id): loss, bitrate → \(enc.bitrate / 1_000_000) Mbps")
            quietTicks = 0
        } else if keyframeRequests == 0, resent <= sent / 200 {
            quietTicks += 1
            if quietTicks >= 4, enc.bitrate < enc.maxBitrate / 2 {
                enc.setBitrate(Int(Double(enc.bitrate) * 1.15))
                quietTicks = 0
            }
        }
        keyframeRequests = 0
    }

    func requestKeyframe() {
        keyframeRequests += 1
        pipeline.requestKeyframe()
    }

    func focus() {
        guard let ax else { return }
        ax.raise()
        session?.server?.focusedPortal = self
    }

    func handleInput(_ e: InputEvent) {
        if displayID != nil {
            InputInjector.inject(e, frame: frame)
            return
        }
        if session?.server?.focusedPortal !== self, [.mouseDown, .keyDown].contains(e.kind) {
            focus()
            usleep(40_000) // let WindowServer re-order before the click lands
        }
        InputInjector.inject(e, frame: frame, target: (pid, windowID))
    }

    func setAudio(_ on: Bool) {
        let pid = self.pid
        Task { await pipeline.setAudio(on, pid: pid) }
    }

    private func restore() {
        if let ax, let of = originalFrame { ax.setFrame(of) }
        WindowJournal.remove(windowID: windowID)
    }

    func close(restore shouldRestore: Bool) {
        guard !closed else { return }
        closed = true
        pollTimer?.invalidate()
        pipeline.onStopped = nil
        pipeline.stop()
        if shouldRestore { restore() }
        Log.info("portal \(id): closed (restore=\(shouldRestore))")
    }
}
