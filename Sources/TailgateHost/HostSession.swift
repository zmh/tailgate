import AppKit
import TailgateCore

/// One connected viewer.
@MainActor
final class HostSession {
    let channel: MessageChannel
    let token: UInt32
    let peerIP: String
    private(set) var peerName: String
    weak var server: HostServer?
    private(set) var portals: [UInt32: HostPortal] = [:]

    /// - Parameter mediaSources: addresses of the viewer's device (see `MediaRoutes.register`).
    init(channel: MessageChannel, peerIP: String, mediaSources: Set<String>?, server: HostServer) {
        self.channel = channel
        self.peerIP = peerIP
        self.peerName = peerIP
        self.server = server
        token = UInt32.random(in: 1...UInt32.max)
        MediaRoutes.shared.register(token, sources: mediaSources)
    }

    func start() {
        channel.onMessage = { [weak self] m in MainActor.assumeIsolated { self?.handle(m) } }
        channel.onClose = { [weak self] _ in MainActor.assumeIsolated { self?.ended() } }
        channel.start()
    }

    private func ended() {
        Log.info("session: \(peerName) disconnected")
        if portals.values.contains(where: \.isStageDisplay) { Task { await Stage.shared.resetResolution() } }
        closeAll(restore: true)
        MediaRoutes.shared.unregister(token)
        server?.sessionEnded(self)
    }

    func closeAll(restore: Bool) {
        for p in portals.values { p.close(restore: restore) }
        portals.removeAll()
    }

    func portalEnded(_ p: HostPortal?, reason: String) {
        guard let p, portals[p.id] != nil else { return }
        p.close(restore: true)
        portals[p.id] = nil
        channel.send(.closed(portal: p.id, reason: reason))
        server?.portalsChanged()
    }

    /// Take a portal away (when another viewer opens the same window).
    func evict(_ p: HostPortal) {
        portals[p.id] = nil
        channel.send(.closed(portal: p.id, reason: "Opened on another Mac"))
    }

    private func handle(_ m: ControlMessage) {
        switch m {
        case .hello(let name, _):
            peerName = name
            Log.info("session: hello from \(name) (\(peerIP))")
            channel.send(.welcome(name: Host.current().localizedName ?? "Mac", version: TailgateConfig.protocolVersion, mediaToken: token))
            server?.refreshPublished()
            // Pre-warm the Stage so the first window opens fast.
            if Stage.shared.isEnabled && Permissions.accessibility { Task { _ = await Stage.shared.ensure() } }
        case .listWindows(let thumbs):
            Task {
                let list = await WindowCatalog.list(thumbnails: thumbs)
                channel.send(.windowList(list))
                channel.send(.displayList(await WindowCatalog.displays(thumbnails: thumbs)))
            }
        case .open(let wid, let w, let h, _):
            Task { await open(windowID: wid, size: CGSize(width: w, height: h)) }
        case .setDisplayResolution(let pid, let w, let h):
            guard let p = portals[pid] else { return }
            Task { _ = await p.setDisplayResolution(CGSize(width: w, height: h)) }
        case .openDisplay(let did):
            Task { await openDisplay(did) }
        case .resize(let pid, let w, let h):
            guard let p = portals[pid] else { return }
            Task {
                // Always report the size the window really ended up at (apps clamp), so the viewer can match it.
                let actual = await p.resize(to: CGSize(width: w, height: h))
                channel.send(.resized(portal: pid, width: actual.width, height: actual.height))
            }
        case .close(let pid):
            if let p = portals.removeValue(forKey: pid) {
                if p.isStageDisplay { Task { await Stage.shared.resetResolution() } }
                p.close(restore: true)
                server?.portalsChanged()
            }
        case .focus(let pid):
            portals[pid]?.focus()
        case .input(let e):
            portals[e.portal]?.handleInput(e)
        case .requestKeyframe(let pid):
            portals[pid]?.requestKeyframe()
        case .setAudio(let pid, let on):
            portals[pid]?.setAudio(on)
        case .clipboard(let item):
            // Turning clipboard sync off on this Mac also stops it accepting the viewer's clipboard.
            if ClipboardSync.isEnabledByUser { server?.clipboard.apply(item) }
        case .iconRequest(let appID):
            Task.detached {
                let png = AppCatalog.largeIcon(appID: appID)
                await MainActor.run { self.channel.send(.icon(appID: appID, png: png)) }
            }
        case .listApps:
            Task.detached { let apps = AppCatalog.list(); await MainActor.run { self.channel.send(.appList(apps)) } }
        case .launch(let appID, let newWindow):
            Task {
                do {
                    let w = try await AppCatalog.launch(appID: appID, newWindow: newWindow)
                    channel.send(.launched(appID: appID, window: w))
                } catch {
                    Log.warn("launch \(appID) failed: \(error.localizedDescription)")
                    channel.send(.launchFailed(appID: appID, reason: error.localizedDescription))
                }
            }
        case .ping(let t):
            channel.send(.pong(t: t))
        default:
            break
        }
    }

    private func openDisplay(_ did: UInt32) async {
        guard let server else { return }
        let tag = did | DisplayInfo.portalTag
        let name = await WindowCatalog.displays(thumbnails: false).first { $0.id == did }?.name ?? "Display"
        let portal = HostPortal(id: server.nextPortalID(), windowID: tag, session: self)
        portals[portal.id] = portal
        do {
            let size = try await portal.openDisplay(did, name: name)
            channel.send(.opened(portal: portal.id, windowID: tag, title: name, app: "Display", width: size.width, height: size.height))
        } catch {
            portals[portal.id] = nil
            portal.close(restore: false)
            channel.send(.openFailed(windowID: tag, reason: error.localizedDescription))
        }
        server.portalsChanged()
    }

    private func open(windowID: UInt32, size: CGSize) async {
        guard let server else { return }
        let portal = HostPortal(id: server.nextPortalID(), windowID: windowID, session: self)
        if let (other, owner) = server.existingPortal(windowID: windowID) {
            portal.originalFrame = other.originalFrame
            other.close(restore: false)
            owner.evict(other)
        }
        portals[portal.id] = portal
        do {
            let actual = try await portal.open(requested: size)
            channel.send(.opened(portal: portal.id, windowID: windowID, title: portal.displayTitle, app: portal.app,
                                 width: actual.width, height: actual.height))
            if let b = portal.titleButtonsFrame {
                channel.send(.titleButtons(portal: portal.id, x: b.minX, y: b.minY, width: b.width, height: b.height))
            }
        } catch {
            Log.warn("portal: open \(windowID) failed: \(error.localizedDescription)")
            portals[portal.id] = nil
            portal.close(restore: false)
            channel.send(.openFailed(windowID: windowID, reason: error.localizedDescription))
        }
        server.portalsChanged()
    }
}
