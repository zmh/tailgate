import Combine
import SwiftUI
import TailgateCore

struct RootView: View {
    @EnvironmentObject private var store: MacStore

    var body: some View {
        Group {
            if let mac = store.selectedMac {
                MacBrowser(connection: store.connection(for: mac.host))
                    .id(mac.host)
            } else {
                WelcomeView()
            }
        }
        .sheet(isPresented: $store.isAddingMac) { AddMacSheet() }
    }
}

enum BrowserTab: Hashable { case windows, apps, search }

/// One Mac: its windows and screens, its applications, and search across both.
struct MacBrowser: View {
    @ObservedObject var connection: RemoteConnection
    @State private var tab = BrowserTab.windows
    @State private var search = ""
    @State private var presented: RemoteSession?
    @State private var refreshTick = Timer.publish(every: 6, on: .main, in: .common).autoconnect()

    var body: some View {
        TabView(selection: $tab) {
            Tab("Windows", systemImage: "macwindow.on.rectangle", value: .windows) {
                page { WindowsPage(connection: connection, tab: $tab, open: open) }
            }
            Tab("Applications", systemImage: "square.grid.2x2", value: .apps) {
                page { AppsPage(connection: connection, search: "", open: open) }
            }
            Tab(value: .search, role: .search) {
                page { SearchPage(connection: connection, search: search, open: open) }
                    .searchable(text: $search, prompt: "Windows and Applications")
            }
        }
        .fullScreenCover(item: $presented) { session in
            RemoteScreen(session: session, connection: connection) { presented = nil }
        }
        .onAppear { connection.connectIfNeeded() }
        .onChange(of: tab) { _, t in if t != .windows { loadApps() } }
        .onChange(of: connection.state) { _, st in if st == .connected && tab != .windows { loadApps() } }
        .onChange(of: connection.launched) { _, target in
            guard let target else { return }
            connection.launched = nil
            if presented == nil { open(target) }
        }
        .onReceive(refreshTick) { _ in
            if presented == nil && tab != .apps { connection.pollWindows() }
        }
        .alert("Couldn’t Open", isPresented: Binding(get: { connection.alert != nil }, set: { if !$0 { connection.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(connection.alert ?? "")
        }
    }

    private func open(_ target: RemoteTarget) { presented = connection.session(for: target) }
    private func loadApps() { if connection.state == .connected { connection.refreshApps() } }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        NavigationStack {
            ConnectionGate(connection: connection, content: content)
                .navigationTitle(connection.hostName)
                .modifier(MacToolbar(connection: connection))
        }
    }
}

/// Stands in for a page until the Mac is connected.
struct ConnectionGate<Content: View>: View {
    @ObservedObject var connection: RemoteConnection
    @ViewBuilder var content: Content

    var body: some View {
        switch connection.state {
        case .idle, .connecting:
            ProgressView("Connecting to \(connection.hostName)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Can’t Connect", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { connection.connect() }
                    .buttonStyle(.glassProminent)
            }
        case .connected:
            content
        }
    }
}

/// The Mac switcher and Settings, in every page's navigation bar.
struct MacToolbar: ViewModifier {
    @ObservedObject var connection: RemoteConnection
    @EnvironmentObject private var store: MacStore
    @State private var showSettings = false
    @State private var confirmRemove = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Macs", systemImage: "desktopcomputer") {
                        Picker("Mac", selection: $store.selection) {
                            ForEach(store.macs) { mac in
                                Text(mac.name).tag(Optional(mac.host))
                            }
                        }
                        Divider()
                        Button("Add Mac…", systemImage: "plus") { store.isAddingMac = true }
                        Button("Remove “\(connection.hostName)”", systemImage: "trash", role: .destructive) { confirmRemove = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsSheet() }
            .confirmationDialog("Remove “\(connection.hostName)”?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { store.remove(connection.host) }
            } message: {
                Text("You can add it again by its Tailscale name.")
            }
    }
}

// MARK: Windows

struct WindowsPage: View {
    @ObservedObject var connection: RemoteConnection
    @Binding var tab: BrowserTab
    var open: (RemoteTarget) -> Void

    var body: some View {
        if connection.windows.isEmpty && connection.displays.isEmpty && connection.isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if connection.windows.isEmpty && connection.displays.isEmpty {
            ContentUnavailableView {
                Label("No Windows", systemImage: "macwindow")
            } description: {
                Text("Nothing is open on \(connection.hostName) yet.")
            } actions: {
                Button("Browse Applications") { tab = .apps }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    if !connection.displays.isEmpty {
                        CardSection(title: connection.displays.count == 1 ? "Screen" : "Screens") {
                            Image(systemName: "display").font(.system(size: 13, weight: .medium))
                        } accessory: { EmptyView() } cards: {
                            ForEach(connection.displays) { d in
                                DisplayCard(display: d, target: RemoteTarget(host: connection.host, display: d),
                                            isOpen: connection.openWindowIDs.contains(d.id | DisplayInfo.portalTag), open: open)
                            }
                        }
                    }
                    WindowGroups(connection: connection, windows: connection.windows, open: open)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .refreshable {
                connection.refreshWindows()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }
}

/// Windows grouped under their apps.
struct WindowGroups: View {
    @ObservedObject var connection: RemoteConnection
    let windows: [WindowInfo]
    var open: (RemoteTarget) -> Void

    private var grouped: [(String, [WindowInfo])] {
        var order: [String] = []
        var map: [String: [WindowInfo]] = [:]
        for w in windows {
            if map[w.app] == nil { order.append(w.app) }
            map[w.app, default: []].append(w)
        }
        return order.map { ($0, map[$0]!) }
    }

    var body: some View {
        ForEach(grouped, id: \.0) { app, windows in
            CardSection(title: app) {
                IconImage(data: windows.first?.icon)
            } accessory: {
                if let bid = windows.first?.bundleID {
                    Button {
                        connection.launch(appID: bid, newWindow: true)
                    } label: {
                        if connection.launching.contains(bid) {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("New \(app) Window", systemImage: "plus")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 14, weight: .medium))
                        }
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 32, height: 28)
                }
            } cards: {
                ForEach(windows) { w in
                    WindowCard(window: w, target: RemoteTarget(host: connection.host, window: w),
                               isOpen: connection.openWindowIDs.contains(w.id), open: open)
                }
            }
        }
    }
}

/// A small heading over a grid of cards.
struct CardSection<Icon: View, Accessory: View, Cards: View>: View {
    let title: String
    @ViewBuilder var icon: Icon
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var cards: Cards
    @Environment(\.horizontalSizeClass) private var horizontalSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                icon.frame(width: 20, height: 20)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                accessory
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: horizontalSize == .regular ? 220 : 150, maximum: 320), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 12) {
                cards
            }
        }
    }
}

/// Decodes PNG or JPEG data once, off the main thread.
struct DataImage<Placeholder: View>: View {
    let data: Data?
    @ViewBuilder var placeholder: Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high)
            } else {
                placeholder
            }
        }
        .task(id: data) {
            guard let data else { image = nil; return }
            let decoded = await Task.detached(priority: .userInitiated) { UIImage(data: data)?.preparingForDisplay() }.value
            if !Task.isCancelled { image = decoded }
        }
    }
}

struct IconImage: View {
    let data: Data?
    var body: some View {
        DataImage(data: data) {
            Image(systemName: "app.dashed").resizable().foregroundStyle(.tertiary)
        }
    }
}

/// A small rounded label, as on the cards.
struct Chip: View {
    let text: String
    var tint: Color?

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill((tint ?? .primary).opacity(tint == nil ? 0.07 : 0.15)))
    }
}

/// The soft tile behind a window or screen, with its preview, name and chips.
struct PreviewCard<Fallback: View, Chips: View>: View {
    let name: String
    let thumbnail: Data?
    let target: RemoteTarget
    var open: (RemoteTarget) -> Void
    @ViewBuilder var fallback: Fallback
    @ViewBuilder var chips: Chips
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { open(target) } label: {
            VStack(alignment: .leading, spacing: 10) {
                DataImage(data: thumbnail) { Color.clear.overlay { fallback } }
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(thumbnail == nil ? 0 : 0.16), radius: 5, y: 2)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 10, contentMode: .fit)
                VStack(alignment: .leading, spacing: 6) {
                    Text(name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) { chips }
                }
                .padding(.horizontal, 2)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.app") { open(target) }
            if supportsMultipleWindows {
                Button("Open in New Window", systemImage: "macwindow.badge.plus") { openWindow(value: target) }
            }
        }
    }
}

struct WindowCard: View {
    let window: WindowInfo
    let target: RemoteTarget
    let isOpen: Bool
    var open: (RemoteTarget) -> Void

    var body: some View {
        PreviewCard(name: window.title.isEmpty ? window.app : window.title, thumbnail: window.thumbnail, target: target, open: open) {
            IconImage(data: window.icon).frame(width: 48, height: 48)
        } chips: {
            if isOpen { Chip(text: "Open", tint: .accentColor) }
            Chip(text: "\(points(window.width)) × \(points(window.height))")
            if !window.onScreen { Chip(text: "Hidden") }
        }
    }
}

struct DisplayCard: View {
    let display: DisplayInfo
    let target: RemoteTarget
    let isOpen: Bool
    var open: (RemoteTarget) -> Void

    var body: some View {
        PreviewCard(name: display.name, thumbnail: display.thumbnail, target: target, open: open) {
            Image(systemName: display.isStage ? "rectangle.dashed" : "display")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)
        } chips: {
            if isOpen { Chip(text: "Open", tint: .accentColor) }
            Chip(text: "\(points(display.width)) × \(points(display.height))")
            if display.isMain { Chip(text: "Main") }
        }
    }
}

// MARK: Applications

/// The Mac's applications, laid out like a Home Screen.
struct AppsPage: View {
    @ObservedObject var connection: RemoteConnection
    let search: String
    var open: (RemoteTarget) -> Void

    var body: some View {
        if connection.apps.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { connection.refreshApps() }
        } else {
            ScrollView {
                AppGrid(connection: connection, apps: connection.apps)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .refreshable {
                connection.refreshApps()
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }
}

struct AppGrid: View {
    @ObservedObject var connection: RemoteConnection
    let apps: [AppInfo]
    @Environment(\.horizontalSizeClass) private var horizontalSize

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: horizontalSize == .regular ? 104 : 78, maximum: 130), spacing: 8, alignment: .top)], spacing: 10) {
            ForEach(apps) { app in
                AppTile(app: app, isLaunching: connection.launching.contains(app.id)) {
                    connection.launch(appID: app.id, newWindow: app.running)
                }
                .contextMenu {
                    Button("Open", systemImage: "arrow.up.forward.app") { connection.launch(appID: app.id, newWindow: false) }
                    Button("New Window", systemImage: "plus.rectangle.on.rectangle") { connection.launch(appID: app.id, newWindow: true) }
                }
            }
        }
    }
}

struct AppTile: View {
    let app: AppInfo
    let isLaunching: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    IconImage(data: app.icon)
                        .frame(width: 62, height: 62)
                        .opacity(isLaunching ? 0.4 : 1)
                    if isLaunching { ProgressView() }
                }
                Text(app.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .top)
                Circle()
                    .fill(.secondary)
                    .frame(width: 4, height: 4)
                    .opacity(app.running ? 1 : 0)
            }
            .padding(.vertical, 6)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(isLaunching)
        .accessibilityLabel(app.running ? "\(app.name), running" : app.name)
    }
}

// MARK: Search

struct SearchPage: View {
    @ObservedObject var connection: RemoteConnection
    let search: String
    var open: (RemoteTarget) -> Void

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    private var windows: [WindowInfo] {
        connection.windows.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.app.localizedCaseInsensitiveContains(query) }
    }

    private var apps: [AppInfo] {
        connection.apps.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        if query.isEmpty {
            ContentUnavailableView("Search \(connection.hostName)", systemImage: "magnifyingglass",
                                   description: Text("Find an open window, or an application to open."))
        } else if windows.isEmpty && apps.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    WindowGroups(connection: connection, windows: windows, open: open)
                    if !apps.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Applications")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                            AppGrid(connection: connection, apps: apps)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }
}

/// A size from the Mac as a whole number. The value comes off the network, so it is bounded before
/// it becomes an `Int` (which traps out of range).
private func points(_ v: Double) -> Int { Int(max(0, min(v, 100_000))) }
