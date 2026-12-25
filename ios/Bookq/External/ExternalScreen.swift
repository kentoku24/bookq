import BookqCore
import UIKit

/// The book on a connected display, while the device in the hand turns the
/// pages. Without a book open the display mirrors the device as usual.
@MainActor
final class ExternalScreen {
    static let shared = ExternalScreen()

    private weak var reader: ReaderController?
    private var onChange: (() -> Void)?
    private weak var display: Display?
    private var screen: ExternalController? { display?.screen }
    private var registration: AnyObject?

    var isConnected: Bool { screen != nil }
    var size: CGSize? { screen?.pager?.bounds.size }

    static func configuration() -> UISceneConfiguration {
        let c = UISceneConfiguration(name: nil, sessionRole: .windowExternalDisplayNonInteractive)
        c.delegateClass = ExternalSceneDelegate.self
        return c
    }

    func begin(_ r: ReaderController, onChange: @escaping () -> Void) {
        reader = r
        self.onChange = onChange
        if #available(iOS 27.0, *) {
            registration = r.registerSceneAccessory(.externalNonInteractive(sceneConfiguration: Self.configuration()))
        }
        display?.show(r.session)
    }

    func end(_ r: ReaderController) {
        guard reader === r else { return }
        if #available(iOS 27.0, *), let registration = registration as? UISceneAccessoryRegistration {
            r.unregisterSceneAccessory(registration)
        }
        registration = nil
        reader = nil
        onChange = nil
        display?.show(nil)
    }

    func turned(forward: Bool) { screen?.pager?.follow(forward: forward) }
    func reset() { screen?.pager?.reset() }
    func follow(_ depth: Double) { screen?.pager?.current?.follow(depth) }
    func regroup() { screen?.pager?.regroup(now: true) }

    func connected(_ d: Display) {
        display = d
        d.show(reader?.session)
        onChange?()
    }

    fileprivate func resized(_ c: ExternalController) {
        if screen === c { onChange?() }
    }

    func disconnected(_ d: Display) {
        d.show(nil)
        guard display === d else { return }
        display = nil
        onChange?()
    }
}

final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    private var display: Display?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let d = Display(scene)
        display = d
        ExternalScreen.shared.connected(d)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if let display { ExternalScreen.shared.disconnected(display) }
        display = nil
    }
}

/// A connected display. The system mirrors the device on it for as long as the
/// app has no window there.
@MainActor
final class Display {
    private let scene: UIWindowScene
    private var window: UIWindow?
    var screen: ExternalController? { window?.rootViewController as? ExternalController }

    init(_ scene: UIWindowScene) { self.scene = scene }

    func show(_ session: ReadingSession?) {
        guard let session else {
            screen?.show(nil)
            window?.isHidden = true
            window?.windowScene = nil
            window = nil
            return
        }
        if window == nil { raise() }
        screen?.show(session)
    }

    private func raise() {
        let screen = scene.screen
        // Lettering needs every pixel the display has.
        if let best = screen.availableModes.max(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height }) {
            screen.currentMode = best
        }
        screen.overscanCompensation = .none
        let w = UIWindow(windowScene: scene)
        w.rootViewController = ExternalController()
        w.isHidden = false
        window = w
    }
}

final class ExternalController: UIViewController {
    private(set) var pager: PagerView?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.size != size else { return }
        size = view.bounds.size
        if pager != nil { ExternalScreen.shared.resized(self) }
    }
    private var size = CGSize.zero

    func show(_ session: ReadingSession?) {
        pager?.removeFromSuperview()
        pager = nil
        guard let session else { return }
        let p = PagerView(session: session, pictures: Pictures(originals: session.account.originals),
                          previews: session.account.previews, tone: .white)
        p.isUserInteractionEnabled = false
        p.frame = view.bounds
        p.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(p)
        pager = p
    }
}
