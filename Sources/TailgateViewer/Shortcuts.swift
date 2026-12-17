import AppKit
import ApplicationServices
import TailgateCore

/// Decides which Mac a keyboard shortcut belongs to while a remote view has focus.
enum ShortcutRouting {
    enum Destination { case host, local, hostSpotlight }

    private enum Key {
        static let tab: UInt16 = 48, space: UInt16 = 49, grave: UInt16 = 50, escape: UInt16 = 53
        static let screenshots: Set<UInt16> = [20, 21, 23] // 3, 4, 5
        static let arrows: Set<UInt16> = [123, 124, 125, 126]
    }

    /// - Parameter character: the key without modifiers, lowercased ("q").
    /// - Parameter isSpace: the display view is full screen, as a Space of its own.
    static func destination(modifiers: NSEvent.ModifierFlags, keyCode: UInt16, character: String, isDisplay: Bool,
                            isSpace: Bool = false) -> Destination {
        let mods = modifiers.intersection([.command, .option, .control, .shift])

        // Always this Mac's: Force Quit (the way out if something hangs) and screenshots.
        if mods == [.command, .option], keyCode == Key.escape { return .local }
        if mods.isSuperset(of: [.command, .shift]), Key.screenshots.contains(keyCode) { return .local }

        // As a Space, the remote desktop sits beside this Mac's desktops: moving between Spaces
        // (⌃←/⌃→, Mission Control) and leaving full screen (⌃⌘F) must keep working here.
        if isSpace {
            if mods == .control, Key.arrows.contains(keyCode) { return .local }
            if mods == [.command, .control], character == "f" { return .local }
        }

        // A whole display is a whole Mac: everything else goes to it.
        if isDisplay { return .host }

        guard mods.contains(.command) else { return .local } // ⌃-arrows etc. switch this Mac's Spaces
        // Spotlight opens outside the shared window, so it needs the display view to be visible.
        if mods == .command, keyCode == Key.space { return .hostSpotlight }
        // Shortcuts about the window itself act on the window here; hiding or minimizing the real one
        // on the host would only freeze this view.
        if keyCode == Key.tab || keyCode == Key.grave { return .local }
        if character == "h" && (mods == .command || mods == [.command, .option]) { return .local }
        if character == "m" && mods == .command { return .local }
        if character == "f" && mods == [.command, .control] { return .local }
        return .host
    }
}

/// Catches shortcuts macOS would otherwise handle itself (⌘Space, ⌘Tab, Mission Control…) while a remote
/// view has focus. Needs Accessibility permission; without it, ordinary ⌘-shortcuts still reach the host.
@MainActor
final class SystemShortcutTap {
    static let shared = SystemShortcutTap()

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private weak var view: PortalView?
    private var retry: Timer?

    /// Start catching shortcuts for `view`, which just became the focused remote view.
    func focus(_ view: PortalView) {
        self.view = view
        if installTap() { return }
        askOnce()
        // Pick the permission up as soon as it's granted, without reopening the window.
        retry?.invalidate()
        retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated {
                let me = SystemShortcutTap.shared
                if me.installTap() { me.retry?.invalidate(); me.retry = nil }
            }
        }
    }

    /// Stop when that view loses focus (unless another remote view already took over).
    func unfocus(_ view: PortalView) {
        guard self.view === view else { return }
        self.view = nil
        retry?.invalidate()
        retry = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    private func askOnce() {
        guard !UserDefaults.standard.bool(forKey: "askedForShortcutAccess") else { return }
        UserDefaults.standard.set(true, forKey: "askedForShortcutAccess")
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private func installTap() -> Bool {
        if tap != nil { return true }
        guard AXIsProcessTrusted() else { return false }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: { _, type, event, _ in
                // The source is on the main run loop, so this runs on the main thread.
                let swallow = MainActor.assumeIsolated { SystemShortcutTap.shared.handle(type, event) }
                return swallow ? nil : Unmanaged.passUnretained(event)
            }, userInfo: nil) else {
            Log.warn("shortcuts: couldn't create event tap")
            return false
        }
        let src = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        tap = port
        source = src
        Log.info("shortcuts: sending system shortcuts to the remote Mac while its window is focused")
        return true
    }

    /// Returns true when the event was sent to the host and this Mac should not see it.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard type == .keyDown, NSApp.isActive, let view, view.hasKeyboardFocus,
              !event.flags.intersection([.maskCommand, .maskControl]).isEmpty,
              let e = NSEvent(cgEvent: event) else { return false }
        return view.forwardShortcut(e)
    }
}
