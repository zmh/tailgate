import Foundation
import Darwin

public enum MediaType: UInt8 {
    case video = 1
    case audio = 2
    case keepalive = 3
    case nack = 4
}

public struct MediaFlags {
    public static let keyframe: UInt8 = 1 << 0
}

/// 16-byte datagram header. Little-endian.
/// magic(2) type(1) flags(1) portal(4) seq(4) fragIdx(2) fragCount(2)
public struct MediaHeader: Sendable {
    public static let size = 16
    public static let magic: UInt16 = 0x5048 // "PH"
    /// Payload per datagram. Tailscale MTU is 1280; leave room for IP/UDP headers.
    public static let maxPayload = 1180

    public var type: UInt8
    public var flags: UInt8
    public var portal: UInt32
    public var seq: UInt32
    public var fragIdx: UInt16
    public var fragCount: UInt16

    public init(type: MediaType, flags: UInt8, portal: UInt32, seq: UInt32, fragIdx: UInt16, fragCount: UInt16) {
        self.type = type.rawValue; self.flags = flags; self.portal = portal
        self.seq = seq; self.fragIdx = fragIdx; self.fragCount = fragCount
    }

    public init?(_ p: UnsafeRawBufferPointer) {
        guard p.count >= MediaHeader.size,
              p.loadUnaligned(fromByteOffset: 0, as: UInt16.self).littleEndian == MediaHeader.magic else { return nil }
        type = p[2]
        flags = p[3]
        portal = p.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        seq = p.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
        fragIdx = p.loadUnaligned(fromByteOffset: 12, as: UInt16.self).littleEndian
        fragCount = p.loadUnaligned(fromByteOffset: 14, as: UInt16.self).littleEndian
    }

    public func write(to p: UnsafeMutableRawPointer) {
        p.storeBytes(of: MediaHeader.magic.littleEndian, toByteOffset: 0, as: UInt16.self)
        p.storeBytes(of: type, toByteOffset: 2, as: UInt8.self)
        p.storeBytes(of: flags, toByteOffset: 3, as: UInt8.self)
        p.storeBytes(of: portal.littleEndian, toByteOffset: 4, as: UInt32.self)
        p.storeBytes(of: seq.littleEndian, toByteOffset: 8, as: UInt32.self)
        p.storeBytes(of: fragIdx.littleEndian, toByteOffset: 12, as: UInt16.self)
        p.storeBytes(of: fragCount.littleEndian, toByteOffset: 14, as: UInt16.self)
    }
}

/// Split a media payload into datagrams.
public func packetize(type: MediaType, flags: UInt8, portal: UInt32, seq: UInt32, payload: Data) -> [Data] {
    let maxP = MediaHeader.maxPayload
    let count = max(1, (payload.count + maxP - 1) / maxP)
    precondition(count < Int(UInt16.max))
    var out: [Data] = []
    out.reserveCapacity(count)
    payload.withUnsafeBytes { src in
        for i in 0..<count {
            let start = i * maxP
            let len = min(maxP, payload.count - start)
            var d = Data(count: MediaHeader.size + len)
            d.withUnsafeMutableBytes { dst in
                MediaHeader(type: type, flags: flags, portal: portal, seq: seq,
                            fragIdx: UInt16(i), fragCount: UInt16(count)).write(to: dst.baseAddress!)
                if len > 0 {
                    memcpy(dst.baseAddress! + MediaHeader.size, src.baseAddress! + start, len)
                }
            }
            out.append(d)
        }
    }
    return out
}

/// A viewer's request for fragments of a video frame that didn't arrive.
/// Datagram: header (type nack, portal = session token, seq = the frame, fragCount = how many indices)
/// then the portal id (u32) and the missing fragment indices (u16 each). No indices = the whole frame.
public struct Nack: Sendable {
    /// Fits in one datagram.
    public static let maxIndices = 512
    public var token: UInt32
    public var portal: UInt32
    public var seq: UInt32
    public var indices: [UInt16]

    public init(token: UInt32, portal: UInt32, seq: UInt32, indices: [UInt16]) {
        self.token = token; self.portal = portal; self.seq = seq; self.indices = indices
    }

    public init?(_ p: UnsafeRawBufferPointer) {
        guard let h = MediaHeader(p), h.type == MediaType.nack.rawValue else { return nil }
        let n = Int(h.fragCount)
        guard n <= Nack.maxIndices, p.count >= MediaHeader.size + 4 + n * 2 else { return nil }
        token = h.portal
        seq = h.seq
        portal = p.loadUnaligned(fromByteOffset: MediaHeader.size, as: UInt32.self).littleEndian
        indices = (0..<n).map { p.loadUnaligned(fromByteOffset: MediaHeader.size + 4 + $0 * 2, as: UInt16.self).littleEndian }
    }

    public var datagram: Data {
        let list = indices.prefix(Nack.maxIndices)
        var d = Data(count: MediaHeader.size + 4 + list.count * 2)
        d.withUnsafeMutableBytes { p in
            MediaHeader(type: .nack, flags: 0, portal: token, seq: seq, fragIdx: 0, fragCount: UInt16(list.count)).write(to: p.baseAddress!)
            p.storeBytes(of: portal.littleEndian, toByteOffset: MediaHeader.size, as: UInt32.self)
            for (i, idx) in list.enumerated() {
                p.storeBytes(of: idx.littleEndian, toByteOffset: MediaHeader.size + 4 + i * 2, as: UInt16.self)
            }
        }
        return d
    }
}

/// Viewer-side frame reassembly. Frames are handed on in order; when fragments go missing it asks the
/// host for just those (`onNack`) and holds the frames behind them for a moment. Only if that doesn't
/// fill the gap in time does it give up and ask for a keyframe. Not thread-safe; use from one queue.
public final class FrameReassembler {
    private struct Partial {
        /// Empty until the first fragment arrives: a frame known only from the gap it left.
        var frags: [Data?] = []
        var received = 0
        var flags: UInt8 = 0
        var highestIdx = -1
        var lastFragmentAt: CFAbsoluteTime
        var lossSince: CFAbsoluteTime = 0
        var lastNackAt: CFAbsoluteTime = 0
        var nacks = 0
        var isComplete: Bool { !frags.isEmpty && received == frags.count }
        var isKey: Bool { flags & MediaFlags.keyframe != 0 }
    }

    private var pending: [UInt32: Partial] = [:]
    /// Every frame up to and including this one has been handed on or given up on.
    private var done: UInt32?
    private var newest: UInt32?

    /// How long to wait after a frame's last fragment before deciding its tail was lost.
    private let tailWait = 0.03
    /// Time between repeated requests for the same frame, and how long to keep trying.
    private let nackInterval = 0.04
    private let giveUpAfter = 0.25
    private let dropRate = (Double(ProcessInfo.processInfo.environment["TAILGATE_TEST_DROP"] ?? "") ?? 0) / 100

    public private(set) var needKeyframe = true
    /// Frames that could not be recovered (each costs a keyframe).
    public private(set) var lostFrames = 0
    /// Frames completed by a retransmission.
    public private(set) var recoveredFrames = 0

    /// Called with a complete frame payload + flags.
    public var onFrame: ((Data, UInt8) -> Void)?
    /// Called when the stream is broken and a keyframe is needed.
    public var onNeedKeyframe: (() -> Void)?
    /// Called with a frame and the fragments of it to ask for again (none = all of it).
    /// Without it, any loss goes straight to a keyframe.
    public var onNack: ((UInt32, [UInt16]) -> Void)?

    public init() {}

    /// The stream broke (e.g. the decoder failed): drop what is pending and wait for a keyframe.
    public func reset() {
        pending.removeAll()
        done = newest
        markLoss()
    }

    /// A different stream follows, numbered from the start again: forget where the last one got to.
    public func restart() {
        pending.removeAll()
        done = nil
        newest = nil
        markLoss()
    }

    /// Most fragments one frame may have (about 19 MB). The count comes off the network, and space is
    /// set aside for that many.
    private static let maxFragments = 16384

    private func markLoss() {
        needKeyframe = true
        onNeedKeyframe?()
    }

    private func isAfter(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) > 0 }

    public func add(_ h: MediaHeader, payload: UnsafeRawBufferPointer) {
        if dropRate > 0, Double.random(in: 0..<1) < dropRate { return }
        if let done, !isAfter(h.seq, done) { return } // duplicate / stale
        let now = CFAbsoluteTimeGetCurrent()
        let count = Int(h.fragCount), idx = Int(h.fragIdx)
        guard count > 0, count <= Self.maxFragments, idx < count else { return }

        // Taken out of the dictionary while it changes, so the fragment list isn't copied per packet.
        var p = pending.removeValue(forKey: h.seq) ?? Partial(lastFragmentAt: now)
        if p.frags.isEmpty {
            p.frags = Array(repeating: nil, count: count)
            p.flags = h.flags
        }
        guard p.frags.count == count, p.frags[idx] == nil else { pending[h.seq] = p; return }
        p.frags[idx] = Data(payload)
        p.received += 1
        p.highestIdx = max(p.highestIdx, idx)
        p.lastFragmentAt = now
        pending[h.seq] = p

        if newest == nil || isAfter(h.seq, newest!) {
            // Frames between the last one seen and this one never showed up at all.
            // (A keyframe needs none of them: once complete it replaces everything before it.)
            if h.flags & MediaFlags.keyframe == 0, !needKeyframe || awaitedKeyframe != nil, let from = newest ?? done {
                let gap = Int(h.seq &- from) - 1
                if gap > 120 { newest = h.seq; giveUp(); return }
                var s = from &+ 1
                while s != h.seq {
                    if pending[s] == nil, done.map({ isAfter(s, $0) }) ?? true { pending[s] = Partial(lastFragmentAt: now) }
                    s &+= 1
                }
            }
            newest = h.seq
        }
        if pending.count > 240 { giveUp(); return }
        drain()
        check(now)
    }

    /// Hand on every frame that is ready, in order.
    private func drain() {
        // A complete keyframe makes everything before it unnecessary.
        if let key = pending.filter({ $0.value.isComplete && $0.value.isKey }).keys.max(by: { isAfter($1, $0) }),
           needKeyframe || done.map({ key != $0 &+ 1 }) ?? true {
            let skipped = pending.keys.filter { isAfter(key, $0) }
            if !needKeyframe, !skipped.isEmpty { lostFrames += 1 }
            for s in skipped { pending[s] = nil }
            deliver(key)
        }
        if needKeyframe {
            // A keyframe is on its way in (perhaps waiting for a resend): what follows it will be
            // wanted right after it, what came before it never will be.
            if let key = awaitedKeyframe {
                for s in pending.keys where isAfter(key, s) { pending[s] = nil }
                return
            }
            // Nothing but a keyframe can be shown; finished frames of any other kind are of no use.
            let useless = pending.filter { $0.value.isComplete }.keys
            guard !useless.isEmpty else { return }
            for s in useless {
                pending[s] = nil
                if done.map({ isAfter(s, $0) }) ?? true { done = s }
            }
            for s in pending.keys where !isAfter(s, done!) { pending[s] = nil }
            onNeedKeyframe?()
            return
        }
        while let d = done, pending[d &+ 1]?.isComplete == true { deliver(d &+ 1) }
    }

    /// While a keyframe is needed: the earliest one that has started to arrive.
    private var awaitedKeyframe: UInt32? {
        guard needKeyframe else { return nil }
        return pending.filter { $0.value.isKey }.keys.min(by: { isAfter($1, $0) })
    }

    private func deliver(_ seq: UInt32) {
        guard let p = pending.removeValue(forKey: seq) else { return }
        done = seq
        if p.isKey { needKeyframe = false }
        if p.nacks > 0 { recoveredFrames += 1 }
        var total = 0
        for f in p.frags { total += f?.count ?? 0 }
        var out = Data(capacity: total)
        for f in p.frags { if let f { out.append(f) } }
        onFrame?(out, p.flags)
    }

    /// Find fragments that must have been lost, and ask for them again.
    private func check(_ now: CFAbsoluteTime) {
        let awaited = awaitedKeyframe
        // The next frame in line may be one nothing has been heard of.
        if !needKeyframe, let d = done, let n = newest, isAfter(n, d &+ 1), pending[d &+ 1] == nil {
            pending[d &+ 1] = Partial(lastFragmentAt: now)
        }
        for seq in pending.keys.sorted(by: { isAfter($1, $0) }) {
            guard var p = pending[seq], !p.isComplete else { continue }
            if needKeyframe {
                // Worth completing: a keyframe that has started to arrive, and what follows it.
                // Anything else that is stuck just goes.
                guard let awaited, !isAfter(awaited, seq) else {
                    if now - p.lastFragmentAt > giveUpAfter { pending[seq] = nil }
                    continue
                }
            }
            // Packets leave the host in order, so anything missing before a later arrival is lost;
            // a missing tail shows only as silence.
            let laterFrame = newest.map { isAfter($0, seq) } ?? false
            let silent = now - p.lastFragmentAt > tailWait
            var missing: [UInt16] = []
            if !p.frags.isEmpty {
                let upTo = (laterFrame || silent) ? p.frags.count : p.highestIdx
                for i in 0..<upTo where p.frags[i] == nil { missing.append(UInt16(i)) }
                if missing.isEmpty { continue }
            } else if !laterFrame {
                continue
            }
            if p.lossSince == 0 { p.lossSince = now }
            guard let onNack, now - p.lossSince < giveUpAfter else { giveUp(); return }
            if now - p.lastNackAt >= nackInterval {
                p.lastNackAt = now
                p.nacks += 1
                // Too many to list: ask for the whole frame.
                onNack(seq, missing.count > Nack.maxIndices ? [] : missing)
            }
            pending[seq] = p
        }
    }

    /// The gap wasn't filled in time: start again from a keyframe.
    private func giveUp() {
        lostFrames += 1
        pending.removeAll()
        done = newest
        markLoss()
    }

    /// Call every few milliseconds; notices frames whose last fragments stopped arriving.
    public func tick() {
        check(CFAbsoluteTimeGetCurrent())
    }
}

/// Minimal blocking IPv4 UDP socket with large buffers and a receive thread.
public final class UDPSocket: @unchecked Sendable {
    public let fd: Int32
    public private(set) var localPort: UInt16 = 0
    private var thread: Thread?
    private var running = false
    private let closeLock = NSLock()
    private var isClosed = false

    public init(port: UInt16 = 0) throws {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var buf: Int32 = 8 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        var tos: Int32 = 0xB8 // DSCP EF
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else {
            let e = errno
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: e) ?? .EADDRINUSE)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        localPort = UInt16(bigEndian: bound.sin_port)
    }

    deinit { close() }

    /// Safe to call more than once (and again from `deinit`): the descriptor is closed only the first time,
    /// so a number the system has already handed to another socket or file is never closed by mistake.
    public func close() {
        closeLock.lock()
        let already = isClosed
        isClosed = true
        closeLock.unlock()
        guard !already else { return }
        running = false
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    public static func address(ip: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    public static func describe(_ addr: sockaddr_in) -> String {
        var a = addr.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    /// Resolve a hostname (or IP literal) to an IPv4 string.
    public static func resolveIPv4(_ host: String) -> String? {
        if address(ip: host, port: 0) != nil { return host }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        guard let sa = first.pointee.ai_addr else { return nil }
        let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        return describe(sin)
    }

    @discardableResult
    public func send(_ data: Data, to addr: sockaddr_in) -> Bool {
        var a = addr
        return data.withUnsafeBytes { p -> Bool in
            for attempt in 0..<20 {
                let n = withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, p.baseAddress, p.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if n >= 0 { return true }
                if errno == ENOBUFS || errno == EAGAIN {
                    usleep(useconds_t(100 + attempt * 50))
                    continue
                }
                return false
            }
            return false
        }
    }

    /// Send a burst of datagrams with light pacing so large keyframes don't overflow the tunnel.
    public func sendBurst(_ packets: [Data], to addr: sockaddr_in) {
        for (i, p) in packets.enumerated() {
            send(p, to: addr)
            if i > 0 && i % 48 == 0 { usleep(150) }
        }
    }

    public func startReceiving(_ handler: @escaping (UnsafeRawBufferPointer, sockaddr_in) -> Void) {
        guard !running else { return }
        running = true
        let fd = self.fd
        let t = Thread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            while self?.running == true {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBytes { b in
                    withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(fd, b.baseAddress, b.count, 0, $0, &len)
                        }
                    }
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                buf.withUnsafeBytes { handler(UnsafeRawBufferPointer(rebasing: $0[0..<n]), from) }
            }
        }
        t.name = "tailgate.udp"
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
    }
}
