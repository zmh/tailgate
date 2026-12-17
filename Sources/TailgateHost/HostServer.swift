import AppKit
import Network
import TailgateCore

/// Listens on the tailnet and serves windows to authorized viewers.
@MainActor
public final class HostServer: ObservableObject {
    public static let shared = HostServer()

    @Published public private(set) var isRunning = false
    @Published public private(set) var viewers: [String] = []
    @Published public private(set) var sharedWindows: [String] = []
    @Published public private(set) var lastError: String?

    private var listener: NWListener?
    private var udp: UDPSocket?
    private var sessions: [ObjectIdentifier: HostSession] = [:]
    private var portalCounter: UInt32 = 0
    /// Checks of who is connecting run one at a time here: each may run the Tailscale CLI, and a
    /// device that isn't allowed in must not be able to start any number of them at once.
    private static let authQueue = DispatchQueue(label: "tailgate.authorize", qos: .userInitiated)
    private var refusalLogged: [String: Date] = [:]
    let clipboard = ClipboardSync()
    private let cursorMonitor = CursorMonitor()
    weak var focusedPortal: HostPortal?

    public var clipboardEnabled: Bool {
        get { ClipboardSync.isEnabledByUser }
        set { UserDefaults.standard.set(newValue, forKey: "clipboardSync"); updateClipboard() }
    }

    public func start() {
        guard !isRunning else { return }
        lastError = nil
        do {
            let udp = try UDPSocket(port: TailgateConfig.mediaPort)
            udp.startReceiving { p, from in
                guard let h = MediaHeader(p) else { return }
                let ip = UDPSocket.describe(from)
                guard Tailscale.isTailscaleIP(ip) || Tailscale.isLoopback(ip) || HostServer.allowLAN else { return }
                if h.type == MediaType.keepalive.rawValue {
                    MediaRoutes.shared.keepalive(token: h.portal, from: from)
                } else if let n = Nack(p) {
                    MediaRoutes.shared.nack(n, from: from)
                }
            }
            self.udp = udp
            MediaRoutes.shared.udp = udp

            let l = try NWListener(using: MessageChannel.tcpParameters(), on: NWEndpoint.Port(rawValue: TailgateConfig.controlPort)!)
            l.newConnectionHandler = { [weak self] conn in MainActor.assumeIsolated { self?.accept(conn) } }
            l.stateUpdateHandler = { [weak self] st in
                MainActor.assumeIsolated {
                    if case .failed(let e) = st {
                        Log.error("host: listener failed: \(e)")
                        self?.lastError = "Couldn't listen on port \(TailgateConfig.controlPort): \(e.localizedDescription)"
                        self?.stop()
                    }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            lastError = "Couldn't start hosting: \(error.localizedDescription)"
            Log.error("host: start failed: \(error)")
            stop()
            return
        }
        // Only once the ports are ours: if another copy of Tailgate is already hosting here, the
        // windows in the journal are the ones it is sharing right now.
        WindowJournal.restoreLeftovers()
        clipboard.onLocalChange = { [weak self] item in
            MainActor.assumeIsolated {
                for s in self?.sessions.values ?? [:].values where !s.portals.isEmpty { s.channel.send(.clipboard(item)) }
            }
        }
        isRunning = true
        updateClipboard()
        if Self.allowLAN {
            Log.warn("host: TAILGATE_ALLOW_LAN=1: anyone who can reach this Mac can connect, with no check at all. For testing only.")
        } else if Self.allowAnyTailnetUser {
            Log.warn("host: TAILGATE_ALLOW_ANY_TAILNET_USER=1: every device on the tailnet can connect, not just this user's.")
        }
        Log.info("host: listening on :\(TailgateConfig.controlPort) (control) and :\(TailgateConfig.mediaPort) (media)")
    }

    public func stop() {
        for s in sessions.values {
            s.closeAll(restore: true)
            s.channel.close()
        }
        sessions.removeAll()
        listener?.cancel(); listener = nil
        udp?.close(); udp = nil
        MediaRoutes.shared.udp = nil
        clipboard.stop()
        Stage.shared.releaseNow()
        isRunning = false
        refreshPublished()
    }

    /// Put every shared window back where it came from (menu item + quit).
    public func restoreAllWindows() {
        for s in sessions.values {
            for p in s.portals.values { s.portalEnded(p, reason: "Restored on host") }
        }
        WindowJournal.restoreLeftovers()
        Stage.shared.releaseSoon(after: 2)
    }

    nonisolated static var allowLAN: Bool { ProcessInfo.processInfo.environment["TAILGATE_ALLOW_LAN"] == "1" }
    nonisolated static var allowAnyTailnetUser: Bool { ProcessInfo.processInfo.environment["TAILGATE_ALLOW_ANY_TAILNET_USER"] == "1" }

    /// Log a refusal, but not every one: the port can be reached by anything on the network.
    private func logRefusal(_ ip: String, _ why: String) {
        let now = Date()
        if let last = refusalLogged[ip], now.timeIntervalSince(last) < 60 { return }
        if refusalLogged.count > 256 { refusalLogged.removeAll() }
        refusalLogged[ip] = now
        Log.warn("host: refused \(ip) (\(why))")
    }

    private func accept(_ conn: NWConnection) {
        let channel = MessageChannel(connection: conn, queue: .main)
        guard let ip = channel.remoteIP else { Log.warn("host: connection without IP endpoint \(conn.endpoint)"); conn.cancel(); return }
        let port = channel.remotePort
        guard Tailscale.isTailscaleIP(ip) || Tailscale.isLoopback(ip) || Self.allowLAN else {
            logRefusal(ip, "not on the tailnet")
            conn.cancel()
            return
        }
        Self.authQueue.async {
            let peer = Self.authorize(ip, port: port)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let peer else {
                        self.logRefusal(ip, "not owned by this Tailscale user")
                        conn.cancel()
                        return
                    }
                    // Sharing may have been turned off while the check ran.
                    guard self.isRunning else {
                        Log.info("host: dropped \(ip) (no longer sharing)")
                        conn.cancel()
                        return
                    }
                    Log.info("host: authorized \(ip)")
                    let s = HostSession(channel: channel, peerIP: ip, mediaSources: peer.mediaSources, server: self)
                    self.sessions[ObjectIdentifier(s)] = s
                    s.start()
                }
            }
        }
    }

    /// Only Macs owned by the same Tailscale user may connect; from this Mac itself, only this user.
    /// - Parameter port: the port the connection comes from, to find who is behind a local one.
    /// - Returns: nil if refused.
    nonisolated static func authorize(_ ip: String, port: UInt16?) -> AuthorizedPeer? {
        if allowLAN { return AuthorizedPeer(mediaSources: nil) }
        // A connection from this Mac says nothing about who made it: any account logged in here can
        // reach the port. Let in only one made by a process of the user who is sharing.
        func fromThisUser() -> Bool {
            guard let port, LocalPeer.isCurrentUser(ip: ip, port: port, serverPort: TailgateConfig.controlPort) else {
                Log.warn("host: \(ip) is this Mac, but the connection isn't from this user")
                return false
            }
            return true
        }
        let status = Tailscale.status(maxAge: 10)
        // This Mac is reached at loopback and at each of its own tailnet addresses, IPv4 and IPv6.
        let own = status?.me.ips ?? []
        if Tailscale.isLoopback(ip) || own.contains(ip) {
            return fromThisUser() ? AuthorizedPeer(mediaSources: Set(own + ["127.0.0.1"])) : nil
        }
        guard let status else { return nil }
        // The control connection may come over the device's IPv6 address; media is IPv4.
        // (A device that joined the tailnet a moment ago isn't in a remembered answer: ask again.)
        let device = status.peers.first { $0.ips.contains(ip) } ?? Tailscale.status(maxAge: 0)?.peers.first { $0.ips.contains(ip) }
        let peer = AuthorizedPeer(mediaSources: Set(device?.ips ?? [ip]))
        if allowAnyTailnetUser { return peer }
        guard status.me.userID != 0, let owner = Tailscale.ownerUserID(ofIP: ip), owner == status.me.userID else { return nil }
        return peer
    }

    /// A viewer that may connect.
    struct AuthorizedPeer: Sendable {
        /// The device's addresses, which its media keepalives must come from. Nil: any (`TAILGATE_ALLOW_LAN`).
        let mediaSources: Set<String>?
    }

    func sessionEnded(_ s: HostSession) {
        sessions[ObjectIdentifier(s)] = nil
        portalsChanged()
    }

    func nextPortalID() -> UInt32 { portalCounter &+= 1; return portalCounter }

    func existingPortal(windowID: UInt32) -> (HostPortal, HostSession)? {
        for s in sessions.values {
            if let p = s.portals.values.first(where: { $0.windowID == windowID }) { return (p, s) }
        }
        return nil
    }

    func portalsChanged() {
        let count = sessions.values.reduce(0) { $0 + $1.portals.count }
        if count == 0 {
            Stage.shared.releaseSoon(after: sessions.isEmpty ? 5 : 60)
        } else {
            // A view of the Stage display opens without going through `Stage.ensure()`, so a release
            // scheduled when the last window closed would otherwise still remove the display under it.
            Stage.shared.cancelRelease()
        }
        updateClipboard()
        refreshPublished()
    }

    private func updateClipboard() {
        let any = sessions.values.contains { !$0.portals.isEmpty }
        if isRunning && any {
            cursorMonitor.onChange = { [weak self] msg in
                for s in self?.sessions.values ?? [:].values where !s.portals.isEmpty { s.channel.send(msg) }
            }
            cursorMonitor.resend()
            cursorMonitor.start()
        } else {
            cursorMonitor.stop()
        }
        if isRunning && clipboardEnabled && any { clipboard.start() } else { clipboard.stop() }
    }

    func refreshPublished() {
        viewers = sessions.values.map(\.peerName).sorted()
        sharedWindows = sessions.values.flatMap { $0.portals.values.map(\.displayTitle) }.sorted()
    }
}
