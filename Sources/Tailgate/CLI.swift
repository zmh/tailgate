import AppKit
import TailgateCore
import TailgateHost

enum CLI {
    static func help() {
        print("""
        Tailgate — share individual Mac windows over Tailscale

        USAGE
          Tailgate                Open the app
          Tailgate serve          Host this Mac's windows without the UI (logs to stderr)
          Tailgate peers          List Macs on your tailnet and whether they run Tailgate
          Tailgate ls <host>      List the windows a host is sharing
          Tailgate apps <host>    List apps installed on a host
          Tailgate launch <host> <bundle-id>   Open an app / new window on the host

        ENVIRONMENT
          TAILGATE_STAGE=0              Don't use a virtual display; resize windows in place
          TAILGATE_STAGE_SIZE=WxH       Virtual display size in points (default 2560x1600)
          TAILGATE_BITRATE_MBPS=N       Starting video bitrate (default 24)
          TAILGATE_CODEC=h264           Use H.264 instead of HEVC
          TAILGATE_MAX_PIXELS=N         Cap encoded pixels per frame (default 14800000)
          TAILGATE_ALLOW_LAN=1          Turn off every connection check (testing only)
          TAILGATE_ALLOW_ANY_TAILNET_USER=1  Accept any device on the tailnet, not just yours
          TAILGATE_DEBUG=1              Verbose logging

        Logs: ~/Library/Logs/Tailgate/tailgate.log
        """)
    }

    static func serve() {
        Log.role = "serve"
        Log.echoToStderr = true
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if !Permissions.screenRecording { Log.warn("Screen Recording permission is missing — grant it to Tailgate in System Settings") ; Permissions.requestScreenRecording() }
        if !Permissions.accessibility { Log.warn("Accessibility permission is missing — windows can't be moved or controlled"); Permissions.requestAccessibility() }
        MainActor.assumeIsolated {
            HostServer.shared.start()
            if !HostServer.shared.isRunning {
                FileHandle.standardError.write(Data("\(HostServer.shared.lastError ?? "Couldn't start hosting.")\n".utf8))
                exit(1)
            }
        }
        Signals.install()
        app.run()
    }

    static func peers() {
        guard let status = Tailscale.status() else { print("Tailscale isn't running or its CLI wasn't found."); exit(1) }
        let macs = status.peers.filter { $0.os == "macOS" }
        let sem = DispatchSemaphore(value: 0)
        var reachable = Set<String>()
        Task.detached {
            reachable = await probe(macs.filter(\.online).map(\.ip))
            sem.signal()
        }
        sem.wait()
        print("This Mac: \(status.me.name) \(status.me.ip)")
        for p in macs {
            let state = !p.online ? "offline" : reachable.contains(p.ip) ? "Tailgate ✓" : "online"
            print("  " + p.name.padding(toLength: 28, withPad: " ", startingAt: 0) + " " + p.ip.padding(toLength: 16, withPad: " ", startingAt: 0) + " " + state)
        }
        exit(0)
    }

    private static func probe(_ ips: [String]) async -> Set<String> {
        await TailgateProbe.probe(ips)
    }

    static func list(host: String?) {
        guard let host else { print("usage: Tailgate ls <host>"); exit(2) }
        let ch = MessageChannel.connect(host: host, queue: .main)
        ch.onReady = { ch.send(.hello(name: "tailgate-cli", version: TailgateConfig.protocolVersion)) }
        ch.onMessage = { m in
            switch m {
            case .welcome(let name, _, _):
                print("Connected to \(name)")
                ch.send(.listWindows(thumbnails: ProcessInfo.processInfo.environment["TAILGATE_THUMBS_DIR"] != nil))
            case .windowList(let list):
                if let dir = ProcessInfo.processInfo.environment["TAILGATE_THUMBS_DIR"] {
                    for w in list { if let t = w.thumbnail { try? t.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(w.id).jpg")) } }
                }
                for w in list {
                    let id = String(w.id).padding(toLength: 8, withPad: " ", startingAt: 0)
                    let app = w.app.padding(toLength: 22, withPad: " ", startingAt: 0)
                    print("  \(id) \(app) \(w.title) (\(Int(w.width))×\(Int(w.height)))\(w.onScreen ? "" : " [off-screen]")")
                }
            case .displayList(let list):
                if let dir = ProcessInfo.processInfo.environment["TAILGATE_THUMBS_DIR"] {
                    for d in list { if let t = d.thumbnail { try? t.write(to: URL(fileURLWithPath: dir).appendingPathComponent("d\(d.id).jpg")) } }
                }
                for d in list {
                    print("  d\(d.id)".padding(toLength: 11, withPad: " ", startingAt: 0) + "[display] \(d.name) (\(Int(d.width))×\(Int(d.height)))\(d.isMain ? " main" : "")")
                }
                exit(0)
            default: break
            }
        }
        ch.onClose = { err in print("Disconnected: \(err.map { "\($0)" } ?? "closed")"); exit(1) }
        ch.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { print("Timed out"); exit(1) }
        dispatchMain()
    }
}

extension CLI {
    static func launch(host: String?, appID: String?, list: Bool) {
        guard let host, list || appID != nil else { print("usage: Tailgate apps <host> | Tailgate launch <host> <bundle-id>"); exit(2) }
        let ch = MessageChannel.connect(host: host, queue: .main)
        let started = CFAbsoluteTimeGetCurrent()
        ch.onReady = { ch.send(.hello(name: "tailgate-cli", version: TailgateConfig.protocolVersion)) }
        ch.onMessage = { m in
            switch m {
            case .welcome:
                ch.send(list ? .listApps : .launch(appID: appID!, newWindow: true))
            case .appList(let apps):
                for a in apps { print("  \(a.running ? "●" : " ") \(a.name.padding(toLength: 30, withPad: " ", startingAt: 0)) \(a.id)") }
                exit(0)
            case .launched(_, let w):
                print(String(format: "New window %u: %@ — %@ (%.0f×%.0f) after %.0f ms", w.id, w.app, w.title, w.width, w.height,
                             (CFAbsoluteTimeGetCurrent() - started) * 1000))
                exit(0)
            case .launchFailed(_, let reason):
                print("Failed: \(reason)"); exit(1)
            default: break
            }
        }
        ch.onClose = { _ in print("Disconnected"); exit(1) }
        ch.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { print("Timed out"); exit(1) }
        dispatchMain()
    }

    /// Open one window and measure the media path without any UI.
    static func bench(host: String?, windowID: UInt32?, seconds: Double, display: UInt32? = nil) {
        guard let host, let windowID = windowID ?? display else { print("usage: Tailgate bench <host> <windowID>|d<displayID> [seconds]"); exit(2) }
        let ch = MessageChannel.connect(host: host, queue: .main)
        let reasm = FrameReassembler()
        let udp = try! UDPSocket()
        let lock = NSLock()
        var frames = 0, keyframes = 0, bytes = 0, kfRequests = 0
        nonisolated(unsafe) var nackTo: (addr: sockaddr_in, token: UInt32)?
        let noNack = ProcessInfo.processInfo.environment["TAILGATE_BENCH_NO_NACK"] == "1"
        var firstFrameAt: CFAbsoluteTime?
        var openedAt: CFAbsoluteTime = 0
        var portalID: UInt32 = 0
        var codec: UInt8 = 0
        var size = (0, 0)
        reasm.onFrame = { data, flags in
            lock.lock(); defer { lock.unlock() }
            frames += 1; bytes += data.count
            if flags & MediaFlags.keyframe != 0 { keyframes += 1 }
            if firstFrameAt == nil { firstFrameAt = CFAbsoluteTimeGetCurrent() }
            data.withUnsafeBytes { r in
                codec = r[0]
                size = (Int(r.loadUnaligned(fromByteOffset: 2, as: UInt16.self)), Int(r.loadUnaligned(fromByteOffset: 4, as: UInt16.self)))
            }
        }
        reasm.onNeedKeyframe = {
            lock.lock(); kfRequests += 1; lock.unlock()
            DispatchQueue.main.async { if portalID != 0 { ch.send(.requestKeyframe(portal: portalID)) } }
        }
        if !noNack {
            reasm.onNack = { seq, indices in
                lock.lock(); let to = nackTo; let p = portalID; lock.unlock()
                if let to, p != 0 { udp.send(Nack(token: to.token, portal: p, seq: seq, indices: indices).datagram, to: to.addr) }
            }
        }
        let rq = DispatchQueue(label: "bench")
        let ticker = DispatchSource.makeTimerSource(queue: rq)
        ticker.schedule(deadline: .now() + 0.01, repeating: 0.01)
        ticker.setEventHandler { reasm.tick() }
        ticker.resume()
        udp.startReceiving { p, _ in
            guard let h = MediaHeader(p), h.type == MediaType.video.rawValue else { return }
            let d = Data(UnsafeRawBufferPointer(rebasing: p[MediaHeader.size...]))
            rq.async { d.withUnsafeBytes { reasm.add(h, payload: $0) } }
        }
        var hostAddr: sockaddr_in?
        func keepalive(_ token: UInt32) {
            guard let hostAddr else { return }
            var d = Data(count: MediaHeader.size)
            d.withUnsafeMutableBytes { MediaHeader(type: .keepalive, flags: 0, portal: token, seq: 0, fragIdx: 0, fragCount: 1).write(to: $0.baseAddress!) }
            udp.send(d, to: hostAddr)
        }
        ch.onReady = { ch.send(.hello(name: "tailgate-bench", version: TailgateConfig.protocolVersion)) }
        ch.onMessage = { m in
            switch m {
            case .welcome(let name, _, let token):
                print("Connected to \(name)")
                hostAddr = UDPSocket.address(ip: UDPSocket.resolveIPv4(host) ?? host, port: TailgateConfig.mediaPort)
                keepalive(token)
                lock.lock(); if let hostAddr { nackTo = (hostAddr, token) }; lock.unlock()
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in keepalive(token) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    openedAt = CFAbsoluteTimeGetCurrent()
                    if display != nil { ch.send(.openDisplay(displayID: windowID)) }
                    else { ch.send(.open(windowID: windowID, width: 0, height: 0, scale: 2)) }
                }
            case .opened(let p, _, let title, _, let w, let h):
                portalID = p
                print("Opened portal \(p): \(title) \(Int(w))×\(Int(h))pt")
                ch.send(.requestKeyframe(portal: p))
                if let text = ProcessInfo.processInfo.environment["BENCH_TYPE"] {
                    // Click the centre of the window, then type `text` (letters and spaces).
                    let codes: [Character: UInt16] = ["a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"o":31,"u":32,"i":34,"p":35,"l":37,"j":38,"k":40,"n":45,"m":46," ":49]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        let at = (ProcessInfo.processInfo.environment["BENCH_CLICK"] ?? "0.5,0.6").split(separator: ",").compactMap { Double($0) }
                        let clicks = Int(ProcessInfo.processInfo.environment["BENCH_CLICKS"] ?? "1") ?? 1
                        for n in 1...clicks {
                            for k in [InputEvent.Kind.mouseDown, .mouseUp] {
                                var e = InputEvent(kind: k, portal: p); e.x = at[0]; e.y = at[1]; e.clicks = n
                                ch.send(.input(e))
                            }
                        }
                        for (i, c) in text.lowercased().enumerated() {
                            guard let code = codes[c] else { continue }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 + Double(i) * 0.03) {
                                for k in [InputEvent.Kind.keyDown, .keyUp] {
                                    var e = InputEvent(kind: k, portal: p); e.keyCode = code
                                    ch.send(.input(e))
                                }
                            }
                        }
                        print("Clicked and typed \"\(text)\"")
                    }
                }
                if let script = ProcessInfo.processInfo.environment["BENCH_SCRIPT"] {
                    // e.g. BENCH_SCRIPT="move 0.01 0.01; down; wait 90; move 0.011 0.01; up; wait 1500; esc"
                    // Coordinates are 0…1 of the window/display; the last position is reused by down/up.
                    var t = 1.0, x = 0.5, y = 0.5
                    for step in script.split(separator: ";") {
                        let w = step.split(separator: " ").map(String.init)
                        guard let op = w.first else { continue }
                        if w.count == 3 { x = Double(w[1]) ?? x; y = Double(w[2]) ?? y }
                        let (sx, sy) = (x, y)
                        func at(_ k: InputEvent.Kind, button: Int = 0) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                                var e = InputEvent(kind: k, portal: p); e.x = sx; e.y = sy; e.button = button
                                if k == .mouseDown || k == .mouseUp { e.clicks = 1 }
                                ch.send(.input(e))
                            }
                        }
                        switch op {
                        case "move": at(.mouseMove)
                        case "drag": at(.mouseDrag)
                        case "down": at(.mouseDown)
                        case "up": at(.mouseUp)
                        case "rdown": at(.mouseDown, button: 1)
                        case "rup": at(.mouseUp, button: 1)
                        case "esc":
                            for k in [InputEvent.Kind.keyDown, .keyUp] {
                                DispatchQueue.main.asyncAfter(deadline: .now() + t) { var e = InputEvent(kind: k, portal: p); e.keyCode = 53; ch.send(.input(e)) }
                            }
                        case "wait": t += (Double(w.count > 1 ? w[1] : "100") ?? 100) / 1000
                        default: print("unknown step \(step)")
                        }
                        t += 0.016
                    }
                    print("Running script (\(String(format: "%.1f", t)) s)")
                } else if let combos = ProcessInfo.processInfo.environment["BENCH_KEYS"] {
                    // e.g. BENCH_KEYS="cmd+space,escape": one combination every 2 s.
                    let codes: [String: UInt16] = ["space": 49, "escape": 53, "return": 36, "tab": 48, "q": 12, "n": 45, "w": 13]
                    for (i, combo) in combos.split(separator: ",").enumerated() {
                        let parts = combo.split(separator: "+").map(String.init)
                        guard let code = codes[parts.last ?? ""] else { print("unknown key \(combo)"); continue }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 2) {
                            for k in [InputEvent.Kind.keyDown, .keyUp] {
                                var e = InputEvent(kind: k, portal: p)
                                e.keyCode = code
                                if parts.contains("cmd") { e.flags = 0x100000 }
                                ch.send(.input(e))
                            }
                            print("Sent \(combo)")
                        }
                    }
                } else if display != nil {
                    // Exercise input: move to the centre of the display and click empty space twice.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        for k in [InputEvent.Kind.mouseMove] {
                            var e = InputEvent(kind: k, portal: p); e.x = 0.5; e.y = 0.5; e.clicks = 1
                            ch.send(.input(e))
                        }
                        print("Moved pointer to centre")
                        // TAILGATE_BENCH_SIZE=WxH (points) also switches the display to that size first.
                        let wh = (ProcessInfo.processInfo.environment["TAILGATE_BENCH_SIZE"] ?? "").split(separator: "x").compactMap { Double($0) }
                        if wh.count == 2 {
                            ch.send(.setDisplayResolution(portal: p, width: wh[0], height: wh[1]))
                            print("Asked for \(Int(wh[0]))×\(Int(wh[1]))")
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    lock.lock()
                    let ttff = firstFrameAt.map { String(format: "%.0f ms", ($0 - openedAt) * 1000) } ?? "none"
                    print("codec=\(codec == 2 ? "HEVC" : codec == 1 ? "H.264" : "?") size=\(size.0)x\(size.1) frames=\(frames) keyframes=\(keyframes) recovered=\(reasm.recoveredFrames) lost=\(reasm.lostFrames) kfRequests=\(kfRequests)")
                    print(String(format: "fps=%.1f  bitrate=%.2f Mbps  time-to-first-frame=%@", Double(frames) / seconds, Double(bytes) * 8 / seconds / 1e6, ttff))
                    lock.unlock()
                    ch.send(.close(portal: p))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
                }
            case .titleChanged(_, let t):
                print("Window title is now: \(t)")
            case .resized(_, let w, let h):
                print("Host reports \(Int(w))×\(Int(h))")
            case .cursor(_, let w, let h, _, _):
                print("Cursor shape \(Int(w))×\(Int(h))")
            case .openFailed(_, let reason):
                print("Open failed: \(reason)"); exit(1)
            default: break
            }
        }
        ch.onClose = { err in print("Disconnected: \(err.map { "\($0)" } ?? "closed")"); exit(1) }
        ch.start()
        dispatchMain()
    }
}

/// Restore windows on SIGTERM / SIGINT (e.g. `killall Tailgate`, Ctrl-C on `serve`).
enum Signals {
    nonisolated(unsafe) static var sources: [DispatchSourceSignal] = []
    static func install() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler {
                Log.info("signal \(sig): restoring windows and exiting")
                MainActor.assumeIsolated { HostServer.shared.stop() }
                exit(0)
            }
            s.resume()
            sources.append(s)
        }
    }
}
