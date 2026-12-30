import BookqCore
import SwiftUI
import UIKit

/// Black laid over the whole app — shelf, reader and whatever sheet or alert
/// is on top of them — for rooms in which the darkest setting of the screen is
/// still too bright.
///
/// Touches go through it to the app, except while everybody is asleep: then
/// it takes them, and keeps taking them until every finger that woke the
/// screen has left it.
final class ShadeWindow: UIWindow {
    let vigil: Vigil
    private let root: ShadeRoot
    private var fingers: Set<UITouch> = []

    init(in scene: UIWindowScene, vigil: Vigil) {
        self.vigil = vigil
        root = ShadeRoot(vigil: vigil)
        super.init(windowScene: scene)
        rootViewController = root
        // Above the status bar and the alerts, which would otherwise stay as
        // bright as ever, and take the touch that is only to wake the screen.
        windowLevel = .alert + 1
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isMultipleTouchEnabled = true
        set(vigil.darkness, over: 0)
        vigil.darken = { [weak self] in self?.set($0, over: $1) }
        followSlider()
        isHidden = false
        followStatusBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ShadeWindow is created in code only")
    }

    /// The keys belong to the app below, touched or not.
    override var canBecomeKey: Bool { false }

    func set(_ darkness: Double, over seconds: TimeInterval) {
        settleTouches()
        UIView.animate(withDuration: seconds, delay: 0, options: .beginFromCurrentState) {
            self.root.view.alpha = darkness
        }
    }

    /// 「さらに暗く」 is moved in this window or in another. The shade watches
    /// the setting itself: SwiftUI, moments after a full screen of UIKit's
    /// took the shelf out of the window, stops updating the shelf and with it
    /// any `onChange` there.
    private func followSlider() {
        withObservationTracking {
            _ = vigil.shade
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.set(self.vigil.darkness, over: Vigil.adjusting)
                self.followSlider()
            }
        }
    }

    // MARK: - Touches

    /// The window itself, not the view in it: a view being animated is
    /// passed over, and the touch would reach the page below.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        isUserInteractionEnabled ? self : nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.formUnion(touches)
        vigil.touched()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.subtract(touches)
        settleTouches()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }

    private func settleTouches() {
        isUserInteractionEnabled = vigil.isAsleep || !fingers.isEmpty
    }

    // MARK: - Status bar

    /// The system asks the topmost window about the status bar and the home
    /// indicator, so what the app below wants has to be passed on.
    private func followStatusBar() {
        withObservationTracking {
            root.readWishes()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.updateStatusBar()
                self.root.setNeedsUpdateOfHomeIndicatorAutoHidden()
                self.followStatusBar()
            }
        }
    }

    private func updateStatusBar() {
        #if DEBUG
        if Self.uitestStatusBarFadeIsOff() { return root.setNeedsStatusBarAppearanceUpdate() }
        #endif
        // As long as the system takes where no window lies above the app's.
        UIView.animate(withDuration: 0.3) { self.root.setNeedsStatusBarAppearanceUpdate() }
    }

    #if DEBUG
    /// `-uitestNoStatusBarFade`: the first time the bar fades, UIKit adds
    /// animations of its own, and XCTest now and then waits for the end of one
    /// before every tap from then on.
    static func uitestStatusBarFadeIsOff() -> Bool {
        ProcessInfo.processInfo.arguments.contains("-uitestNoStatusBarFade")
    }
    #endif
}

/// The black itself, and the answers about the system's own bars.
private final class ShadeRoot: UIViewController {
    private let vigil: Vigil

    init(vigil: Vigil) {
        self.vigil = vigil
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ShadeRoot is created in code only")
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .black
        view.alpha = 0
        view.accessibilityElementsHidden = true
    }

    func readWishes() {
        _ = prefersStatusBarHidden
        _ = prefersHomeIndicatorAutoHidden
        _ = preferredStatusBarStyle
    }

    override var prefersStatusBarHidden: Bool {
        vigil.reader.map { !$0.chromeVisible } ?? vigil.hidesStatusBar
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        vigil.reader.map { !$0.chromeVisible } ?? vigil.hidesHomeIndicator
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let reader = vigil.reader, !reader.overviewPresented,
              reader.chromeColorScheme == .light else { return .lightContent }
        return .darkContent
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
}

extension View {
    /// `statusBarHidden`, and `persistentSystemOverlays` for the home
    /// indicator, for a full screen without a `ReaderSession`. The system
    /// only asks the topmost window, which cannot tell what is wanted below
    /// it.
    func statusBarHiddenUnderShade(_ hidden: Bool, homeIndicatorToo: Bool = false) -> some View {
        modifier(SystemBarsWish(statusBar: hidden, homeIndicator: homeIndicatorToo))
    }
}

private struct SystemBarsWish: ViewModifier {
    let statusBar: Bool
    let homeIndicator: Bool
    @Environment(Vigil.self) private var vigil: Vigil?

    func body(content: Content) -> some View {
        content
            .statusBarHidden(statusBar)
            .persistentSystemOverlays(homeIndicator ? .hidden : .automatic)
            .onChange(of: statusBar, initial: true) { vigil?.hidesStatusBar = statusBar }
            .onChange(of: homeIndicator, initial: true) { vigil?.hidesHomeIndicator = homeIndicator }
            .onDisappear {
                vigil?.hidesStatusBar = false
                vigil?.hidesHomeIndicator = false
            }
    }
}
