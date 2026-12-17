import Network
import SwiftUI
import TailgateCore

/// A Mac the user added, by its Tailscale name or address.
struct SavedMac: Codable, Identifiable, Hashable {
    /// What was typed: a MagicDNS name ("mac-mini") or a 100.x address.
    var host: String
    /// The Mac's own name, learned the first time it answers.
    var name: String
    var id: String { host }
}

/// Something on a Mac to view: one window, or a whole screen.
struct RemoteTarget: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case window, display }
    var host: String
    var kind: Kind
    /// CGWindowID or CGDirectDisplayID on the Mac.
    var number: UInt32
    var title: String
    var app: String
    var width: Double
    var height: Double

    var id: String { "\(host)/\(kind.rawValue)/\(number)" }
    /// The ID the Mac reports the view under (screens carry a tag so they never collide with windows).
    var windowID: UInt32 { kind == .display ? number | DisplayInfo.portalTag : number }

    init(host: String, window w: WindowInfo) {
        self.host = host; kind = .window; number = w.id
        title = w.title.isEmpty ? w.app : w.title; app = w.app; width = w.width; height = w.height
    }

    init(host: String, display d: DisplayInfo) {
        self.host = host; kind = .display; number = d.id
        title = d.name; app = ""; width = d.width; height = d.height
    }
}

/// The Macs this device knows, and its connections to them.
///
/// iOS gives other apps no way to ask Tailscale who is on the tailnet, so Macs are added by name.
@MainActor
final class MacStore: ObservableObject {
    static let shared = MacStore()

    @Published private(set) var macs: [SavedMac] = []
    @Published var selection: String? {
        didSet { UserDefaults.standard.set(selection, forKey: "selectedMac") }
    }
    @Published var isAddingMac = false

    private var connections: [String: RemoteConnection] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: "macs"),
           let list = try? JSONDecoder().decode([SavedMac].self, from: data) {
            macs = list
        }
        #if DEBUG
        // Testing hook: TAILGATE_HOST=name adds a Mac at launch.
        if let host = ProcessInfo.processInfo.environment["TAILGATE_HOST"], !host.isEmpty,
           !macs.contains(where: { $0.host == host }) {
            macs.append(SavedMac(host: host, name: host))
        }
        #endif
        let saved = UserDefaults.standard.string(forKey: "selectedMac")
        selection = macs.contains { $0.host == saved } ? saved : macs.first?.host

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.connections.values.forEach { $0.pause() } }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.connections.values.forEach { $0.resume() } }
        }
    }

    var selectedMac: SavedMac? { macs.first { $0.host == selection } }

    func connection(for host: String) -> RemoteConnection {
        if let c = connections[host] { return c }
        let c = RemoteConnection(host: host, displayName: macs.first { $0.host == host }?.name ?? host)
        c.onName = { [weak self] name in self?.rename(host, to: name) }
        connections[host] = c
        return c
    }

    func add(_ host: String) {
        let h = Self.normalized(host)
        guard !h.isEmpty else { return }
        if !macs.contains(where: { $0.host.caseInsensitiveCompare(h) == .orderedSame }) {
            macs.append(SavedMac(host: h, name: h))
            save()
        }
        selection = macs.first { $0.host.caseInsensitiveCompare(h) == .orderedSame }?.host
    }

    func remove(_ host: String) {
        connections[host]?.disconnect()
        connections[host] = nil
        macs.removeAll { $0.host == host }
        save()
        if selection == host { selection = macs.first?.host }
    }

    private func rename(_ host: String, to name: String) {
        guard let i = macs.firstIndex(where: { $0.host == host }), macs[i].name != name else { return }
        macs[i].name = name
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(macs) { UserDefaults.standard.set(data, forKey: "macs") }
    }

    /// "Mac-Mini.tail1234.ts.net. " → "mac-mini.tail1234.ts.net"
    static func normalized(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// Whether Tailgate answers on `host`. Gives up after three seconds.
    nonisolated static func isSharing(_ host: String) async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: .init(host), port: .init(rawValue: TailgateConfig.controlPort)!, using: .tcp)
            let lock = NSLock()
            nonisolated(unsafe) var done = false
            @Sendable func finish(_ ok: Bool) {
                lock.lock(); let first = !done; done = true; lock.unlock()
                guard first else { return }
                conn.cancel()
                cont.resume(returning: ok)
            }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: finish(true)
                case .failed: finish(false)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(false) }
        }
    }
}

/// Whether this device has a Tailscale address right now (the VPN is on).
enum Tailnet {
    static var isConnected: Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  p.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            if Tailscale.isTailscaleIP(String(cString: host)) { return true }
        }
        return false
    }
}
