import Combine
import SwiftUI
import TailgateCore

/// The main window: one Mac at a time, chosen from the picker in the title bar, with its windows
/// and applications as tabs beside it.
public struct BrowserView: View {
    @EnvironmentObject var model: ViewerModel
    @State private var newHost = ""

    public init() {}

    public var body: some View {
        Group {
            if let sel = model.selection {
                WindowBrowser(connection: model.connection(for: sel))
                    .id(sel)
            } else {
                ContentUnavailableView {
                    Label(model.tailscaleMissing ? "Tailscale Isn’t Running" : "No Mac Selected",
                          systemImage: model.tailscaleMissing ? "exclamationmark.triangle" : "macwindow.on.rectangle")
                } description: {
                    Text(model.tailscaleMissing
                         ? "Start Tailscale on this Mac, or add a Mac by name or address."
                         : "Choose a Mac in the title bar to see the windows it can share.")
                } actions: {
                    Button("Add Mac…") { model.isAddingHost = true }
                }
                .navigationTitle("Tailgate")
                .modifier(HiddenTitle())
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        HostPicker(title: "Choose a Mac", subtitle: model.isRefreshing ? "Looking…" : "")
                    }
                }
            }
        }
        .background { hostShortcuts }
        .sheet(isPresented: $model.isAddingHost) {
            AddHostSheet(host: $newHost) {
                model.addManualHost(newHost)
                newHost = ""
                model.isAddingHost = false
            } cancel: {
                model.isAddingHost = false
            }
        }
        .onAppear { model.start() }
    }

    /// ⌘1…⌘9 jump straight to a Mac, in the picker's order.
    private var hostShortcuts: some View {
        ForEach(Array(model.hostEntries.prefix(9).enumerated()), id: \.element.id) { i, entry in
            Button("") { model.selection = entry.id }
                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

/// One Mac in the picker.
struct HostEntry: Identifiable, Equatable {
    let id: String
    let name: String
    /// Why it can't be opened ("Offline", "Not sharing"); nil when it can.
    let status: String?
    let manual: Bool
}

extension ViewerModel {
    var hostEntries: [HostEntry] {
        peers.map { p in
            let status: String? = !p.online ? "Offline"
                : reachable.contains(p.ip) || isRefreshing ? nil : "Not sharing"
            return HostEntry(id: p.ip, name: p.isSelf ? "\(p.name) (This Mac)" : p.name, status: status, manual: false)
        } + manualHosts.map { HostEntry(id: $0, name: $0, status: nil, manual: true) }
    }
}

/// The title-bar control naming the Mac on show; click it for the list of Macs.
struct HostPicker: View {
    @EnvironmentObject var model: ViewerModel
    let title: String
    let subtitle: String
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                // One line: a toolbar control is too short for a name with a caption under it.
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .help("Choose a Mac")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            HostPickerList { open = false }
                .environmentObject(model)
        }
    }
}

struct HostPickerList: View {
    @EnvironmentObject var model: ViewerModel
    var dismiss: () -> Void
    @State private var filter = ""
    @State private var highlighted: String?
    @FocusState private var filterFocused: Bool

    private static let newID = "+new", addID = "+add", refreshID = "+refresh"

    private func matches(manual: Bool) -> [HostEntry] {
        model.hostEntries.filter {
            $0.manual == manual
                && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || $0.id.contains(filter))
        }
    }

    /// What the filter text would add, when it names no Mac already listed.
    private var newHost: String? {
        let t = filter.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty,
              !model.hostEntries.contains(where: { $0.name.caseInsensitiveCompare(t) == .orderedSame || $0.id == t })
        else { return nil }
        return t
    }

    private var keyboardOrder: [String] {
        (matches(manual: false) + matches(manual: true)).map(\.id) + (newHost == nil ? [] : [Self.newID])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                TextField("Filter or add…", text: $filter)
                    .textFieldStyle(.plain)
                    .focused($filterFocused)
                    .onSubmit { activate(highlighted ?? keyboardOrder.first) }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if model.tailscaleMissing {
                        header("Tailscale isn’t running", symbol: "exclamationmark.triangle")
                    }
                    section("Tailnet", symbol: "network", entries: matches(manual: false))
                    section("Added by You", symbol: "link", entries: matches(manual: true))
                    if let newHost {
                        PickerRow(symbol: "plus", title: "Connect to “\(newHost)”", trailing: "↩",
                                  highlighted: highlighted == Self.newID) { activate(Self.newID) }
                            .onHover { if $0 { highlighted = Self.newID } }
                    } else if keyboardOrder.isEmpty {
                        Text(filter.isEmpty ? "No Macs found" : "No matches")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            VStack(spacing: 1) {
                PickerRow(symbol: "plus.rectangle.on.rectangle", title: "Add Mac…",
                          highlighted: highlighted == Self.addID) {
                    dismiss()
                    model.isAddingHost = true
                }
                .onHover { if $0 { highlighted = Self.addID } }
                PickerRow(symbol: "arrow.clockwise", title: model.isRefreshing ? "Looking for Macs…" : "Refresh",
                          highlighted: highlighted == Self.refreshID) { model.refresh() }
                    .onHover { if $0 { highlighted = Self.refreshID } }
            }
            .padding(6)
        }
        .frame(width: 280)
        .onAppear {
            filterFocused = true
            highlighted = model.selection
        }
        .onChange(of: filter) { _, _ in highlighted = keyboardOrder.first }
    }

    @ViewBuilder private func section(_ title: String, symbol: String, entries: [HostEntry]) -> some View {
        if !entries.isEmpty {
            header(title, symbol: symbol)
            ForEach(entries) { e in
                let index = model.hostEntries.firstIndex(of: e) ?? 99
                PickerRow(symbol: model.selection == e.id ? "checkmark" : nil,
                          title: e.name,
                          trailing: e.status ?? (index < 9 ? "⌘\(index + 1)" : nil),
                          dimmed: e.status != nil,
                          highlighted: highlighted == e.id) { activate(e.id) }
                    .onHover { if $0 { highlighted = e.id } }
                    .contextMenu {
                        if e.manual {
                            Button("Remove", role: .destructive) { model.removeManualHost(e.id) }
                        }
                    }
            }
        }
    }

    private func header(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium)).frame(width: 14)
            Text(title).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.top, 7)
        .padding(.bottom, 3)
    }

    private func move(_ delta: Int) {
        let order = keyboardOrder
        guard !order.isEmpty else { return }
        let i = highlighted.flatMap { order.firstIndex(of: $0) }
        highlighted = order[((i ?? (delta > 0 ? -1 : 0)) + delta + order.count) % order.count]
    }

    private func activate(_ id: String?) {
        guard let id else { return }
        if id == Self.newID {
            if let newHost { model.addManualHost(newHost) }
        } else {
            model.selection = id
        }
        dismiss()
    }
}

/// A menu-like row: optional leading symbol, title, right-aligned hint; filled when highlighted.
struct PickerRow: View {
    var symbol: String?
    let title: String
    var trailing: String?
    var dimmed = false
    let highlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Group {
                    if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) } else { Color.clear }
                }
                .frame(width: 14, height: 14)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                if let trailing {
                    Text(trailing)
                        .font(.callout)
                        .foregroundStyle(highlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
                }
            }
            .foregroundStyle(highlighted ? AnyShapeStyle(.white) : dimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(highlighted ? Color.accentColor : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Capsule tabs for the title bar.
struct PillTabs: View {
    @Binding var mode: BrowserMode
    var counts: [BrowserMode: Int] = [:]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(BrowserMode.allCases) { m in
                Button { mode = m } label: {
                    HStack(spacing: 6) {
                        Image(systemName: m.symbol).font(.system(size: 11, weight: .medium))
                        Text(m.rawValue).font(.system(size: 12.5, weight: mode == m ? .semibold : .regular))
                        if let n = counts[m], n > 0 {
                            Text("\(n)")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(mode == m ? .primary : .secondary)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(Capsule().fill(Color.primary.opacity(mode == m ? 0.1 : 0)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Show \(m.rawValue.lowercased())")
            }
        }
        .padding(.horizontal, 3)
        .animation(.easeOut(duration: 0.12), value: mode)
    }
}

/// A small rounded label, as on the cards.
struct Chip: View {
    let text: String
    var tint: Color?

    var body: some View {
        Text(text)
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill((tint ?? .primary).opacity(tint == nil ? 0.07 : 0.14)))
    }
}

/// The soft rounded tile behind a window or display.
struct CardBackground: View {
    let hovering: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.085 : 0.04))
    }
}

struct AddHostSheet: View {
    @Binding var host: String
    var add: () -> Void
    var cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to a Mac").font(.headline)
            Text("Enter a MagicDNS name or Tailscale IP address of a Mac running Tailgate.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("mac-mini or 100.x.y.z", text: $host)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Connect", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

enum BrowserMode: String, CaseIterable, Identifiable {
    case windows = "Windows", apps = "Applications"
    var id: String { rawValue }
    var symbol: String { self == .windows ? "macwindow.on.rectangle" : "square.grid.3x3" }
}

struct WindowBrowser: View {
    @ObservedObject var connection: HostConnection
    @State private var search = ""
    @AppStorage("browserMode") private var mode: BrowserMode = .windows
    @State private var refreshTick = Timer.publish(every: 6, on: .main, in: .common).autoconnect()

    private var filtered: [WindowInfo] {
        guard !search.isEmpty else { return connection.windows }
        return connection.windows.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.app.localizedCaseInsensitiveContains(search)
        }
    }

    private var grouped: [(String, [WindowInfo])] {
        var order: [String] = []
        var map: [String: [WindowInfo]] = [:]
        for w in filtered {
            if map[w.app] == nil { order.append(w.app) }
            map[w.app, default: []].append(w)
        }
        return order.map { ($0, map[$0]!) }
    }

    var body: some View {
        content
            .navigationTitle(connection.hostName)
            .modifier(HiddenTitle())
            .searchable(text: $search, placement: .toolbar, prompt: mode == .windows ? "Search Windows" : "Search Applications")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    HostPicker(title: connection.hostName, subtitle: subtitle)
                }
                ToolbarItem(placement: .navigation) {
                    PillTabs(mode: $mode, counts: connection.state == .connected
                             ? [.windows: connection.windows.count, .apps: connection.apps.count] : [:])
                }
                ToolbarItem {
                    Button {
                        mode == .windows ? connection.refreshWindows() : connection.refreshApps()
                    } label: { Label("Reload", systemImage: "arrow.clockwise") }
                        .disabled(connection.state != .connected)
                        .help("Reload")
                }
            }
            .onChange(of: mode) { _, m in if m == .apps { connection.refreshApps() } }
            .onChange(of: connection.state) { _, st in if st == .connected && mode == .apps { connection.refreshApps() } }
            .onAppear { connection.connectIfNeeded() }
            .onReceive(refreshTick) { _ in
                // Nothing to keep fresh while the app is in the background.
                if NSApp.isActive { connection.pollWindows() }
            }
            .alert("Couldn’t Open", isPresented: Binding(get: { connection.alert != nil },
                                                               set: { if !$0 { connection.alert = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(connection.alert ?? "")
            }
    }

    /// Shown beside the Mac's name while there is something to say.
    private var subtitle: String {
        switch connection.state {
        case .connected: return ""
        case .connecting, .idle: return "Connecting…"
        case .failed: return "Not connected"
        }
    }

    @ViewBuilder private var content: some View {
        switch connection.state {
        case .idle, .connecting:
            ProgressView("Connecting to \(connection.hostName)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Can't Connect", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { connection.connect() }
            }
        case .connected where mode == .apps:
            AppLauncher(connection: connection, search: search)
        case .connected:
            if connection.windows.isEmpty && connection.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                if search.isEmpty {
                    ContentUnavailableView {
                        Label("No Windows", systemImage: "macwindow")
                    } description: {
                        Text("Nothing is open on \(connection.hostName) yet.")
                    } actions: {
                        Button("Browse Applications") { mode = .apps }
                        Button("New Finder Window") { connection.launch(appID: "com.apple.finder", newWindow: true) }
                    }
                } else {
                    ContentUnavailableView.search(text: search)
                }
            } else {
                grid
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26, pinnedViews: []) {
                if search.isEmpty && !connection.displays.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(title: "Displays") {
                            Image(systemName: "display").font(.system(size: 12, weight: .medium))
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 310), spacing: 10, alignment: .top)],
                                  alignment: .leading, spacing: 10) {
                            ForEach(connection.displays) { d in
                                DisplayCard(display: d,
                                            isOpen: connection.openWindowIDs.contains(d.id | DisplayInfo.portalTag)) {
                                    connection.open(display: d)
                                } openAsSpace: {
                                    connection.open(display: d, asSpace: true)
                                }
                            }
                        }
                    }
                }
                ForEach(grouped, id: \.0) { app, windows in
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(title: app) {
                            AppIcon(data: windows.first?.icon)
                        } accessory: {
                            if let bid = windows.first?.bundleID {
                                Button {
                                    connection.launch(appID: bid, newWindow: true)
                                } label: {
                                    if connection.launching.contains(bid) {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("New Window", systemImage: "plus")
                                    }
                                }
                                .buttonStyle(.borderless)
                                .labelStyle(.iconOnly)
                                .help("Open a new \(app) window on this Mac")
                            }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 310), spacing: 10, alignment: .top)],
                                  alignment: .leading, spacing: 10) {
                            ForEach(windows) { w in
                                WindowCard(window: w, isOpen: connection.openWindowIDs.contains(w.id)) {
                                    connection.open(w)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 22)
        }
    }
}

/// Small grey heading above a group of cards.
struct SectionHeader<Icon: View, Accessory: View>: View {
    let title: String
    @ViewBuilder var icon: Icon
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 7) {
            icon.frame(width: 16, height: 16)
            Text(title).font(.system(size: 12, weight: .medium))
            accessory
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 10)
    }
}

extension SectionHeader where Accessory == EmptyView {
    init(title: String, @ViewBuilder icon: () -> Icon) {
        self.init(title: title, icon: icon) { EmptyView() }
    }
}

struct AppIcon: View {
    let data: Data?
    var body: some View {
        if let data, let img = NSImage(data: data) {
            Image(nsImage: img).resizable().interpolation(.high)
        } else {
            Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
        }
    }
}

struct WindowCard: View {
    let window: WindowInfo
    let isOpen: Bool
    let action: () -> Void
    @State private var hovering = false

    private var name: String { window.title.isEmpty ? window.app : window.title }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                ZStack {
                    if let t = window.thumbnail, let img = NSImage(data: t) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
                    } else {
                        AppIcon(data: window.icon).frame(width: 44, height: 44)
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 10, contentMode: .fit)
                VStack(alignment: .leading, spacing: 5) {
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        if isOpen { Chip(text: "Open", tint: .accentColor) }
                        Chip(text: "\(Int(window.width)) × \(Int(window.height))")
                        if !window.onScreen { Chip(text: "Hidden") }
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(10)
            .background(CardBackground(hovering: hovering))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(isOpen ? "Show “\(name)”" : "Open “\(name)” on this Mac")
    }
}

/// Launchpad-style grid of the host's installed apps.
struct AppLauncher: View {
    @ObservedObject var connection: HostConnection
    let search: String

    private var filtered: [AppInfo] {
        guard !search.isEmpty else { return connection.apps }
        return connection.apps.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        if connection.apps.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filtered.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 130), spacing: 16)], spacing: 22) {
                    ForEach(filtered) { app in
                        AppTile(app: app, isLaunching: connection.launching.contains(app.id)) {
                            connection.launch(appID: app.id, newWindow: app.running)
                        }
                        .contextMenu {
                            Button("Open") { connection.launch(appID: app.id, newWindow: false) }
                            Button("New Window") { connection.launch(appID: app.id, newWindow: true) }
                        }
                    }
                }
                .padding(24)
            }
        }
    }
}

struct AppTile: View {
    let app: AppInfo
    let isLaunching: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    AppIcon(data: app.icon)
                        .frame(width: 64, height: 64)
                        .opacity(isLaunching ? 0.45 : 1)
                    if isLaunching { ProgressView().controlSize(.regular) }
                }
                Text(app.name)
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                Circle()
                    .fill(.secondary)
                    .frame(width: 4, height: 4)
                    .opacity(app.running ? 1 : 0)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.07 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(app.running ? "Open a new \(app.name) window on this Mac" : "Open \(app.name) on this Mac")
        .disabled(isLaunching)
    }
}

struct DisplayCard: View {
    let display: DisplayInfo
    let isOpen: Bool
    let action: () -> Void
    let openAsSpace: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                ZStack {
                    if let t = display.thumbnail, let img = NSImage(data: t) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
                    } else {
                        Image(systemName: display.isStage ? "rectangle.dashed" : "display")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 10, contentMode: .fit)
                VStack(alignment: .leading, spacing: 5) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        if isOpen { Chip(text: "Open", tint: .accentColor) }
                        Chip(text: "\(Int(display.width)) × \(Int(display.height))")
                        if display.isMain { Chip(text: "Main") }
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(10)
            .background(CardBackground(hovering: hovering))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Show “\(display.name)”" : "View and control the whole “\(display.name)” screen")
        .contextMenu {
            Button("Open in a Window", action: action)
            Button("Open as a Space", action: openAsSpace)
        }
        .overlay(alignment: .topTrailing) {
            Button(action: openAsSpace) {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(16)
            .opacity(hovering ? 1 : 0)
            .help("Open as a Space: swipe between this Mac’s desktops and “\(display.name)”")
        }
        // Tracked around the card and the button on it together. On the card alone, moving onto the
        // button counted as leaving the card, which hid the button, which put the pointer back on the card.
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// The title bar shows the Mac picker instead of a window title. macOS 15+.
struct HiddenTitle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: .title)
        } else {
            content
        }
    }
}
