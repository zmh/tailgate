import AppKit
import Network
import TailgateCore

/// Tailnet Macs and their connections.
@MainActor
public final class ViewerModel: ObservableObject {
    public static let shared = ViewerModel()

    @Published public private(set) var peers: [TailscalePeer] = []
    @Published public private(set) var reachable: Set<String> = []
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var tailscaleMissing = !Tailscale.isAvailable
    @Published public var selection: String?
    /// The "Connect to a Mac" sheet is showing.
    @Published public var isAddingHost = false
    @Published public var manualHosts: [String] = UserDefaults.standard.stringArray(forKey: "manualHosts") ?? [] {
        didSet { UserDefaults.standard.set(manualHosts, forKey: "manualHosts") }
    }

    private var connections: [String: HostConnection] = [:]
    private var refreshTimer: Timer?

    public init() {}

    public func start() {
        guard refreshTimer == nil else { return }
        // Testing hook: TAILGATE_AUTOOPEN=host:windowID opens a window at launch; host:space opens
        // the main display as a Space.
        if let spec = ProcessInfo.processInfo.environment["TAILGATE_AUTOOPEN"], let colon = spec.lastIndex(of: ":") {
            let what = spec[spec.index(after: colon)...]
            let c = connection(for: String(spec[..<colon]))
            if what == "space" { c.autoOpenSpace = true } else { c.autoOpenWindowID = UInt32(what) }
            if what == "space" || c.autoOpenWindowID != nil { c.connect() }
        }
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            // Asking Tailscale and probing every Mac is only worth it while someone is looking.
            MainActor.assumeIsolated { if NSApp.isActive { self?.refresh() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    public var showsSelf: Bool { UserDefaults.standard.bool(forKey: "showThisMac") }

    public func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        let includeSelf = showsSelf
        Task.detached {
            let status = Tailscale.status()
            // Only this user's own Macs are offered (a tailnet can hold other people's devices, and a
            // host only accepts its own user anyway). TAILGATE_ALLOW_ANY_TAILNET_USER=1 lists them all.
            let anyUser = ProcessInfo.processInfo.environment["TAILGATE_ALLOW_ANY_TAILNET_USER"] == "1"
            let macs = status?.peers.filter { $0.os == "macOS" && (anyUser || $0.userID == status?.me.userID) } ?? []
            let list = (includeSelf ? [status?.me].compactMap { $0 } : []) + macs
            let candidates = list.filter { $0.online && !$0.isSelf }.map(\.ip)
            var reachable = await Self.probe(candidates)
            // macOS Tailscale can't hairpin to its own address; reach this Mac via loopback.
            if let me = list.first(where: \.isSelf), await !Self.probe(["127.0.0.1"]).isEmpty { reachable.insert(me.ip) }
            let probed = reachable
            await MainActor.run {
                self.tailscaleMissing = status == nil
                self.peers = list
                self.reachable = probed
                self.isRefreshing = false
                if self.selection == nil {
                    self.selection = list.first(where: { probed.contains($0.ip) && !$0.isSelf })?.ip
                }
            }
        }
    }

    /// TCP-probe the control port to see which Macs run Tailgate.
    public nonisolated static func probe(_ ips: [String]) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            for ip in ips {
                group.addTask {
                    await withCheckedContinuation { cont in
                        let conn = NWConnection(host: .init(ip), port: .init(rawValue: TailgateConfig.controlPort)!, using: .tcp)
                        let once = OnceFlag()
                        @Sendable func finish(_ r: String?) {
                            guard once.claim() else { return }
                            conn.cancel()
                            cont.resume(returning: r)
                        }
                        conn.stateUpdateHandler = { st in
                            switch st {
                            case .ready: finish(ip)
                            case .failed, .waiting: finish(nil)
                            default: break
                            }
                        }
                        conn.start(queue: .global())
                        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { finish(nil) }
                    }
                }
            }
            var out = Set<String>()
            for await r in group { if let r { out.insert(r) } }
            return out
        }
    }

    public func connection(for host: String) -> HostConnection {
        if let c = connections[host] { return c }
        let peer = peers.first { $0.ip == host }
        let c = HostConnection(host: peer?.isSelf == true ? "127.0.0.1" : host, displayName: peer?.name ?? host)
        connections[host] = c
        return c
    }

    /// View menu: put the focused display view into (or out of) its own Space; with none focused,
    /// open the selected Mac's main display as a Space.
    public func showDesktopAsSpace() {
        for c in connections.values where c.toggleSpaceForKeyDisplay() { return }
        guard let host = selection else { return }
        let c = connection(for: host)
        if let d = c.displays.first(where: \.isMain) ?? c.displays.first { c.open(display: d, asSpace: true) }
    }

    public func addManualHost(_ host: String) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return }
        if !manualHosts.contains(h) { manualHosts.append(h) }
        selection = h
    }

    public func removeManualHost(_ host: String) {
        manualHosts.removeAll { $0 == host }
        connections[host]?.disconnect()
        connections[host] = nil
        if selection == host { selection = nil }
    }
}

/// Thread-safe "first caller wins" flag.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
