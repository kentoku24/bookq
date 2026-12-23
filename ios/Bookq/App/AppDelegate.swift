import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if session.role == .windowExternalDisplayNonInteractive { return ExternalScreen.configuration() }
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let done = completionHandler
        Courier.shared.woken { done() }
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var shade: ShadeWindow?
    private var root: RootController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let w = MainWindow(windowScene: scene)
        w.overrideUserInterfaceStyle = .dark
        w.tintColor = .words
        w.backgroundColor = .ink
        let r = RootController()
        w.rootViewController = r
        w.makeKeyAndVisible()
        window = w
        root = r
        let s = ShadeWindow(windowScene: scene, over: r)
        shade = s
        r.vigil.shade = s
        w.vigil = r.vigil
    }

    func sceneWillEnterForeground(_ scene: UIScene) { root?.comeForward() }
    func sceneDidEnterBackground(_ scene: UIScene) { root?.leave() }
}

/// Sees every touch first, wherever it lands. When the screen had gone dark
/// for want of any, the touch that wakes it does nothing else.
final class MainWindow: UIWindow {
    weak var vigil: Vigil?
    private var onlyWaking = false

    override func sendEvent(_ event: UIEvent) {
        if event.type == .touches, let touches = event.allTouches {
            if touches.contains(where: { $0.phase == .began }), vigil?.touched() == true { onlyWaking = true }
            if onlyWaking {
                if touches.allSatisfy({ $0.phase == .ended || $0.phase == .cancelled }) { onlyWaking = false }
                return
            }
        }
        super.sendEvent(event)
    }
}

/// Darkness laid over everything, for screens that do not go dark enough.
final class ShadeWindow: UIWindow {
    private final class Root: UIViewController {
        weak var below: UIViewController?
        override func loadView() {
            view = UIView()
            view.backgroundColor = .black
            view.alpha = 0
            view.accessibilityElementsHidden = true
        }
        // The system asks the topmost window about these.
        override var childForStatusBarHidden: UIViewController? { nil }
        override var prefersStatusBarHidden: Bool { (below as? RootController)?.reader != nil }
        override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
        override var prefersHomeIndicatorAutoHidden: Bool {
            (below as? RootController)?.reader?.prefersHomeIndicatorAutoHidden ?? false
        }
        override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    }

    private let root = Root()

    init(windowScene: UIWindowScene, over below: UIViewController) {
        super.init(windowScene: windowScene)
        root.below = below
        rootViewController = root
        windowLevel = .statusBar + 1
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isHidden = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ darkness: CGFloat, over seconds: Double) {
        UIView.animate(withDuration: seconds, delay: 0, options: [.beginFromCurrentState]) { self.root.view.alpha = darkness }
    }

    func update() {
        root.setNeedsStatusBarAppearanceUpdate()
        root.setNeedsUpdateOfHomeIndicatorAutoHidden()
    }
}

/// Watches whether anyone is still reading.
///
/// While pages turn, the screen stays on however long a page takes. When
/// nothing has happened for a while the reader has probably fallen asleep:
/// the screen darkens and may switch itself off.
@MainActor
final class Vigil {
    weak var shade: ShadeWindow? { didSet { apply(0) } }
    private var timer: Task<Void, Never>?
    private(set) var isAsleep = false
    private var isReading = false
    private let patience: Double = {
        let s = UserDefaults.standard.double(forKey: "idleSeconds")
        return s > 0 ? s : 300
    }()

    init() {
        Preferences.shared.changed.listen(self) { [weak self] in self?.apply(0.1) }
    }

    /// True when the touch only woke the screen.
    func touched() -> Bool {
        guard isReading else { return false }
        let woke = isAsleep
        isAsleep = false
        if woke { apply(0.25) }
        watch()
        return woke
    }

    func reading(_ on: Bool) {
        isReading = on
        isAsleep = false
        apply(0.25)
        on ? watch() : stop()
    }

    private func watch() {
        UIApplication.shared.isIdleTimerDisabled = true
        timer?.cancel()
        timer = Task { [weak self, patience] in
            try? await Task.sleep(for: .seconds(patience))
            guard !Task.isCancelled, let self else { return }
            isAsleep = true
            apply(4)
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func stop() {
        timer?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func apply(_ seconds: Double) {
        let base = Preferences.shared.shade * 0.7
        shade?.set(isAsleep ? max(0.86, base) : base, over: seconds)
    }
}
