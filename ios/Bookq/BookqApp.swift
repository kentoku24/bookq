import SwiftUI

@main
struct BookqApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    /// Of all windows together: `.background` once none is on the screen.
    @Environment(\.scenePhase) private var scenePhase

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
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.courier?.comeForward()
            } else if phase == .background {
                model.courier?.leave()
            }
        }
    }
}

/// For what the system tells only here.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if let courier = AppModel.shared.courier {
            courier.woken(completionHandler)
        } else {
            completionHandler()
        }
    }
}
