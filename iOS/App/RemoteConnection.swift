import Network
import SwiftUI
import TailgateCore
import TailgateMedia

/// This device's connection to one Mac: what it can share, and the views open on it.
@MainActor
final class RemoteConnection: ObservableObject, Identifiable {
    enum State: Equatable {
        case idle, connecting, connected
        case failed(String)
    }

    let host: String
    nonisolated var id: String { host }
    @Published private(set) var state: State = .idle
    @Published private(set) var hostName: String
    @Published private(set) var windows: [WindowInfo] = []
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var apps: [AppInfo] = []
    @Published private(set) var launching: Set<String> = []
    @Published private(set) var isLoading = false
    @Published private(set) var rtt: Double?
    @Published var alert: String?
    /// A window the Mac just opened for an app launched from here; the browser shows it.
    @Published var launched: RemoteTarget?
    /// The Mac's current pointer, for people using a trackpad or mouse.
    @Published private(set) var cursor: (image: UIImage, hotSpot: CGPoint)?
    var onName: ((String) -> Void)?

    private var channel: MessageChannel?
    private var udp: UDPSocket?
    private var hostAddr: sockaddr_in?
    private var token: UInt32 = 0
    private var keepaliveTimer: Timer?
    private var pingTimer: Timer?
    /// Every view on show, whether or not the Mac has opened it yet.
    private(set) var sessions: [RemoteSession] = []
    /// Views asked for and not yet answered, by the Mac's window ID.
    private var waiting: [UInt32: RemoteSession] = [:]
    private var pendingLaunch: (appID: String, newWindow: Bool)?
    private var paused = false
    private let clipboardOrigin = UUID().uuidString

    // Read from the UDP thread.
    private let routeLock = NSLock()
    nonisolated(unsafe) private var videoRoutes: [UInt32: RemoteSession] = [:]
    nonisolated(unsafe) private var audioRoutes: [UInt32: AudioPlayer] = [:]
    nonisolated(unsafe) private var nackRoute: (udp: UDPSocket, addr: sockaddr_in, token: UInt32)?

    init(host: String, displayName: String) {
        self.host = host
        self.hostName = displayName
    }

    var openWindowIDs: Set<UInt32> { Set(sessions.map(\.target.windowID)) }

    // MARK: Connecting

    func connectIfNeeded() {
        switch state {
        case .idle, .failed: connect()
        default: break
        }
    }

    func connect() {
        teardown()
        paused = false
        state = .connecting
        let ch = MessageChannel.connect(host: host, queue: .main)
        ch.onReady = { [weak self, weak ch] in
            MainActor.assumeIsolated {
                guard let self, let ch else { return }
                // The channel is not encrypted on its own; Tailscale does that. A saved name can also
                // resolve on the local network when Tailscale is off. Never talk to anything else.
                guard Self.isOnTailnet(ch) else {
                    Log.warn("viewer: \(self.host) is not a Tailscale address; not connecting")
                    self.teardown()
                    self.pendingLaunch = nil
                    let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
                    self.state = .failed(Tailnet.isConnected
                        ? "\(self.hostName) isn’t a Tailscale address. Tailgate only connects to Macs on your tailnet."
                        : "Tailscale isn’t connected on this \(device). Turn it on in the Tailscale app, then try again.")
                    return
                }
                ch.send(.hello(name: UIDevice.current.name, version: TailgateConfig.protocolVersion))
            }
        }
        ch.onMessage = { [weak self] m in MainActor.assumeIsolated { self?.handle(m) } }
        ch.onClose = { [weak self] err in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasConnected = self.state == .connected
                self.teardown()
                self.pendingLaunch = nil
                let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
                self.state = .failed(
                    wasConnected ? "The connection to \(self.hostName) was lost."
                    : !Tailnet.isConnected ? "Tailscale isn’t connected on this \(device). Turn it on in the Tailscale app, then try again."
                    : "Couldn’t reach Tailgate on \(self.hostName). Make sure sharing is turned on there.")
                if let err { Log.warn("viewer: \(self.host) closed: \(err)") }
            }
        }
        channel = ch
        ch.start()
        // A name that doesn't resolve, or a Mac that is off, never fails by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak ch] in
            MainActor.assumeIsolated {
                guard let self, let ch, self.channel === ch, self.state == .connecting else { return }
                ch.onClose?(nil)
            }
        }
    }

    private static func isOnTailnet(_ ch: MessageChannel) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TAILGATE_ALLOW_LAN"] == "1" { return true }
        #endif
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
        return Tailscale.isTailscaleIP(ip)
    }

    func disconnect() {
        for s in sessions { s.end("Disconnected") }
        sessions.removeAll()
        teardown()
        pendingLaunch = nil
        state = .idle
    }

    /// The app went to the background: iOS is about to freeze it, so let the Mac stop streaming.
    func pause() {
        guard state == .connected || state == .connecting else { return }
        paused = true
        teardown()
        state = .idle
    }

    /// Back in front: pick up where things were, views included.
    func resume() {
        guard paused || !sessions.isEmpty else { return }
        paused = false
        connectIfNeeded()
    }

    private func teardown() {
        keepaliveTimer?.invalidate(); keepaliveTimer = nil
        pingTimer?.invalidate(); pingTimer = nil
        for s in sessions { s.detach() }
        waiting.removeAll()
        routeLock.lock(); videoRoutes.removeAll(); audioRoutes.removeAll(); nackRoute = nil; routeLock.unlock()
        launching.removeAll()
        channel?.onClose = nil
        channel?.close()
        channel = nil
        udp?.close()
        udp = nil
        rtt = nil
    }

    func send(_ m: ControlMessage) { channel?.send(m) }

    // MARK: Messages

    private func handle(_ m: ControlMessage) {
        switch m {
        case .welcome(let name, let version, let token):
            guard state == .connecting else { return } // a second welcome would set everything up twice
            hostName = name
            onName?(name)
            guard version == TailgateConfig.protocolVersion else {
                Log.warn("viewer: \(host) speaks protocol \(version), this app \(TailgateConfig.protocolVersion)")
                teardown()
                pendingLaunch = nil
                state = .failed("\(name) has a different version of Tailgate. Update Tailgate on both devices.")
                return
            }
            self.token = token
            setUpMedia()
            state = .connected
            refreshWindows()
            for s in sessions { request(s) }
            if let p = pendingLaunch {
                pendingLaunch = nil
                launch(appID: p.appID, newWindow: p.newWindow)
            }
            pingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.ping(t: CFAbsoluteTimeGetCurrent())) }
            }
        case .windowList(let list):
            windows = Demo.windows(keepingThumbnails(list))
            isLoading = false
        case .displayList(let list):
            displays = Demo.isOn ? [] : keepingThumbnails(list)
        case .appList(let list):
            apps = Demo.apps(list)
        case .opened(let portal, let wid, let title, _, let w, let h):
            guard Self.sizeLimit.contains(w), Self.sizeLimit.contains(h), let s = waiting.removeValue(forKey: wid) else {
                // Nobody is waiting for it any more (the view was closed while it opened).
                send(.close(portal: portal))
                return
            }
            routeLock.lock(); videoRoutes[portal] = s; routeLock.unlock()
            s.attach(portal: portal, title: title, size: CGSize(width: w, height: h))
            send(.requestKeyframe(portal: portal))
            send(.focus(portal: portal))
        case .openFailed(let wid, let reason):
            if let s = waiting.removeValue(forKey: wid) {
                sessions.removeAll { $0 === s }
                s.end(reason)
            }
            alert = reason
        case .closed(let portal, let reason):
            if let s = sessions.first(where: { $0.portalID == portal }) {
                forget(s)
                s.end(reason)
            }
        case .resized(let portal, let w, let h):
            guard Self.sizeLimit.contains(w), Self.sizeLimit.contains(h) else { return }
            sessions.first { $0.portalID == portal }?.remoteSize = CGSize(width: w, height: h)
        case .titleChanged(let portal, let title):
            if let s = sessions.first(where: { $0.portalID == portal }), !title.isEmpty { s.title = RemoteSession.tidy(title) }
        case .cursor(let png, let w, let h, let hx, let hy):
            if (1.0...256.0).contains(w), (1.0...256.0).contains(h), png.count <= 1 << 20, let cg = UIImage(data: png)?.cgImage {
                cursor = (UIImage(cgImage: cg, scale: CGFloat(cg.width) / w, orientation: .up), CGPoint(x: hx, y: hy))
            }
        case .clipboard(let item):
            // Only while one of the Mac's windows is open here, as Settings says.
            guard UserDefaults.standard.object(forKey: "clipboardFromMac") as? Bool ?? true, item.origin != clipboardOrigin,
                  !sessions.isEmpty else { return }
            let limit = 10 * 1024 * 1024
            if let t = item.text, !t.isEmpty, t.utf8.count <= limit { UIPasteboard.general.string = t }
            else if let png = item.png, png.count <= limit, let img = UIImage(data: png) { UIPasteboard.general.image = img }
        case .pong(let t):
            let sample = CFAbsoluteTimeGetCurrent() - t
            rtt = rtt.map { $0 * 0.7 + sample * 0.3 } ?? sample
        case .launched(let appID, let window):
            launching.remove(appID)
            launched = RemoteTarget(host: host, window: window)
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

    // MARK: Media

    private func setUpMedia() {
        // The Mac's IPv4 address (it may have been reached by its MagicDNS name).
        var ip: String?
        if case .hostPort(let h, _)? = channel?.connection.currentPath?.remoteEndpoint, case .ipv4(let a) = h {
            ip = "\(a)".components(separatedBy: "%").first
        }
        ip = ip ?? UDPSocket.resolveIPv4(host)
        guard let ip, let addr = UDPSocket.address(ip: ip, port: TailgateConfig.mediaPort) else {
            alert = "Couldn’t find an address for \(host)."
            return
        }
        hostAddr = addr
        do {
            let s = try UDPSocket()
            // Anything on the local network can send to this port; only the Mac's media port is listened to.
            let hostIP = addr.sin_addr.s_addr, hostPort = addr.sin_port
            s.startReceiving { [weak self] p, from in
                guard from.sin_addr.s_addr == hostIP, from.sin_port == hostPort else { return }
                self?.routeMedia(p)
            }
            udp = s
            routeLock.lock(); nackRoute = (s, addr, token); routeLock.unlock()
        } catch {
            alert = "Couldn’t open a connection for video: \(error.localizedDescription)"
            return
        }
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) { [weak self] in
                MainActor.assumeIsolated { self?.sendKeepalive() }
            }
        }
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendKeepalive() }
        }
    }

    /// Ask the Mac to send pieces of a video frame again. Called from a view's media queue.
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

    // MARK: Windows, screens and apps

    func refreshWindows() {
        guard channel != nil else { return }
        isLoading = true
        send(.listWindows(thumbnails: true))
    }

    private var polls = 0

    /// The periodic refresh behind the list. Thumbnails make the answer a megabyte or more, so most
    /// rounds go without them and keep the ones already here (see `keepingThumbnails`).
    func pollWindows() {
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

    /// Largest window or screen size (in points) accepted from a Mac.
    private static let sizeLimit = 1.0...16384.0

    func refreshApps() { send(.listApps) }

    /// Launch an app on the Mac (or open a new window in it); `launched` names the window when it's ready.
    func launch(appID: String, newWindow: Bool) {
        guard state == .connected else {
            pendingLaunch = (appID, newWindow)
            connectIfNeeded()
            return
        }
        guard !launching.contains(appID) else { return }
        launching.insert(appID)
        send(.launch(appID: appID, newWindow: newWindow))
    }

    /// The view of `target`: the one already on show, or a new one that starts opening.
    func session(for target: RemoteTarget) -> RemoteSession {
        if let s = sessions.first(where: { $0.target.windowID == target.windowID }) { return s }
        let s = RemoteSession(target: target, connection: self)
        sessions.append(s)
        if state == .connected { request(s) } else { connectIfNeeded() }
        return s
    }

    private func request(_ s: RemoteSession) {
        waiting[s.target.windowID] = s
        switch s.target.kind {
        case .window:
            // Its own size; "Fit to Screen" resizes it once the view knows how much room it has.
            send(.open(windowID: s.target.number, width: s.target.width.rounded(), height: s.target.height.rounded(), scale: 2))
        case .display:
            send(.openDisplay(displayID: s.target.number))
        }
    }

    /// The person closed a view.
    func close(_ s: RemoteSession) {
        if let portal = s.portalID { send(.close(portal: portal)) }
        forget(s)
        s.end("")
        refreshWindows()
    }

    private func forget(_ s: RemoteSession) {
        sessions.removeAll { $0 === s }
        waiting = waiting.filter { $0.value !== s }
        if let portal = s.portalID {
            routeLock.lock(); videoRoutes[portal] = nil; audioRoutes[portal] = nil; routeLock.unlock()
        }
        objectWillChange.send()
    }

    // MARK: Clipboard

    /// Put this device's clipboard on the Mac and paste it there. Reading the clipboard is what makes iOS
    /// ask for permission, so this only happens when the person chooses Paste.
    func paste(into s: RemoteSession) {
        let pb = UIPasteboard.general
        if let t = pb.string, !t.isEmpty, t.utf8.count < 10 * 1024 * 1024 {
            send(.clipboard(ClipboardItem(origin: clipboardOrigin, text: t, png: nil)))
        } else if let png = pb.image?.pngData(), png.count < 10 * 1024 * 1024 {
            send(.clipboard(ClipboardItem(origin: clipboardOrigin, text: nil, png: png)))
        } else {
            return
        }
        // Give the Mac a moment to take the clipboard before ⌘V lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak s] in
            MainActor.assumeIsolated { s?.sendShortcut(keyCode: 9, flags: KeyMap.command) }
        }
    }

    /// Text that can't be typed key by key (emoji, accented letters): send it through the Mac's clipboard.
    func type(_ text: String, into s: RemoteSession) {
        send(.clipboard(ClipboardItem(origin: clipboardOrigin, text: text, png: nil)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak s] in
            MainActor.assumeIsolated { s?.sendShortcut(keyCode: 9, flags: KeyMap.command) }
        }
    }
}

/// For taking screenshots: `-demoApps Maps,Chess` at launch (debug builds only) lists only those
/// apps' windows and Apple's apps, so nothing private on the Mac ends up in a picture.
enum Demo {
    #if DEBUG
    static let names: Set<String> = Set((UserDefaults.standard.string(forKey: "demoApps") ?? "")
        .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    #else
    static let names: Set<String> = []
    #endif
    static var isOn: Bool { !names.isEmpty }
    static func windows(_ list: [WindowInfo]) -> [WindowInfo] {
        isOn ? list.filter { names.contains($0.app) && !$0.title.isEmpty } : list
    }
    static func apps(_ list: [AppInfo]) -> [AppInfo] {
        isOn ? list.filter { $0.id.hasPrefix("com.apple.") } : list
    }
}
