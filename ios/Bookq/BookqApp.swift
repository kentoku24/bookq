import SwiftUI

@main
struct BookqApp: App {
    @StateObject private var model = AppModel()

    init() {
        // Opt-in measurement (`-perfMonitor`); nil — and nothing runs — otherwise.
        PerfMonitor.shared?.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.progress)
                .environment(model.offline)
                .environmentObject(model.visibility)
                .environmentObject(model.search)
                .environmentObject(model.pair)
                .environmentObject(model.external)
                .environmentObject(model.online)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onOpenURL { model.handleDeepLink($0) }
                // The shelf's shaders compile while the tree loads.
                .task { if model.config.shelfEnabled { ShelfGPU.shared.prepare() } }
        }
    }
}
