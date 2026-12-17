import CoreMedia
import Foundation
import ScreenCaptureKit
import TailgateCore

/// Where each viewer session wants media sent (learned from UDP keepalives). Thread-safe.
final class MediaRoutes: @unchecked Sendable {
    static let shared = MediaRoutes()
    private let lock = NSLock()
    private var addrs: [UInt32: sockaddr_in] = [:]
    /// Sessions, each with the addresses its keepalives may come from (nil: anywhere, for testing).
    private var known: [UInt32: Set<in_addr_t>?] = [:]
    private var socket: UDPSocket?
    /// Set on the main thread, read on the encoder's threads.
    var udp: UDPSocket? {
        get { lock.lock(); defer { lock.unlock() }; return socket }
        set { lock.lock(); socket = newValue; lock.unlock() }
    }

    private struct Weak { weak var pipeline: MediaPipeline? }
    private var pipelines: [UInt64: Weak] = [:]

    /// - Parameter sources: the IPv4 addresses of the device that was let in over TCP. Media for the
    ///   session only ever goes to one of them, so guessing its token gets nobody else the stream.
    func register(_ token: UInt32, sources: Set<String>?) {
        let addrs = sources.map { Set($0.compactMap { ip -> in_addr_t? in
            var a = in_addr()
            return inet_pton(AF_INET, ip, &a) == 1 ? a.s_addr : nil
        }) }
        lock.lock(); known[token] = .some(addrs); lock.unlock()
    }

    func add(_ p: MediaPipeline) { lock.lock(); pipelines[UInt64(p.token) << 32 | UInt64(p.portal)] = Weak(pipeline: p); lock.unlock() }
    func remove(_ p: MediaPipeline) { lock.lock(); pipelines[UInt64(p.token) << 32 | UInt64(p.portal)] = nil; lock.unlock() }

    /// A viewer is missing part of a frame. Honoured only from the address its media goes to.
    func nack(_ n: Nack, from addr: sockaddr_in) {
        lock.lock()
        let route = addrs[n.token]
        let pipeline = pipelines[UInt64(n.token) << 32 | UInt64(n.portal)]?.pipeline
        lock.unlock()
        guard let route, route.sin_addr.s_addr == addr.sin_addr.s_addr, route.sin_port == addr.sin_port else { return }
        pipeline?.retransmit(seq: n.seq, indices: n.indices)
    }
    func unregister(_ token: UInt32) { lock.lock(); known[token] = nil; addrs[token] = nil; lock.unlock() }

    func keepalive(token: UInt32, from addr: sockaddr_in) {
        lock.lock(); defer { lock.unlock() }
        guard let sources = known[token], sources?.contains(addr.sin_addr.s_addr) ?? true else { return }
        if addrs[token] == nil { Log.info("media: viewer route is \(UDPSocket.describe(addr)):\(UInt16(bigEndian: addr.sin_port))") }
        addrs[token] = addr
    }

    func address(for token: UInt32) -> sockaddr_in? { lock.lock(); defer { lock.unlock() }; return addrs[token] }
}

/// Capture → encode → packetize → UDP for one portal. Runs off the main thread.
final class MediaPipeline: @unchecked Sendable {
    let portal: UInt32
    let token: UInt32
    let capture = WindowCapture()
    let encoder = VideoEncoder()
    private let audioPacketizer = AudioPacketizer()
    private var seq: UInt32 = 0
    private var audioSeq: UInt32 = 0
    private let lock = NSLock()
    private var lastPB: CVPixelBuffer?
    private(set) var framesSent = 0
    private(set) var framesDropped = 0
    private(set) var bytesSent = 0
    /// The last moments of video as sent, to resend from when a viewer reports a gap.
    private var recent: [(seq: UInt32, packets: [Data], bytes: Int)] = []
    private var recentBytes = 0
    private var packetsSentCount = 0
    private var packetsResentCount = 0
    /// Datagrams sent and resent so far (resends are a sign of loss on the way to the viewer).
    var packetCounts: (sent: Int, resent: Int) { lock.lock(); defer { lock.unlock() }; return (packetsSentCount, packetsResentCount) }

    var onStopped: ((Error?) -> Void)?

    init(portal: UInt32, token: UInt32) {
        self.portal = portal
        self.token = token
        capture.onFrame = { [weak self] pb, pts in self?.handleFrame(pb, pts) }
        capture.onAudio = { [weak self] sb in self?.handleAudio(sb) }
        capture.onStop = { [weak self] err in self?.onStopped?(err) }
        encoder.onEncoded = { [weak self] data, isKey in self?.sendVideo(data, isKey: isKey) }
        MediaRoutes.shared.add(self)
    }

    func start(window: SCWindow, width: Int, height: Int) async throws {
        try await capture.start(window: window, width: width, height: height)
    }

    func start(display: SCDisplay, width: Int, height: Int) async throws {
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        // The viewer draws its own (zero-latency) pointer in the host's cursor shape.
        try await capture.start(filter: filter, width: width, height: height, showsCursor: false)
        Log.info("capture: started display \(display.displayID) at \(width)x\(height)")
    }

    func update(width: Int, height: Int) async {
        await capture.update(width: width, height: height)
    }

    func stop() {
        MediaRoutes.shared.remove(self)
        capture.stop()
        capture.queue.async { [encoder] in encoder.invalidate() }
        lock.lock(); lastPB = nil; recent = []; recentBytes = 0; lock.unlock()
    }

    func requestKeyframe() {
        encoder.requestKeyframe()
        // Static windows produce no new frames; re-encode the last one so the viewer recovers.
        capture.queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.encoder.wantsKeyframe else { return }
            self.lock.lock(); let pb = self.lastPB; self.lock.unlock()
            if let pb { self.encoder.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock())) }
        }
    }

    func setAudio(_ on: Bool, pid: pid_t) async {
        if on { await capture.startAudio(pid: pid) } else { capture.stopAudio() }
    }

    private func handleFrame(_ pb: CVPixelBuffer, _ pts: CMTime) {
        lock.lock(); lastPB = pb; lock.unlock()
        // Never queue frames behind a busy encoder: skip instead (keeps latency flat).
        if encoder.inFlight > 1 && !encoder.wantsKeyframe {
            framesDropped += 1
            return
        }
        encoder.encode(pb, pts: pts)
    }

    private func sendVideo(_ data: Data, isKey: Bool) {
        guard let udp = MediaRoutes.shared.udp, let addr = MediaRoutes.shared.address(for: token) else { return }
        seq &+= 1
        let packets = packetize(type: .video, flags: isKey ? MediaFlags.keyframe : 0, portal: portal, seq: seq, payload: data)
        lock.lock()
        recent.append((seq, packets, data.count))
        recentBytes += data.count
        packetsSentCount += packets.count
        // About a second and a half of frames, or 24 MB: far longer than a viewer waits for a resend.
        while recent.count > 1, recent.count > 90 || recentBytes > 24_000_000 { recentBytes -= recent.removeFirst().bytes }
        lock.unlock()
        udp.sendBurst(packets, to: addr)
        framesSent += 1
        bytesSent += data.count
    }

    /// Send fragments of a recent frame again (none listed = all of it). Called on the UDP thread.
    func retransmit(seq: UInt32, indices: [UInt16]) {
        guard let udp = MediaRoutes.shared.udp, let addr = MediaRoutes.shared.address(for: token) else { return }
        lock.lock()
        let frame = recent.first { $0.seq == seq }?.packets
        var again: [Data] = []
        if let frame {
            again = indices.isEmpty ? frame : indices.compactMap { Int($0) < frame.count ? frame[Int($0)] : nil }
            packetsResentCount += again.count
        }
        lock.unlock()
        // Too old to resend: the viewer will give up on it and ask for a keyframe.
        if !again.isEmpty { udp.sendBurst(again, to: addr) }
    }

    private func handleAudio(_ sb: CMSampleBuffer) {
        guard let udp = MediaRoutes.shared.udp, let addr = MediaRoutes.shared.address(for: token) else { return }
        audioPacketizer.process(sb) { chunk in
            audioSeq &+= 1
            for p in packetize(type: .audio, flags: 0, portal: portal, seq: audioSeq, payload: chunk) {
                udp.send(p, to: addr)
            }
        }
    }
}
