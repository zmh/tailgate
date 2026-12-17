import SwiftUI
import TailgateCore

/// First launch: nothing to show until a Mac is added.
struct WelcomeView: View {
    @EnvironmentObject private var store: MacStore
    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 54, weight: .regular))
                .foregroundStyle(.white)
                .frame(width: 112, height: 112)
                .background(
                    LinearGradient(colors: [Color(red: 0.05, green: 0.30, blue: 0.95), Color(red: 0.10, green: 0.55, blue: 1.0),
                                            Color(red: 0.30, green: 0.86, blue: 0.98)],
                                   startPoint: .bottomLeading, endPoint: .topTrailing),
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: Color(red: 0.05, green: 0.3, blue: 0.95).opacity(0.3), radius: 22, y: 10)
                .padding(.bottom, 28)
            Text("Your Mac’s Windows,\non Your \(device)")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .padding(.bottom, 12)
            Text("Open any window, app or screen of a Mac on your tailnet, and use it from here.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
            Spacer()
            VStack(spacing: 14) {
                Button { store.isAddingMac = true } label: {
                    Text("Add a Mac").font(.headline).frame(maxWidth: 340).padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                Text("Turn on sharing in Tailgate on the Mac first.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Add a Mac by its Tailscale name or address.
struct AddMacSheet: View {
    @EnvironmentObject private var store: MacStore
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var checking = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var trimmed: String { MacStore.normalized(host) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name or address", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .focused($focused)
                        .onSubmit(add)
                        .onChange(of: host) { problem = nil }
                } footer: {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else {
                        Text("The Mac’s name in Tailscale, such as “mac-mini”, or its 100.x address. Both are listed in the Tailscale app.")
                    }
                }
                if problem != nil {
                    Section {
                        Button("Add Anyway") { finish() }
                    }
                }
            }
            .navigationTitle("Add Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if checking {
                        ProgressView()
                    } else {
                        Button("Add", systemImage: "checkmark", action: add).disabled(trimmed.isEmpty)
                    }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func add() {
        let name = trimmed
        guard !name.isEmpty, !checking else { return }
        checking = true
        Task {
            let found = await MacStore.isSharing(name)
            checking = false
            guard name == trimmed else { return }
            if found {
                finish()
            } else if !Tailnet.isConnected {
                problem = "Tailscale isn’t connected on this device. Turn it on in the Tailscale app."
            } else {
                problem = "Couldn’t find Tailgate on “\(name)”. Check the name, and that sharing is turned on in Tailgate on that Mac."
            }
        }
    }

    private func finish() {
        store.add(trimmed)
        dismiss()
    }
}

struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("fitToScreen") private var fit = UIDevice.current.userInterfaceIdiom == .pad
    @AppStorage("soundOnOpen") private var sound = false
    @AppStorage("clipboardFromMac") private var clipboard = true
    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Fit to Screen", isOn: $fit)
                } footer: {
                    Text("Resizes a window on the Mac to the shape of this \(device) while you view it. When off, windows keep their size and you can pinch to zoom.")
                }
                Section {
                    Toggle("Play Sound", isOn: $sound)
                } footer: {
                    Text("Start playing the Mac’s sound when you open a window.")
                }
                Section {
                    Toggle("Copy from Mac", isOn: $clipboard)
                } footer: {
                    Text("What you copy on the Mac while viewing it is ready to paste on this \(device). To paste the other way, choose Paste from the More menu.")
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
    }
}
