import BookqCore
import UIKit

/// The book on a connected display, while the device in the hand turns the
/// pages. Without a book open the display mirrors the device as usual.
@MainActor
final class ExternalScreen {
    static let shared = ExternalScreen()

    private weak var reader: ReaderController?
    private var onChange: (() -> Void)?
    private weak var screen: ExternalController?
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
        screen?.show(r.session)
    }

    func end(_ r: ReaderController) {
        guard reader === r else { return }
        if #available(iOS 27.0, *), let registration = registration as? UISceneAccessoryRegistration {
            r.unregisterSceneAccessory(registration)
        }
        registration = nil
        reader = nil
        onChange = nil
        screen?.show(nil)
    }

    func turned(forward: Bool) { screen?.pager?.follow(forward: forward) }
    func reset() { screen?.pager?.reset() }
    func follow(_ depth: Double) { screen?.pager?.current?.follow(depth) }
    func regroup() { screen?.pager?.regroup(now: true) }

    fileprivate func connected(_ c: ExternalController) {
        screen = c
        c.show(reader?.session)
        onChange?()
    }

    fileprivate func resized(_ c: ExternalController) {
        if screen === c { onChange?() }
    }

    fileprivate func disconnected(_ c: ExternalController?) {
        guard screen === c else { return }
        screen = nil
        onChange?()
    }
}

final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let screen = scene.screen
        // Lettering needs every pixel the display has.
        if let best = screen.availableModes.max(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height }) {
            screen.currentMode = best
        }
        screen.overscanCompensation = .none
        let w = UIWindow(windowScene: scene)
        let c = ExternalController()
        w.rootViewController = c
        w.isHidden = false
        window = w
        ExternalScreen.shared.connected(c)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalScreen.shared.disconnected(window?.rootViewController as? ExternalController)
        window = nil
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
