import SwiftUI
import TailgateCore

@main
struct TailgateApp: App {
    @StateObject private var store = MacStore.shared

    init() { Log.role = "ios" }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
        }
        // iPad: a remote window or screen in a window of its own.
        WindowGroup(for: RemoteTarget.self) { $target in
            if let target {
                RemoteWindow(target: target)
                    .environmentObject(store)
            }
        }
    }
}
