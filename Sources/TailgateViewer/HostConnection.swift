import AppKit
import Network
import TailgateCore
import TailgateMedia

/// A viewer's connection to one host Mac.
@MainActor
public final class HostConnection: ObservableObject, Identifiable {
    public enum State: Equatable {
        case idle, connecting, connected
        case failed(String)
    }

    public let host: String
    public nonisolated var id: String { host }
    @Published public private(set) var state: State = .idle
    @Published public private(set) var hostName: String
    @Published public private(set) var windows: [WindowInfo] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var rtt: Double?
    @Published public var alert: String?
    @Published public private(set) var openWindowIDs: Set<UInt32> = []
    public var autoOpenWindowID: UInt32?
    public var autoOpenSpace = false
    /// What we asked to open, so a new portal knows its app (name, bundle ID, icon) for its Dock tile.
    private var requested: [UInt32: WindowInfo] = [:]
    /// Window and display IDs this Mac asked the host to open. A host can't open a window here on its
    /// own: an `opened` for anything else is refused.
    private var pendingOpens: Set<UInt32> = []
    /// Largest window or display size (in points) accepted from a host.
    private static let sizeLimit = 1.0...16384.0
    /// A launch asked for before the connection was ready (e.g. from a Dock tile).
    private var pendingLaunch: (appID: String, newWindow: Bool)?
    private var iconWaiters: [String: [(Data?) -> Void]] = [:]
    private var closeChecks: Set<UInt32> = []
    private var spotlightRequestedAt: Date?
    private var spaceRequestedAt: Date?

    /// Fetch a 512 px icon for an app on the host (nil after 1.5 s or if unavailable).
    func fetchLargeIcon(appID: String, _ done: @escaping (Data?) -> Void) {
        let first = iconWaiters[appID] == nil
        iconWaiters[appID, default: []].append(done)
        guard first else { return }
        send(.iconRequest(appID: appID))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated { self?.deliverIcon(appID: appID, png: nil) }
        }
    }

    private func deliverIcon(appID: String, png: Data?) {
        guard let waiters = iconWaiters.removeValue(forKey: appID) else { return }
        for w in waiters { w(png) }
    }
    private(set) var remoteCursor: NSCursor?
    @Published public private(set) var apps: [AppInfo] = []
    @Published public private(set) var displays: [DisplayInfo] = []
    @Published public private(set) var launching: Set<String> = []

    private var channel: MessageChannel?
    private var udp: UDPSocket?
    private var hostAddr: sockaddr_in?
    private var token: UInt32 = 0
    private var keepaliveTimer: Timer?
    private var pingTimer: Timer?
    private var portals: [UInt32: PortalWindowController] = [:]
    private let clipboard = ClipboardSync()

    // Media routing table read from the UDP thread.
    private let routeLock = NSLock()
    nonisolated(unsafe) private var videoRoutes: [UInt32: PortalWindowController] = [:]
    nonisolated(unsafe) private var audioRoutes: [UInt32: AudioPlayer] = [:]
    /// Where retransmission requests go; set with the media socket, read from the media queues.
    nonisolated(unsafe) private var nackRoute: (udp: UDPSocket, addr: sockaddr_in, token: UInt32)?

    public init(host: String, displayName: String) {
        self.host = host
        self.hostName = displayName
    }

    public func connectIfNeeded() {
        switch state {
        case .idle, .failed: connect()
        default: break
        }
    }

    public func connect() {
        teardown()
        state = .connecting
        let ch = MessageChannel.connect(host: host, queue: .main)
        ch.onReady = { [weak self, weak ch] in
            MainActor.assumeIsolated {
                guard let self, let ch else { return }
                // The channel is not encrypted on its own; Tailscale does that. Never talk to anything else.
                guard Self.isTrusted(ch) else {
                    Log.warn("viewer: \(self.host) is not a Tailscale address; not connecting")
                    self.teardown()
                    self.pendingLaunch = nil
                    self.state = .failed("\(self.hostName) isn’t a Tailscale address. Tailgate only connects to Macs on your tailnet.")
                    return
                }
                ch.send(.hello(name: Host.current().localizedName ?? "Mac", version: TailgateConfig.protocolVersion))
            }
        }
        ch.onMessage = { [weak self] m in MainActor.assumeIsolated { self?.handle(m) } }
        ch.onClose = { [weak self] err in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasConnected = self.state == .connected
                self.teardown()
                // Don't launch it out of the blue at some later reconnect.
                self.pendingLaunch = nil
                self.state = .failed(wasConnected ? "Connection to \(self.hostName) was lost."
                                                  : "Couldn't reach Tailgate on \(self.hostName). Make sure sharing is turned on there.")
                if let err { Log.warn("viewer: \(self.host) closed: \(err)") }
            }
        }
        channel = ch
        ch.start()
    }

    /// Whether the channel's other end is on the tailnet (or this Mac). `TAILGATE_ALLOW_LAN=1` lifts
    /// the check, as it does on the host, for testing without Tailscale.
    private static func isTrusted(_ ch: MessageChannel) -> Bool {
        if ProcessInfo.processInfo.environment["TAILGATE_ALLOW_LAN"] == "1" { return true }
        var ip: String?
        if case .hostPort(let h, _)? = ch.connection.currentPath?.remoteEndpoint {
            switch h {
            case .ipv4(let a): ip = "\(a)"
            case .ipv6(let a): ip = "\(a)"
            default: break
            }
        }
        guard var ip = (ip ?? ch.remoteIP)?.components(separatedBy: "%").first else { return false }
        // If the connection doesn't say where it ended up, see where the name leads.
        if !ip.contains(":"), ip.contains(where: \.isLetter) { ip = UDPSocket.resolveIPv4(ip) ?? ip }
        return Tailscale.isTailscaleIP(ip) || Tailscale.isLoopback(ip)
    }

    public func disconnect() {
        teardown()
        pendingLaunch = nil
        state = .idle
    }

    private func teardown() {
        keepaliveTimer?.invalidate(); keepaliveTimer = nil
        pingTimer?.invalidate(); pingTimer = nil
        for p in portals.values { p.remoteClosed(reason: "Disconnected") }
        portals.removeAll()
        routeLock.lock(); videoRoutes.removeAll(); audioRoutes.removeAll(); nackRoute = nil; routeLock.unlock()
        openWindowIDs.removeAll()
        pendingOpens.removeAll()
        requested.removeAll()
        // No answer is coming for a launch that was in flight; left in, that app could never be launched again.
        launching.removeAll()
        channel?.onClose = nil
        channel?.close()
        channel = nil
        udp?.close()
        udp = nil
        clipboard.stop()
        rtt = nil
    }

    func send(_ m: ControlMessage) { channel?.send(m) }

    // MARK: Messages

    private func handle(_ m: ControlMessage) {
        switch m {
        case .welcome(let name, let version, let token):
            guard state == .connecting else { return } // a second welcome would set everything up twice
            hostName = name
            guard version == TailgateConfig.protocolVersion else {
                Log.warn("viewer: \(host) speaks protocol \(version), this Mac \(TailgateConfig.protocolVersion)")
                teardown()
                pendingLaunch = nil
                state = .failed("\(name) has a different version of Tailgate. Update Tailgate on both Macs.")
                return
            }
            self.token = token
            setUpMedia()
            state = .connected
            refreshWindows()
            if let p = pendingLaunch {
                pendingLaunch = nil
                launch(appID: p.appID, newWindow: p.newWindow)
            }
            pingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.ping(t: CFAbsoluteTimeGetCurrent())) }
            }
        case .windowList(let list):
            windows = keepingThumbnails(list)
            isLoading = false
            for wid in closeChecks where list.first(where: { $0.id == wid })?.onScreen != true {
                portals.values.first { $0.windowID == wid }?.window?.close()
            }
            closeChecks.removeAll()
            if let wid = autoOpenWindowID, let w = list.first(where: { $0.id == wid }) {
                autoOpenWindowID = nil
                open(w)
            }
        case .opened(let portal, let wid, let title, _, let w, let h):
            guard pendingOpens.remove(wid) != nil, portals[portal] == nil,
                  Self.sizeLimit.contains(w), Self.sizeLimit.contains(h) else {
                Log.warn("viewer: \(host) opened window \(wid) unasked, or with a bad size; closing it")
                send(.close(portal: portal))
                return
            }
            openPortal(portal: portal, windowID: wid, title: title, size: CGSize(width: w, height: h))
        case .openFailed(let wid, let reason):
            pendingOpens.remove(wid)
            alert = reason
        case .closed(let portal, let reason):
            portals[portal]?.remoteClosed(reason: reason)
        case .cursor(let png, let w, let h, let hx, let hy):
            if (1.0...256.0).contains(w), (1.0...256.0).contains(h), png.count <= 1 << 20, let img = NSImage(data: png) {
                img.size = NSSize(width: w, height: h)
                let c = NSCursor(image: img, hotSpot: NSPoint(x: hx, y: hy))
                remoteCursor = c
                for p in portals.values { p.setCursor(c) }
            }
        case .resized(let portal, let w, let h):
            guard Self.sizeLimit.contains(w), Self.sizeLimit.contains(h) else { return }
            portals[portal]?.remoteResized(to: CGSize(width: w, height: h))
        case .titleChanged(let portal, let title):
            portals[portal]?.setTitle(title)
        case .titleButtons(let portal, let x, let y, let w, let h):
            portals[portal]?.setTitleButtons(CGRect(x: x, y: y, width: w, height: h))
        case .clipboard(let item):
            // Turning clipboard sync off on this Mac also stops it accepting the host's clipboard.
            // And it is only shared while one of the host's windows is open here.
            if ClipboardSync.isEnabledByUser, !portals.isEmpty { clipboard.apply(item) }
        case .pong(let t):
            let sample = CFAbsoluteTimeGetCurrent() - t
            rtt = rtt.map { $0 * 0.7 + sample * 0.3 } ?? sample
        case .icon(let appID, let png):
            deliverIcon(appID: appID, png: png)
        case .displayList(let list):
            displays = keepingThumbnails(list)
            if autoOpenSpace, let d = list.first(where: \.isMain) ?? list.first {
                autoOpenSpace = false
                open(display: d, asSpace: true)
            }
        case .appList(let list):
            apps = list
        case .launched(let appID, let window):
            launching.remove(appID)
            open(window)
            refreshWindows()
        case .launchFailed(let appID, let reason):
            launching.remove(appID)
            alert = reason
        case .error(let s):
            alert = s
        default:
            break
        }
    }

    private func setUpMedia() {
        // Resolve the host's IPv4 (we may have connected by MagicDNS name).
        var ip: String?
        if case .hostPort(let h, _)? = channel?.connection.currentPath?.remoteEndpoint, case .ipv4(let a) = h {
            ip = "\(a)".components(separatedBy: "%").first
        }
        ip = ip ?? UDPSocket.resolveIPv4(host)
        guard let ip, let addr = UDPSocket.address(ip: ip, port: TailgateConfig.mediaPort) else {
            alert = "Couldn't resolve \(host) to an IPv4 address."
            return
        }
        hostAddr = addr
        do {
            let s = try UDPSocket()
            // Anything on the local network can send to this port; only the host's media port is listened to.
            let hostIP = addr.sin_addr.s_addr, hostPort = addr.sin_port
            s.startReceiving { [weak self] p, from in
                guard from.sin_addr.s_addr == hostIP, from.sin_port == hostPort else { return }
                self?.routeMedia(p)
            }
            udp = s
            routeLock.lock(); nackRoute = (s, addr, token); routeLock.unlock()
        } catch {
            alert = "Couldn't open a media socket: \(error.localizedDescription)"
            return
        }
        for i in 0..<3 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) { [weak self] in self?.sendKeepalive() } }
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendKeepalive() }
        }
        Log.info("viewer: media socket :\(udp?.localPort ?? 0) → \(ip):\(TailgateConfig.mediaPort)")
    }

    /// Ask the host to send fragments of a video frame again. Called from a portal's media queue.
    nonisolated func sendNack(portal: UInt32, seq: UInt32, indices: [UInt16]) {
        routeLock.lock(); let r = nackRoute; routeLock.unlock()
        guard let r else { return }
        r.udp.send(Nack(token: r.token, portal: portal, seq: seq, indices: indices).datagram, to: r.addr)
    }

    private func sendKeepalive() {
        guard let udp, let hostAddr else { return }
        var d = Data(count: MediaHeader.size)
        d.withUnsafeMutableBytes {
            MediaHeader(type: .keepalive, flags: 0, portal: token, seq: 0, fragIdx: 0, fragCount: 1).write(to: $0.baseAddress!)
        }
        udp.send(d, to: hostAddr)
    }

    private nonisolated func routeMedia(_ p: UnsafeRawBufferPointer) {
        guard let h = MediaHeader(p) else { return }
        let payload = UnsafeRawBufferPointer(rebasing: p[MediaHeader.size...])
        routeLock.lock()
        let video = videoRoutes[h.portal]
        let audio = audioRoutes[h.portal]
        routeLock.unlock()
        if h.type == MediaType.video.rawValue {
            video?.receiveVideo(h, Data(payload))
        } else if h.type == MediaType.audio.rawValue {
            audio?.push(payload)
        }
    }

    func setAudioRouting(portal: UInt32, player: AudioPlayer?) {
        routeLock.lock(); audioRoutes[portal] = player; routeLock.unlock()
    }

    // MARK: Windows

    public func refreshWindows() {
        guard state == .connected || channel != nil else { return }
        isLoading = true
        send(.listWindows(thumbnails: true))
    }

    private var polls = 0

    /// The periodic refresh behind the list. Thumbnails make the answer a megabyte or more, so most
    /// rounds go without them and keep the ones already here (see `keepingThumbnails`).
    public func pollWindows() {
        guard state == .connected, !isLoading else { return }
        polls += 1
        if polls % 5 == 0 { refreshWindows() } else { send(.listWindows(thumbnails: false)) }
    }

    /// Fill in thumbnails a list came without from the previous one. If a window is new and has none,
    /// ask once for a list with them.
    private func keepingThumbnails(_ list: [WindowInfo]) -> [WindowInfo] {
        let old = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var fetch = false
        let out = list.map { w -> WindowInfo in
            guard w.thumbnail == nil else { return w }
            var w = w
            w.thumbnail = old[w.id]?.thumbnail
            if old[w.id] == nil, w.onScreen { fetch = true }
            return w
        }
        if fetch { refreshWindows() }
        return out
    }

    private func keepingThumbnails(_ list: [DisplayInfo]) -> [DisplayInfo] {
        list.map { d in
            guard d.thumbnail == nil else { return d }
            var d = d
            d.thumbnail = displays.first { $0.id == d.id }?.thumbnail
            return d
        }
    }

    public func refreshApps() {
        send(.listApps)
    }

    /// Launch an app on the host (or open a new window in it); the window opens here when ready.
    public func launch(appID: String, newWindow: Bool) {
        guard state == .connected else {
            pendingLaunch = (appID, newWindow)
            connectIfNeeded()
            return
        }
        guard !launching.contains(appID) else { return }
        launching.insert(appID)
        send(.launch(appID: appID, newWindow: newWindow))
    }

    /// ⌘Space from a single window: show the host's screen, then open Spotlight there, so it's visible.
    func openSpotlight() {
        guard let d = displays.first(where: \.isMain) ?? displays.first else {
            alert = "Couldn’t find a display on \(hostName) to show Spotlight on."
            return
        }
        if let c = portals.values.first(where: { $0.windowID == d.id | DisplayInfo.portalTag }) {
            open(display: d)
            sendSpotlightShortcut(portal: c.portalID)
        } else {
            spotlightRequestedAt = Date()
            open(display: d)
        }
    }

    private func sendSpotlightShortcut(portal: UInt32) {
        for kind in [InputEvent.Kind.keyDown, .keyUp] {
            var e = InputEvent(kind: kind, portal: portal)
            e.keyCode = 49 // space
            e.flags = CGEventFlags.maskCommand.rawValue
            send(.input(e))
        }
    }

    /// After ⌘W/⌘Q: some apps only hide a closed window, which doesn't end its stream. Close our view if it's gone.
    func checkStillOpen(_ windowID: UInt32) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.openWindowIDs.contains(windowID) else { return }
                self.closeChecks.insert(windowID)
                self.refreshWindows()
            }
        }
    }

    /// Toggle Space mode for the display view that has focus. False if none of this host's has.
    func toggleSpaceForKeyDisplay() -> Bool {
        guard let c = portals.values.first(where: { $0.isDisplay && $0.window?.isKeyWindow == true }) else { return false }
        c.window?.toggleFullScreen(nil)
        return true
    }

    /// - Parameter asSpace: show the display full screen, as a Space you can swipe to and from.
    public func open(display d: DisplayInfo, asSpace: Bool = false) {
        let tag = d.id | DisplayInfo.portalTag
        if let existing = portals.values.first(where: { $0.windowID == tag }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            if asSpace { existing.enterSpace() }
            return
        }
        if asSpace { spaceRequestedAt = Date() }
        pendingOpens.insert(tag)
        send(.openDisplay(displayID: d.id))
    }

    public func open(_ w: WindowInfo) {
        requested[w.id] = w
        if let existing = portals.values.first(where: { $0.windowID == w.id }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let size = CGSize(width: min(w.width, screen.width * 0.92), height: min(w.height, screen.height * 0.9 - 28))
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        pendingOpens.insert(w.id)
        send(.open(windowID: w.id, width: size.width.rounded(), height: size.height.rounded(), scale: scale))
    }

    private func openPortal(portal: UInt32, windowID: UInt32, title: String, size: CGSize) {
        let isDisplay = windowID & DisplayInfo.portalTag != 0
        var size = size
        if isDisplay, let vis = NSScreen.main?.visibleFrame.size {
            // Fit the whole display into ~85% of this screen, keeping its aspect ratio.
            let k = min(1, min(vis.width * 0.85 / size.width, (vis.height * 0.85 - 28) / size.height))
            size = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        }
        let c = PortalWindowController(portalID: portal, windowID: windowID, title: title, hostName: hostName,
                                       size: size, connection: self, isDisplay: isDisplay)
        portals[portal] = c
        if let rc = remoteCursor { c.setCursor(rc) }
        if !isDisplay, let info = requested.removeValue(forKey: windowID) ?? windows.first(where: { $0.id == windowID }) {
            DockTiles.shared.portalOpened(portal, info: info, connection: self)
        }
        routeLock.lock(); videoRoutes[portal] = c; routeLock.unlock()
        openWindowIDs.insert(windowID)
        send(.requestKeyframe(portal: portal))
        c.show()
        NSApp.activate()
        if isDisplay, let asked = spaceRequestedAt {
            spaceRequestedAt = nil
            if Date().timeIntervalSince(asked) < 10 { c.enterSpace() }
        }
        if isDisplay, let asked = spotlightRequestedAt {
            spotlightRequestedAt = nil
            if Date().timeIntervalSince(asked) < 5 {
                // Let a match-window resolution change settle first; it would dismiss Spotlight.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    MainActor.assumeIsolated { self?.sendSpotlightShortcut(portal: portal) }
                }
            }
        }
        if ClipboardSync.isEnabledByUser {
            clipboard.onLocalChange = { [weak self] item in
                // The setting can be turned off while windows are open.
                MainActor.assumeIsolated { if ClipboardSync.isEnabledByUser { self?.send(.clipboard(item)) } }
            }
            clipboard.start()
        }
    }

    func controller(for portal: UInt32) -> PortalWindowController? { portals[portal] }

    func portalClosed(_ portal: UInt32) {
        DockTiles.shared.portalClosed(portal)
        if let c = portals.removeValue(forKey: portal) { openWindowIDs.remove(c.windowID) }
        routeLock.lock(); videoRoutes[portal] = nil; audioRoutes[portal] = nil; routeLock.unlock()
        if portals.isEmpty { clipboard.stop() }
    }
}
