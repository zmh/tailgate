import Combine
import AppKit
import ServiceManagement
import SwiftUI
import TailgateCore
import TailgateHost
import TailgateViewer

typealias TailgateProbe = ViewerModel

struct TailgateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var host = HostServer.shared
    @StateObject private var viewer = ViewerModel.shared
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some Scene {
        Window("Tailgate", id: "browser") {
            BrowserView()
                .environmentObject(viewer)
                .frame(minWidth: 720, minHeight: 440)
        }
        .defaultSize(width: 1040, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("Show Stream Info") {
                    NotificationCenter.default.post(name: .tailgateToggleStats, object: nil)
                }
                Button("Play or Mute This Window’s Sound") {
                    NotificationCenter.default.post(name: .tailgateToggleSound, object: nil)
                }
                Button("Show Remote Desktop as a Space") {
                    viewer.showDesktopAsSpace()
                }
                Divider()
            }
        }

        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuBarContent().environmentObject(host)
        } label: {
            Image(systemName: host.sharedWindows.isEmpty ? "macwindow.on.rectangle" : "macwindow.badge.plus")
        }

        Settings {
            SettingsView().environmentObject(host)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("Tailgate \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") launched")
        Signals.install()
        if UserDefaults.standard.bool(forKey: "hostingEnabled") {
            Log.info("permissions: screenRecording=\(Permissions.screenRecording) accessibility=\(Permissions.accessibility)")
            if !Permissions.screenRecording { Permissions.requestScreenRecording() }
            if !Permissions.accessibility { Permissions.requestAccessibility() }
            MainActor.assumeIsolated { HostServer.shared.start() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            DockTiles.shared.closeAll()
            HostServer.shared.stop()
        }
    }
}

enum Hosting {
    @MainActor static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "hostingEnabled")
        if on {
            if !Permissions.screenRecording { Permissions.requestScreenRecording() }
            if !Permissions.accessibility { Permissions.requestAccessibility() }
            HostServer.shared.start()
        } else {
            HostServer.shared.stop()
        }
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var host: HostServer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Toggle("Share This Mac’s Windows", isOn: Binding(get: { host.isRunning }, set: { Hosting.set($0) }))
        if let err = host.lastError {
            Text(err)
        }
        if host.isRunning {
            if host.viewers.isEmpty {
                Text("No one is viewing")
            } else {
                Section("Viewing") {
                    ForEach(host.viewers, id: \.self) { Text($0) }
                }
            }
            if !host.sharedWindows.isEmpty {
                Section("Shared Windows") {
                    ForEach(host.sharedWindows, id: \.self) { Text($0) }
                }
                Button("Bring All Windows Back") { host.restoreAllWindows() }
            }
        }
        if host.isRunning && (!Permissions.screenRecording || !Permissions.accessibility) {
            Divider()
            if !Permissions.screenRecording {
                Button("Allow Screen Recording…") { Permissions.requestScreenRecording() }
            }
            if !Permissions.accessibility {
                Button("Allow Accessibility…") { Permissions.requestAccessibility() }
            }
        }
        Divider()
        Button("Open Tailgate") {
            openWindow(id: "browser")
            NSApp.activate()
        }
        .keyboardShortcut("o")
        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit Tailgate") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            StreamingSettings()
                .tabItem { Label("Streaming", systemImage: "play.rectangle") }
            PermissionsSettings()
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var host: HostServer
    @AppStorage("clipboardSync") private var clipboardSync = true
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("showThisMac") private var showThisMac = false
    @AppStorage("dockTiles") private var dockTiles = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                Toggle("Share this Mac’s windows", isOn: Binding(get: { host.isRunning }, set: { Hosting.set($0) }))
                Text("Other Macs signed in to your Tailscale account can open and control windows on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            Log.warn("login item: \(error)")
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Toggle("Show in menu bar", isOn: $showMenuBarExtra)
                Toggle("Sync clipboard while windows are shared", isOn: $clipboardSync)
                    .onChange(of: clipboardSync) { _, v in host.clipboardEnabled = v }
                Toggle("Show this Mac in the list of Macs", isOn: $showThisMac)
                Toggle("Show shared apps in the Dock", isOn: $dockTiles)
                    .help("Each app you open from another Mac gets its own Dock icon with a Tailgate badge")
            }
        }
        .formStyle(.grouped)
    }
}

struct StreamingSettings: View {
    @AppStorage("bitrateMbps") private var bitrate = 24.0
    @AppStorage("useStage") private var useStage = true
    @AppStorage("maxMegapixels") private var maxMegapixels = 14.8

    var body: some View {
        Form {
            Section {
                Picker("Quality", selection: $bitrate) {
                    Text("Efficient (12 Mbps)").tag(12.0)
                    Text("Balanced (24 Mbps)").tag(24.0)
                    Text("High (40 Mbps)").tag(40.0)
                    Text("Maximum (60 Mbps)").tag(60.0)
                }
                Text("Starting bitrate for new windows. Tailgate lowers it automatically when the network drops packets.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Large screens", selection: $maxMegapixels) {
                    Text("Smoother (60 fps)").tag(14.8)
                    Text("Sharper (full Retina)").tag(21.0)
                }
                Text("How this Mac sends a picture bigger than a 4K screen, such as its whole desktop to a 5K or 6K display. Smoother sends up to 5K; Sharper sends every pixel of a 6K screen at about 45 frames a second. Applies to windows opened from now on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Move shared windows to a virtual display", isOn: $useStage)
                Text("Recommended for Macs without a monitor. Shared windows move to an invisible display, resize to fit the viewer, and return when you stop sharing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct PermissionsSettings: View {
    @State private var screen = Permissions.screenRecording
    @State private var ax = Permissions.accessibility
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                row("Screen Recording", "Needed to stream windows from this Mac.", granted: screen) {
                    Permissions.requestScreenRecording()
                }
                row("Accessibility", "To share: move, resize and control windows. To view: send ⌘Space, ⌘Tab and other system shortcuts to the other Mac.", granted: ax) {
                    Permissions.requestAccessibility()
                }
            } footer: {
                Text("Screen Recording is only needed on the Mac that shares its windows.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in
            screen = Permissions.screenRecording
            ax = Permissions.accessibility
        }
    }

    private func row(_ title: String, _ detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted { Button("Open Settings…", action: action) }
        }
    }
}
