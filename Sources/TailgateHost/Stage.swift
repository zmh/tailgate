import AppKit
import CoreGraphics
import CVirtualDisplay
import TailgateCore

/// A private virtual display ("Stage") that shared windows are moved onto.
/// It lets windows render on a headless Mac and be resized to the viewer's size
/// without disturbing any real screen. Created on demand, released when empty.
@MainActor
public final class Stage {
    public static let shared = Stage()

    private var display: CGVirtualDisplay?
    private var releaseWork: DispatchWorkItem?

    public let pointSize: CGSize = {
        if let s = ProcessInfo.processInfo.environment["TAILGATE_STAGE_SIZE"] {
            let p = s.lowercased().split(separator: "x").compactMap { Double($0) }
            if p.count == 2 { return CGSize(width: p[0], height: p[1]) }
        }
        return CGSize(width: 2560, height: 1600)
    }()

    public var isEnabled: Bool {
        ProcessInfo.processInfo.environment["TAILGATE_STAGE"] != "0" &&
            UserDefaults.standard.object(forKey: "useStage") as? Bool ?? true
    }

    public var displayID: CGDirectDisplayID? { display?.displayID }

    private var pending: Task<CGDirectDisplayID?, Never>?
    /// Unique per creation: macOS tears old virtual displays down asynchronously,
    /// and a new one with the same vendor/product/serial fails to apply settings.
    private static var serial = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970))
    private var ready = false

    /// Creates the Stage if needed and waits until macOS has it online.
    public func ensure() async -> CGDirectDisplayID? {
        releaseWork?.cancel()
        releaseWork = nil
        if ready, let d = display { return d.displayID }
        if let pending { return await pending.value }
        let t = Task { @MainActor () -> CGDirectDisplayID? in
            if let id = await self.create() { return id }
            self.display = nil
            try? await Task.sleep(nanoseconds: 500_000_000)
            return await self.create()
        }
        pending = t
        let id = await t.value
        pending = nil
        ready = id != nil
        if id == nil { display = nil }
        return id
    }

    /// Display changes only take effect for the session that owns the console (fast user switching).
    public static var sessionOnConsole: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d[kCGSessionOnConsoleKey as String] as? Bool) ?? false
    }

    private func create() async -> CGDirectDisplayID? {
        guard Self.sessionOnConsole else {
            Log.warn("stage: this login session isn't the active console session; streaming windows in place (switch the Mac to this user for the Stage)")
            return nil
        }

        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "Tailgate Stage"
        // Room for dynamic resolution up to 3840×2400 pt at 2x.
        desc.maxPixelsWide = UInt32(max(pointSize.width, Stage.maxPoints.width) * 2)
        desc.maxPixelsHigh = UInt32(max(pointSize.height, Stage.maxPoints.height) * 2)
        desc.sizeInMillimeters = CGSize(width: pointSize.width * 0.2, height: pointSize.height * 0.2)
        desc.vendorID = 0x5447
        desc.productID = 0x5354
        Stage.serial &+= 1
        desc.serialNum = Stage.serial
        desc.terminationHandler = { _, _ in Log.warn("stage: display terminated by system") }

        let vd = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [
            CGVirtualDisplayMode(width: UInt(pointSize.width), height: UInt(pointSize.height), refreshRate: 60),
        ]
        guard vd.applySettings(settings) else {
            Log.error("stage: applySettings failed (serial \(desc.serialNum))")
            return nil
        }
        display = vd
        let id = vd.displayID
        Log.info("stage: created display \(id) \(Int(pointSize.width))x\(Int(pointSize.height))pt")

        // Bring it online as its own display: macOS may auto-mirror a new display
        // (or the real display into it), which leaves it without usable bounds.
        var placed = false
        for i in 0..<60 {
            if isMirrored(id) {
                if i % 10 == 0 { unmirror(id) }
            } else if screen(for: id) != nil, !CGDisplayBounds(id).isEmpty {
                if !placed { placeBesideRealDisplays(id); placed = true }
                else if usableRect() != nil { break }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if let mode = CGDisplayCopyDisplayMode(id) {
            Log.info("stage: mode \(mode.width)x\(mode.height)pt, \(mode.pixelWidth)x\(mode.pixelHeight)px, bounds \(CGDisplayBounds(id)), usable \(String(describing: usableRect()))")
        }
        guard usableRect() != nil else {
            Log.error("stage: display never came online as a separate screen")
            dumpDisplays(id)
            return nil
        }
        return id
    }

    private func dumpDisplays(_ stage: CGDirectDisplayID) {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        for d in ids {
            let m = CGDisplayCopyDisplayMode(d)
            Log.info("display \(d)\(d == stage ? " (stage)" : ""): main=\(CGDisplayIsMain(d)) active=\(CGDisplayIsActive(d)) builtin=\(CGDisplayIsBuiltin(d)) inMirrorSet=\(CGDisplayIsInMirrorSet(d)) mirrors=\(CGDisplayMirrorsDisplay(d)) primary=\(CGDisplayPrimaryDisplay(d)) bounds=\(CGDisplayBounds(d)) mode=\(m.map { "\($0.width)x\($0.height)/\($0.pixelWidth)x\($0.pixelHeight)" } ?? "nil")")
        }
        Log.info("NSScreens: \(NSScreen.screens.map { "\($0.localizedName) \($0.frame) @\($0.backingScaleFactor)" })")
    }

    private func otherDisplays(_ id: CGDirectDisplayID) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return ids.filter { $0 != id }
    }

    private func isMirrored(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsInMirrorSet(id) != 0 || CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay ||
            otherDisplays(id).contains { CGDisplayMirrorsDisplay($0) == id }
    }

    private func unmirror(_ id: CGDirectDisplayID) {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
        for d in otherDisplays(id) where CGDisplayMirrorsDisplay(d) == id {
            CGConfigureDisplayMirrorOfDisplay(cfg, d, kCGNullDirectDisplay)
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("stage: unmirrored (\(r.rawValue))")
    }

    /// Move the stage to the right of all other displays so it never becomes "main"
    /// when a real display exists, and never overlaps one.
    private func placeBesideRealDisplays(_ id: CGDirectDisplayID) {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let others = ids.filter { $0 != id }
        guard !others.isEmpty else { return }
        let maxX = others.map { CGDisplayBounds($0).maxX }.max() ?? 0
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayOrigin(cfg, id, Int32(maxX), 0)
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("stage: placed at x=\(Int(maxX)) (\(r.rawValue))")
    }

    public func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    /// Usable area of the stage (below its menu bar) in global top-left coordinates (AX / CG space).
    public func usableRect() -> CGRect? {
        guard let id = displayID else { return nil }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty, !isMirrored(id) else { return nil }
        guard let screen = screen(for: id), let primary = NSScreen.screens.first else { return bounds }
        let vis = screen.visibleFrame
        let top = primary.frame.height - vis.maxY
        return CGRect(x: vis.minX, y: top, width: vis.width, height: vis.height)
    }

    public static let maxPoints = CGSize(width: 3840, height: 2400)
    public static let minPoints = CGSize(width: 800, height: 500)
    public private(set) var currentPoints: CGSize = .zero

    /// Change the Stage's resolution (in points, HiDPI) — e.g. to match a viewer window
    /// so a whole-display view is 1:1 instead of shrunk. Returns the size in effect.
    public func setResolution(_ requested: CGSize) async -> CGSize {
        guard let vd = display, let id = displayID else { return .zero }
        let w = Int(min(max(requested.width, Self.minPoints.width), Self.maxPoints.width)) & ~1
        let h = Int(min(max(requested.height, Self.minPoints.height), Self.maxPoints.height)) & ~1
        if let mode = CGDisplayCopyDisplayMode(id), mode.width == w, mode.height == h { return CGSize(width: w, height: h) }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [CGVirtualDisplayMode(width: UInt(w), height: UInt(h), refreshRate: 60)]
        guard vd.applySettings(settings) else {
            Log.warn("stage: couldn't switch to \(w)x\(h)")
            return CGDisplayBounds(id).size
        }
        for _ in 0..<30 {
            let b = CGDisplayBounds(id)
            if Int(b.width) == w && Int(b.height) == h { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        currentPoints = CGDisplayBounds(id).size
        Log.info("stage: resolution → \(Int(currentPoints.width))x\(Int(currentPoints.height))pt")
        return currentPoints
    }

    public func resetResolution() async {
        guard display != nil, currentPoints != .zero, currentPoints != pointSize else { return }
        _ = await setResolution(pointSize)
    }

    public var scale: CGFloat {
        guard let id = displayID, let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    /// Release after a short grace period (avoids churn when closing one portal and opening another).
    /// Keep the Stage around a while so reopening is instant; released after a minute idle.
    public func releaseSoon(after seconds: Double = 60) {
        releaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.display != nil else { return }
            Log.info("stage: released")
            self.display = nil
            self.ready = false
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Something is being shared again: call off a release that `releaseSoon` scheduled.
    public func cancelRelease() {
        releaseWork?.cancel()
        releaseWork = nil
    }

    public func releaseNow() {
        releaseWork?.cancel()
        display = nil
        ready = false
    }
}
