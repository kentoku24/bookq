import SwiftUI

/// Phase router: onboarding → login / main tabs.
struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch model.phase {
            case .onboarding:
                ServerURLView()
            case .login:
                LoginView()
            case .ready:
                MainTabView()
            }
        }
        // web 'online' window-event equivalent — re-probe on foreground.
        // `model.foregrounded()` is the session keepalive: it exercises
        // the refresh token so a server restart's wiped refresh store
        // surfaces as sessionExpired → .login at resume, not dead pages,
        // and then pulls the reading position (single-flight).
        .onChange(of: scenePhase) { _, ph in
            // Pair presence / reconnect is driven here for both roles and
            // every screen (C6, C7, C8), not from PairedReaderView.
            model.scenePhaseChanged(ph)
            if ph == .active {
                model.online.foregrounded()
                model.foregrounded()
            } else if ph == .background {
                // Offline records are written off the main actor; one
                // still queued must land before the app can be ended.
                model.offline.flushPendingWrites()
            }
        }
    }
}
