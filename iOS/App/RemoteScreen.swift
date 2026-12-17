import SwiftUI
import TailgateCore

/// A remote window or screen, full screen, with its controls in the navigation bar.
struct RemoteScreen: View {
    @ObservedObject var session: RemoteSession
    @ObservedObject var connection: RemoteConnection
    var dismiss: () -> Void

    @StateObject private var controls = CanvasControls()
    @AppStorage("fitToScreen") private var fit = UIDevice.current.userInterfaceIdiom == .pad
    @State private var showStats = false
    @Environment(\.verticalSizeClass) private var verticalSize

    /// An iPhone on its side: no room to spare above the picture.
    private var compact: Bool { verticalSize == .compact }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                RemoteCanvasView(session: session, controls: controls, videoSize: session.videoSize, cursor: connection.cursor) { area in
                    if fit { session.fit(to: area) }
                }
                .ignoresSafeArea(.container, edges: compact ? [.top, .bottom] : [.bottom])
                .opacity(session.phase == .live ? 1 : 0.35)
                status
            }
            .navigationTitle(compact ? "" : session.title)
            .navigationSubtitle(compact ? "" : session.hostName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .overlay(alignment: .bottom) {
                if !session.stats.isEmpty {
                    Text(session.stats)
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect()
                        .padding(.bottom, 10)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(compact)
        .persistentSystemOverlays(.hidden)
        .onChange(of: session.phase) { _, phase in
            if case .ended = phase { dismiss() }
            // The room was measured before the Mac had opened the view.
            if phase == .live { refit() }
        }
        .onChange(of: fit) { _, on in
            if on { refit() } else { session.stopFitting() }
        }
        .onChange(of: showStats) { _, on in withAnimation { session.setStats(on) } }
        .onDisappear { session.close() }
    }

    private func refit() {
        if fit, let area = controls.area { session.fit(to: area) }
    }

    @ViewBuilder private var status: some View {
        switch session.phase {
        case .opening:
            ProgressView("Opening…").controlSize(.large)
        case .reconnecting:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text("Reconnecting to \(session.hostName)…").font(.callout).foregroundStyle(.secondary)
                if case .failed = connection.state {
                    Button("Try Again") { connection.connect() }.buttonStyle(.glass)
                }
            }
        default:
            EmptyView()
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close", systemImage: "xmark", action: dismiss)
        }
        if compact {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    keyboardButton
                    soundButton
                    Divider()
                    menuItems
                }
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                keyboardButton
                soundButton
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") { menuItems }
            }
        }
    }

    private var keyboardButton: some View {
        Button(controls.keyboardShown ? "Hide Keyboard" : "Show Keyboard",
               systemImage: controls.keyboardShown ? "keyboard.chevron.compact.down" : "keyboard") {
            controls.toggleKeyboard()
        }
    }

    private var soundButton: some View {
        Button(session.audioOn ? "Mute Sound" : "Play Sound",
               systemImage: session.audioOn ? "speaker.wave.2.fill" : "speaker.slash") {
            session.setAudio(!session.audioOn)
        }
    }

    @ViewBuilder private var menuItems: some View {
        Button("Paste", systemImage: "doc.on.clipboard") { session.paste() }
        Toggle(session.isDisplay ? "Match This Screen" : "Fit to Screen",
               systemImage: "arrow.up.left.and.arrow.down.right", isOn: $fit)
        if session.isDisplay {
            Section("On the Mac") {
                Button("Spotlight", systemImage: "magnifyingglass") { session.sendShortcut(keyCode: 49, flags: KeyMap.command) }
                Button("Mission Control", systemImage: "rectangle.3.group") { session.sendShortcut(keyCode: 126, flags: KeyMap.control) }
                Button("Switch Apps", systemImage: "square.stack") { session.sendShortcut(keyCode: 48, flags: KeyMap.command) }
            }
        } else {
            Section("On the Mac") {
                Button("Close Window", systemImage: "xmark.rectangle") { session.sendShortcut(keyCode: 13, flags: KeyMap.command) }
            }
        }
        Toggle("Statistics", systemImage: "gauge.with.dots.needle.33percent", isOn: $showStats)
    }
}

/// A remote view in a window of its own (iPad: “Open in New Window”).
struct RemoteWindow: View {
    let target: RemoteTarget
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var session: RemoteSession?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session, let connection = session.connection {
                RemoteScreen(session: session, connection: connection) { dismissWindow(value: target) }
            }
        }
        .onAppear {
            if session == nil { session = MacStore.shared.connection(for: target.host).session(for: target) }
        }
    }
}
