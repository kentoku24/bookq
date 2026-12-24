import BookqCore
import SwiftUI
import UIKit

/// The shelf, with the open book in front of it.
@MainActor
final class RootController: UIViewController, ReaderHost {
    let vigil = Vigil()
    private(set) var reader: ReaderController?
    private var account: Account?
    private var shelf: ShelfController?
    private var connect: UIViewController?
    private let veil = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .ink
        veil.backgroundColor = .ink
        veil.isUserInteractionEnabled = false
        veil.alpha = 0
        start()
    }

    override var childForStatusBarHidden: UIViewController? { reader }
    override var childForHomeIndicatorAutoHidden: UIViewController? { reader }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    private func start() {
        let arguments = UserDefaults.standard
        // Not what an earlier version may have stored under the same name.
        let given = arguments.volatileDomain(forName: UserDefaults.argumentDomain)["serverURL"] as? String
        #if DEBUG
        if let s = given.flatMap(Preferences.serverURL) { Preferences.shared.server = s }
        if ProcessInfo.processInfo.arguments.contains("-uitestReset") {
            try? FileManager.default.removeItem(at: .applicationSupportDirectory.appending(path: "accounts"))
            let keep = Preferences.shared.server
            if let id = Bundle.main.bundleIdentifier { arguments.removePersistentDomain(forName: id) }
            Preferences.shared.server = keep
        }
        #else
        if ProcessInfo.processInfo.arguments.contains("-perfMonitor"),
           let s = given.flatMap(Preferences.serverURL) { Preferences.shared.server = s }
        #endif
        if Preferences.shared.server == nil { Preferences.shared.server = Leftovers.address(in: arguments) }
        Task.detached(priority: .utility) {
            Leftovers.clear(.standard, documents: .documentsDirectory, support: .applicationSupportDirectory)
        }
        guard let server = Preferences.shared.server else { return showConnect() }
        let c = Credentials(server: server)
        #if DEBUG
        if let t = arguments.string(forKey: "testToken") { c.use(testToken: t) }
        #endif
        enter(c)
    }

    // MARK: Accounts

    private func enter(_ credentials: Credentials) {
        leaveAccount()
        let a = Account(credentials: credentials)
        account = a
        credentials.onExpired = { [weak self] in self?.askToSignIn() }

        let s = ShelfController(account: a)
        s.onOpen = { [weak self] work, spot in self?.open(work, spot) }
        s.onSettings = { [weak self] in self?.showSettings() }
        s.onSignIn = { [weak self] in self?.signInAgain() }
        shelf = s
        addChild(s)
        s.view.frame = view.bounds
        s.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(s.view)
        s.didMove(toParent: self)
        veil.frame = view.bounds
        veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(veil)

        // The book that was open is open again, before anything is asked of
        // the network.
        if let o = a.open, o.reading, let work = a.openWork, work.index(of: o.spot.book) != nil {
            show(ReadingSession(account: a, work: work, spot: o.spot, back: o.back, stamp: o.stamp), animated: false)
            reader?.reminds = o.stamp > 0 && Clock.stamp() - o.stamp > Self.while_ * 1000
        }
        Task {
            await a.sync.pull()
            await a.library.refresh()
            await a.sync.flush()
        }
    }

    private func leaveAccount() {
        if let reader { remove(reader) }
        reader = nil
        vigil.reading(false)
        if let shelf {
            shelf.willMove(toParent: nil)
            shelf.view.removeFromSuperview()
            shelf.removeFromParent()
        }
        shelf = nil
        account?.close()
        account = nil
        veil.alpha = 0
    }

    private func showConnect() {
        leaveAccount()
        let c = UIHostingController(rootView: ConnectView { [weak self] credentials in
            Preferences.shared.server = credentials.server
            self?.connect?.willMove(toParent: nil)
            self?.connect?.view.removeFromSuperview()
            self?.connect?.removeFromParent()
            self?.connect = nil
            self?.enter(credentials)
        })
        connect = c
        addChild(c)
        c.view.frame = view.bounds
        c.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        c.view.backgroundColor = .ink
        view.addSubview(c.view)
        c.didMove(toParent: self)
    }

    /// The server wants a new sign-in. What is on the device can still be
    /// read, so this waits until the reader looks up from the book.
    private func askToSignIn() { shelf?.needsSignIn = true }

    private func signInAgain() {
        guard let account else { return }
        Task {
            do {
                try await account.credentials.signIn()
                // It may be someone else now.
                enter(account.credentials)
            } catch Credentials.Failure.cancelled {
            } catch {
                let words = (error as? Credentials.Failure)?.errorDescription
                    ?? "つながりませんでした。Tailscale がオンになっているかを確かめてください。"
                let a = UIAlertController(title: "サインインできませんでした", message: words, preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "OK", style: .default))
                present(a, animated: true)
            }
        }
    }

    private func showSettings() {
        guard let account else { return }
        let v = SettingsView(account: account) { [weak self] in
            self?.dismiss(animated: true)
            account.credentials.signOut()
            Preferences.shared.server = nil
            self?.showConnect()
        }
        let h = UIHostingController(rootView: v)
        h.overrideUserInterfaceStyle = .dark
        present(h, animated: true)
    }

    // MARK: The open book

    func open(_ work: Work, _ spot: Spot) {
        guard let account, reader == nil else { return }
        show(ReadingSession(account: account, work: work, spot: spot), animated: true)
    }

    private func show(_ session: ReadingSession, animated: Bool) {
        let r = ReaderController(session: session)
        r.host = self
        reader = r
        addChild(r)
        r.view.frame = view.bounds
        r.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(r.view)
        r.didMove(toParent: self)
        shelf?.view.accessibilityElementsHidden = true
        chromeChanged()
        vigil.reading(true)
        guard animated else { veil.alpha = 1; return }
        r.view.alpha = 0
        r.view.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
        UIView.animate(springDuration: 0.26, bounce: 0, options: .allowUserInteraction) {
            r.view.alpha = 1
            r.view.transform = .identity
            self.veil.alpha = 1
        }
    }

    private func chromeChanged() {
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        vigil.shade?.update()
    }

    private func remove(_ r: ReaderController) {
        r.willClose()
        r.willMove(toParent: nil)
        r.view.removeFromSuperview()
        r.removeFromParent()
    }

    func readerWantsToOpen(_ work: Work, _ spot: Spot) {
        guard let old = reader else { return }
        old.willClose()
        reader = nil
        open(work, spot)
        // Under the new one until that has come up.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            remove(old)
        }
    }

    func readerTouched() -> Bool { vigil.touched() }

    func readerPulled(_ y: CGFloat) {
        guard let r = reader else { return }
        if y == 0 {
            UIView.animate(springDuration: 0.25, bounce: 0, options: .allowUserInteraction) {
                r.view.transform = .identity
                self.veil.alpha = 1
            }
        } else {
            if veil.alpha == 1 { shelf?.reload() }
            let k = 1 - min(y / view.bounds.height, 1) * 0.12
            r.view.transform = CGAffineTransform(translationX: 0, y: y * 0.9).scaledBy(x: k, y: k)
            veil.alpha = max(0.25, 1 - y / 320)
        }
    }

    func readerWantsToClose(_ r: ReaderController) {
        guard r === reader else { return }
        r.willClose()
        reader = nil
        vigil.reading(false)
        // A finger that is still tapping must not open whatever lies below.
        shelf?.view.isUserInteractionEnabled = false
        if var o = account?.open { o.reading = false; account?.open = o }
        shelf?.reload()
        shelf?.view.accessibilityElementsHidden = false
        chromeChanged()
        r.view.isUserInteractionEnabled = false
        UIView.animate(springDuration: 0.3, bounce: 0) {
            r.view.transform = CGAffineTransform(translationX: 0, y: self.view.bounds.height)
            self.veil.alpha = 0
        } completion: { _ in
            self.remove(r)
            self.shelf?.view.isUserInteractionEnabled = true
        }
        UIAccessibility.post(notification: .screenChanged, argument: shelf?.view)
        Task { await account?.sync.flush() }
    }

    // MARK: App

    func comeForward() {
        guard let account else { return }
        if let left, left.timeIntervalSinceNow < -120 { reader?.session.rest() }
        account.comeForward()
        if let left, left.timeIntervalSinceNow < -Double(Self.while_) { reader?.remind() }
        if reader != nil { vigil.reading(true) }
    }

    /// Seconds after which a reader may have forgotten which book is open.
    private static let while_ = 3 * 3600

    func leave() {
        left = .now
        account?.leave()
    }
    private var left: Date?
}
