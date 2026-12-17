import Foundation

public struct TailscalePeer: Identifiable, Hashable, Sendable {
    public var id: String { ip }
    public var name: String
    public var dnsName: String
    public var ip: String
    /// Every tailnet address of the device (IPv4 and IPv6); `ip` is the IPv4 one.
    public var ips: [String]
    public var os: String
    public var online: Bool
    public var isSelf: Bool
    public var userID: Int64
}

public struct TailscaleStatus: Sendable {
    public var me: TailscalePeer
    public var peers: [TailscalePeer]
}

/// Talks to the local Tailscale CLI (App Store / standalone app or Homebrew).
public enum Tailscale {
    public static let cliPath: String? = {
        let candidates = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Socket of the open-source `tailscaled` (used when there is no CLI, e.g. a bare daemon install).
    public static let localAPISocket: String? = {
        ["/var/run/tailscaled.socket", "/var/run/tailscale/tailscaled.sock"].first { FileManager.default.fileExists(atPath: $0) }
    }()

    public static var isAvailable: Bool { cliPath != nil || localAPISocket != nil }

    /// GET a LocalAPI path over tailscaled's unix socket.
    public static func localAPI(_ path: String, timeout: Int = 5) -> Data? {
        guard let sock = localAPISocket else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sock.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in pathBytes.enumerated() { buf[i] = b }
            buf[pathBytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else { return nil }
        let req = "GET \(path) HTTP/1.0\r\nHost: local-tailscaled.sock\r\nTailscale-Cap: 95\r\n\r\n"
        _ = req.withCString { write(fd, $0, strlen($0)) }
        var resp = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            resp.append(buf, count: n)
        }
        guard let sep = resp.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: resp[..<sep.lowerBound], as: UTF8.self)
        guard head.hasPrefix("HTTP/1.") && head.split(separator: " ").dropFirst().first == "200" else {
            Log.warn("tailscale localapi \(path): \(head.split(separator: "\r\n").first ?? "")")
            return nil
        }
        return resp[sep.upperBound...]
    }

    /// Run the CLI with a timeout. Returns stdout on exit status 0.
    public static func run(_ args: [String], timeout: TimeInterval = 5) -> Data? {
        #if os(macOS)
        guard let cliPath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cliPath)
        p.arguments = args
        // Tailscale.app's binary is both the GUI and the CLI and guesses from the environment. Launched
        // from the Dock or Finder there are no shell variables, so it would try to start a second GUI.
        p.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { _, new in new }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { Log.warn("tailscale \(args.first ?? "") failed to start: \(error)"); return nil }
        let deadline = DispatchTime.now() + timeout
        let group = DispatchGroup()
        group.enter()
        var data = Data()
        DispatchQueue.global().async {
            data = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: deadline) == .timedOut {
            p.terminate()
            return nil
        }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
        #else
        // iOS has no Tailscale CLI or LocalAPI for other apps; Macs are added by name there.
        return nil
        #endif
    }

    private static func peer(from d: [String: Any], isSelf: Bool) -> TailscalePeer? {
        let ips = d["TailscaleIPs"] as? [String] ?? []
        guard let ip = ips.first(where: { $0.contains(".") }) ?? ips.first else { return nil }
        var dns = (d["DNSName"] as? String) ?? ""
        if dns.hasSuffix(".") { dns.removeLast() }
        return TailscalePeer(
            name: (d["HostName"] as? String) ?? ip,
            dnsName: dns,
            ip: ip,
            ips: ips,
            os: (d["OS"] as? String) ?? "",
            online: isSelf ? true : ((d["Online"] as? Bool) ?? false),
            isSelf: isSelf,
            userID: (d["UserID"] as? NSNumber)?.int64Value ?? 0
        )
    }

    public static func status() -> TailscaleStatus? {
        guard let data = run(["status", "--json"]) ?? localAPI("/localapi/v0/status"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selfDict = json["Self"] as? [String: Any],
              let me = peer(from: selfDict, isSelf: true) else { return nil }
        let peerDicts = (json["Peer"] as? [String: Any])?.values.compactMap { $0 as? [String: Any] } ?? []
        let peers = peerDicts.compactMap { peer(from: $0, isSelf: false) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return TailscaleStatus(me: me, peers: peers)
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var whoisCache: [String: (uid: Int64?, at: Date)] = [:]
    nonisolated(unsafe) private static var statusCache: (status: TailscaleStatus, at: Date)?

    /// `status()`, reusing an answer up to `maxAge` seconds old. For callers that may be asked often
    /// by someone else (each fresh answer runs the Tailscale CLI).
    public static func status(maxAge: TimeInterval) -> TailscaleStatus? {
        cacheLock.lock()
        if let c = statusCache, Date().timeIntervalSince(c.at) < maxAge { cacheLock.unlock(); return c.status }
        cacheLock.unlock()
        guard let s = status() else { return nil }
        cacheLock.lock(); statusCache = (s, Date()); cacheLock.unlock()
        return s
    }

    /// The Tailscale user who owns the device at `ip`, via `tailscale whois`. Nil if it can't be told,
    /// or if the device is tagged: a tagged device belongs to the tailnet, not to the person who set it
    /// up, whatever user it still names.
    public static func ownerUserID(ofIP ip: String) -> Int64? {
        cacheLock.lock()
        // A "no" is remembered for a short while too, so a refused device can't make this run the CLI in a loop.
        if let c = whoisCache[ip], Date().timeIntervalSince(c.at) < (c.uid == nil ? 30 : 300) { cacheLock.unlock(); return c.uid }
        cacheLock.unlock()
        var uid: Int64?
        let addr = ip.contains(":") ? "[\(ip)]:1" : "\(ip):1"
        if let data = run(["whois", "--json", ip]) ?? localAPI("/localapi/v0/whois?addr=\(addr)"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profile = json["UserProfile"] as? [String: Any],
           let id = (profile["ID"] as? NSNumber)?.int64Value, id != 0,
           ((json["Node"] as? [String: Any])?["Tags"] as? [Any] ?? []).isEmpty {
            uid = id
        }
        cacheLock.lock()
        if whoisCache.count > 512 { whoisCache.removeAll() }
        whoisCache[ip] = (uid, Date())
        cacheLock.unlock()
        return uid
    }

    /// 100.64.0.0/10 (CGNAT) or fd7a:115c:a1e0::/48.
    public static func isTailscaleIP(_ ip: String) -> Bool {
        if ip.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    public static func isLoopback(_ ip: String) -> Bool { ip.hasPrefix("127.") || ip == "::1" }
}
