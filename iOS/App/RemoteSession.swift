import AVFoundation
import SwiftUI
import TailgateCore
import TailgateMedia

/// One remote window or screen on show: its video, sound and input.
@MainActor
final class RemoteSession: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case opening
        case live
        /// The connection dropped; the view comes back by itself when it returns.
        case reconnecting
        case ended(String)
    }

    let target: RemoteTarget
    nonisolated var id: String { target.id }
    @Published private(set) var phase: Phase = .opening
    @Published var title: String
    /// Size of the picture in pixels; its shape is what the view is laid out to.
    @Published private(set) var videoSize: CGSize
    @Published private(set) var audioOn = false
    @Published private(set) var stats = ""
    /// The window's size on the Mac, in points, as the Mac last reported it.
    var remoteSize: CGSize

    let sink = VideoSink()
    private(set) var portalID: UInt32?
    private(set) weak var connection: RemoteConnection?
    /// Only touched on `mediaQueue`.
    private nonisolated(unsafe) let reassembler = FrameReassembler()
    private let mediaQueue = DispatchQueue(label: "tailgate.session.media", qos: .userInteractive)
    private var ticker: DispatchSourceTimer?
    private lazy var audio = AudioPlayer()
    private var statsTimer: Timer?
    private var lastFrames = 0, lastBytes = 0
    private var lastKeyframeRequest = Date.distantPast
    private var lastFit = CGSize.zero
    private var fitWork: DispatchWorkItem?

    init(target: RemoteTarget, connection: RemoteConnection) {
        self.target = target
        self.connection = connection
        title = target.title
        remoteSize = CGSize(width: target.width, height: target.height)
        videoSize = CGSize(width: max(target.width, 16), height: max(target.height, 10))

        sink.onSizeChange = { [weak self] size in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.videoSize = size } }
        }
        sink.onNeedKeyframe = { [weak self] in self?.needKeyframe() }
        reassembler.onFrame = { [sink] data, _ in sink.handle(data) }
        reassembler.onNeedKeyframe = { [weak self] in self?.needKeyframe() }
        let t = DispatchSource.makeTimerSource(queue: mediaQueue)
        t.schedule(deadline: .now() + 0.01, repeating: 0.01)
        t.setEventHandler { [weak self] in self?.reassembler.tick() }
        t.resume()
        ticker = t
    }

    deinit { ticker?.cancel() }

    var hostName: String { connection?.hostName ?? target.host }
    var isDisplay: Bool { target.kind == .display }

    // MARK: Lifecycle (driven by the connection)

    /// The Mac names a window "App — Title"; when both are the same, once is enough.
    static func tidy(_ title: String) -> String {
        let parts = title.components(separatedBy: " — ")
        return parts.count == 2 && parts[0] == parts[1] ? parts[0] : title
    }

    func attach(portal: UInt32, title: String, size: CGSize) {
        portalID = portal
        if !title.isEmpty { self.title = Self.tidy(title) }
        remoteSize = size
        lastFit = .zero
        mediaQueue.async { [weak self, weak connection] in
            // A new view of the window is a new stream on the Mac, numbered from the start again.
            self?.reassembler.restart()
            self?.reassembler.onNack = { seq, indices in connection?.sendNack(portal: portal, seq: seq, indices: indices) }
        }
        phase = .live
        if audioOn {
            connection?.setAudioRouting(portal: portal, player: audio)
            connection?.send(.setAudio(portal: portal, enabled: true))
        } else if UserDefaults.standard.bool(forKey: "soundOnOpen") {
            setAudio(true)
        }
    }

    /// The connection went away under the view.
    func detach() {
        portalID = nil
        if phase == .live || phase == .opening { phase = .reconnecting }
    }

    func end(_ reason: String) {
        portalID = nil
        statsTimer?.invalidate()
        if audioOn { audio.stop(); try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        phase = .ended(reason)
    }

    /// The person closed the view.
    func close() {
        guard !isEnded else { return }
        connection?.close(self)
    }

    var isEnded: Bool { if case .ended = phase { return true } else { return false } }

    // MARK: Video

    nonisolated func receiveVideo(_ h: MediaHeader, _ payload: Data) {
        mediaQueue.async { [weak self] in
            payload.withUnsafeBytes { self?.reassembler.add(h, payload: $0) }
        }
    }

    private nonisolated func needKeyframe() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let portal = self.portalID, Date().timeIntervalSince(self.lastKeyframeRequest) > 0.25 else { return }
                self.lastKeyframeRequest = Date()
                self.connection?.send(.requestKeyframe(portal: portal))
            }
        }
    }

    // MARK: Sound

    func setAudio(_ on: Bool) {
        guard on != audioOn else { return }
        audioOn = on
        if on {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try? AVAudioSession.sharedInstance().setActive(true)
            audio.start()
        } else {
            audio.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        guard let portal = portalID else { return }
        connection?.setAudioRouting(portal: portal, player: on ? audio : nil)
        connection?.send(.setAudio(portal: portal, enabled: on))
    }

    // MARK: Input

    func send(_ e: InputEvent) {
        guard portalID != nil else { return }
        connection?.send(.input(e))
    }

    func event(_ kind: InputEvent.Kind) -> InputEvent { InputEvent(kind: kind, portal: portalID ?? 0) }

    /// Press and release a key with modifiers held, the way a keyboard would send it.
    func sendShortcut(keyCode: UInt16, flags: UInt64) {
        let mods: [(UInt64, UInt16)] = [(KeyMap.control, 59), (KeyMap.option, 58), (KeyMap.shift, 56), (KeyMap.command, 55)]
        var held: UInt64 = 0
        for (flag, code) in mods where flags & flag != 0 {
            held |= flag
            var e = event(.flagsChanged); e.keyCode = code; e.flags = held
            send(e)
        }
        for kind in [InputEvent.Kind.keyDown, .keyUp] {
            var e = event(kind); e.keyCode = keyCode; e.flags = flags
            send(e)
        }
        for (flag, code) in mods.reversed() where flags & flag != 0 {
            held &= ~flag
            var e = event(.flagsChanged); e.keyCode = code; e.flags = held
            send(e)
        }
    }

    func paste() { connection?.paste(into: self) }
    func type(_ text: String) { connection?.type(text, into: self) }

    // MARK: Fit to screen

    /// Make the window on the Mac (or the Mac's screen) the shape of the room this view has.
    /// - Parameter area: the room, in points. Sent once things settle.
    func fit(to area: CGSize) {
        guard area.width > 100, area.height > 100 else { return }
        fitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let portal = self.portalID, self.phase == .live else { return }
            let s = CGSize(width: area.width.rounded(), height: area.height.rounded())
            guard abs(s.width - self.lastFit.width) > 1 || abs(s.height - self.lastFit.height) > 1 else { return }
            self.lastFit = s
            if self.isDisplay {
                // A Mac's screen is wider than tall; an upright iPhone or iPad leaves it alone.
                guard s.width >= s.height else { return }
                self.connection?.send(.setDisplayResolution(portal: portal, width: s.width, height: s.height))
            } else {
                self.connection?.send(.resize(portal: portal, width: s.width, height: s.height))
            }
        }
        fitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Put the Mac's screen back to its own resolution (windows keep the size they were given).
    func stopFitting() {
        fitWork?.cancel()
        lastFit = .zero
        guard isDisplay, let portal = portalID else { return }
        connection?.send(.setDisplayResolution(portal: portal, width: 0, height: 0))
    }

    // MARK: Statistics

    func setStats(_ on: Bool) {
        statsTimer?.invalidate()
        statsTimer = nil
        stats = ""
        guard on else { return }
        lastFrames = sink.framesShown; lastBytes = sink.bytesIn
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
        stats = "Measuring…"
    }

    private func updateStats() {
        let frames = sink.framesShown, bytes = sink.bytesIn
        let fps = frames - lastFrames
        let mbps = Double(bytes - lastBytes) * 8 / 1_000_000
        lastFrames = frames; lastBytes = bytes
        let vs = sink.videoSize
        let ping = connection?.rtt.map { String(format: "%.0f ms", $0 * 1000) } ?? "–"
        stats = String(format: "%d × %d   %d fps   %.1f Mbps   %@", Int(vs.width), Int(vs.height), fps, mbps, ping)
    }
}
