import BookqCore
import SwiftUI
import UIKit

/// The shelf, with the open book in front of it.
@MainActor
final class RootController: UIViewController, ReaderHost, PairReaderHost {
    let vigil = Vigil()
    private(set) var reader: ReaderController?
    /// The book that is shared with another device.
    private(set) var pairReader: PairReaderController?
    /// What lies in front of the shelf.
    var front: UIViewController? { pairReader ?? reader }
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

    override var childForStatusBarHidden: UIViewController? { front }
    override var childForHomeIndicatorAutoHidden: UIViewController? { front }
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
        enter(Account(credentials: credentials))
    }

    func enter(_ a: Account) {
        account = a
        a.credentials.onExpired = { [weak self] in self?.askToSignIn() }

        let s = ShelfController(account: a)
        s.onOpen = { [weak self] work, spot in self?.open(work, spot) }
        s.onSettings = { [weak self] in self?.showSettings() }
        s.onSignIn = { [weak self] in self?.signInAgain() }
        s.onPair = { [weak self] in self?.showPairing() }
        s.onPairNote = { [weak self] in self?.returnToPair() }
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
        if let (o, work) = a.unfinished {
            show(ReadingSession(account: a, work: work, spot: o.spot, back: o.back, stamp: o.stamp), animated: false)
            reader?.reminds = o.stamp > 0 && Clock.stamp() - o.stamp > Self.while_ * 1000
        }
        a.pair.changed.listen(self) { [weak self] in self?.followPair() }
        a.pair.failed.listen(self) { [weak self] why in self?.tell(PairWords.reason(why)) }
        a.pair.resumeAtLaunch()
        Task {
            await a.sync.pull()
            await a.library.refresh()
            await a.sync.flush()
        }
    }

    private func leaveAccount() {
        sharing?.cancel()
        if let reader { remove(reader) }
        reader = nil
        if let pairReader { remove(pairReader) }
        pairReader = nil
        aside = nil
        pairStatus = .idle
        pairPhase = nil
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
            account.pair.leave()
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
        guard let account, front == nil, !account.library.isConcealed(spot.book) else { return }
        sharing?.cancel()
        if picksForBoth { return share(work, spot) }
        show(ReadingSession(account: account, work: work, spot: spot), animated: true)
    }

    private func show(_ session: ReadingSession, animated: Bool) {
        let r = ReaderController(session: session)
        r.host = self
        reader = r
        bring(r, animated: animated)
    }

    private func bring(_ r: UIViewController, animated: Bool) {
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

    private func remove(_ r: UIViewController) {
        (r as? ReaderController)?.willClose()
        (r as? PairReaderController)?.willClose()
        r.willMove(toParent: nil)
        r.view.removeFromSuperview()
        r.removeFromParent()
    }

    func readerWantsToOpen(_ work: Work, _ spot: Spot) {
        guard let old = reader, account?.library.isConcealed(spot.book) != true else { return }
        reader = nil
        old.willClose()
        open(work, spot)
        if reader != nil {
            cover(old)
        } else {
            // It comes up here when the server has opened it for both.
            account?.putDown()
            putAway(old)
        }
    }

    /// `old` stays under the new one until that has come up.
    private func cover(_ old: ReaderController) {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            remove(old)
        }
    }

    func readerTouched() -> Bool { vigil.touched() }

    func readerPulled(_ y: CGFloat) {
        guard let r = front else { return }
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
        account?.putDown()
        putAway(r)
        Task { await account?.sync.flush() }
    }

    private func putAway(_ r: UIViewController) {
        vigil.reading(false)
        // A finger that is still tapping must not open whatever lies below.
        shelf?.view.isUserInteractionEnabled = false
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
    }

    // MARK: A book for two

    /// The shared book that was put aside here. The next one comes up again.
    private var aside: (round: Int, offset: Int)?
    /// The leader's last pick, on its way. Only that one counts.
    private var sharing: Task<Void, Never>?
    private var pairStatus = PairStore.Status.idle
    private var pairPhase: PairPhase?

    private func followPair() {
        guard let pair = account?.pair else { return }
        let before = pairStatus, phase = pairPhase
        pairStatus = pair.status
        pairPhase = pair.phase
        if pair.member == nil { aside = nil }
        if let a = aside, let s = pair.state, s.workEpoch == a.round + 1, s.offset != a.offset {
            // Still the same book, only its pages face each other differently.
            aside = (s.workEpoch, s.offset)
        }
        if !presents(pair) {
            if let r = pairReader {
                putAsideShared(r)
                // It was said on the page that has just gone.
                if pair.phase == .selecting, let why = pair.trouble { tell(PairWords.reason(why)) }
            }
        } else if pairReader == nil, pair.state?.workEpoch != aside?.round {
            let r = PairReaderController(account: account!)
            r.host = self
            let old = reader
            reader = nil
            pairReader = r
            account?.putDown()
            old?.willClose()
            bring(r, animated: true)
            if let old { cover(old) }
        }
        // Is it only the line, or is the server gone?
        if pair.isReconnecting, before != pair.status { Task { [account] in await account?.library.refresh() } }
        if case .ended(let why) = pair.status, before != pair.status { tell(PairWords.reason(why)) }
        if pair.phase == .waiting, pair.role == .leader, let phase, phase != .waiting { tell("相手がペアから抜けました") }
    }

    private func presents(_ pair: PairStore) -> Bool {
        PairReaderGate.presents(pair.phase, to: pair.role, hasBook: pair.hasBook)
    }

    private func putAsideShared(_ r: PairReaderController) {
        r.willClose()
        pairReader = nil
        putAway(r)
    }

    /// The sheet says it itself.
    private func tell(_ words: String) {
        if let sheet = presentedViewController, !sheet.isBeingDismissed { return }
        if let pairReader { pairReader.say(words) } else { shelf?.say(words) }
    }

    /// What the leader picks is for both, also while the line is on its way
    /// back. Out of reach of the server they read alone.
    private var picksForBoth: Bool {
        guard let account, account.pair.role == .leader else { return false }
        let pair = account.pair
        return pair.isPaired || pair.isReconnecting && pair.phase != nil && pair.phase != .waiting
            && account.originals.isOnline && !account.library.isStale
    }

    /// The leader has picked a book for both.
    private func share(_ work: Work, _ spot: Spot) {
        guard let account else { return }
        let pair = account.pair
        let slow = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled, pairReader == nil, pair.isPaired || pair.isReconnecting { shelf?.say("作品を開いています…") }
        }
        sharing = Task {
            defer { slow.cancel() }
            let patience = "ペアをつなぎ直しています。つながってから選んでください"
            for _ in 0..<50 where pair.isReconnecting && picksForBoth { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            if pair.isReconnecting { return picksForBoth ? tell(patience) : open(work, spot) }
            let page = await account.reference(to: spot)
            guard !Task.isCancelled else { return }
            if pair.isReconnecting { return tell(patience) }
            // The other one may have left. That has been said.
            guard pair.isPaired else { return }
            guard let page else { return tell(PairWords.reason("manifest_error")) }
            // It opens here when the server has opened it for both.
            if !pair.open(page) { tell(PairWords.reason("forbidden")) }
        }
    }

    func pairReaderWantsToClose(_ r: PairReaderController) {
        guard r === pairReader, let pair = account?.pair else { return }
        aside = pair.state.map { ($0.workEpoch, $0.offset) }
        if pair.role == .leader, PairReaderGate.closeSignalsSelecting(pair.phase) { pair.browse(true) }
        putAsideShared(r)
    }

    func pairReaderWantsPairing() { showPairing() }

    private func returnToPair() {
        guard let pair = account?.pair else { return }
        // The leader does not bring a book back that is hidden here by now.
        guard presents(pair) || pair.isBound && pair.canReturn, pair.role == .follower || !pair.isBarred else { return showPairing() }
        sharing?.cancel()
        aside = nil
        pair.browse(false)
        followPair()
    }

    private func showPairing() {
        guard let account, presentedViewController == nil else { return }
        let h = UIHostingController(rootView: PairSheet(pair: account.pair, server: account.server))
        h.overrideUserInterfaceStyle = .dark
        h.sheetPresentationController?.detents = [.medium(), .large()]
        h.sheetPresentationController?.prefersGrabberVisible = true
        present(h, animated: true)
    }

    // MARK: App

    func comeForward() {
        guard let account else { return }
        if let left, left.timeIntervalSinceNow < -120 { reader?.session.rest() }
        account.comeForward()
        if let left, left.timeIntervalSinceNow < -Double(Self.while_) { reader?.remind() }
        if front != nil { vigil.reading(true) }
    }

    /// Seconds after which a reader may have forgotten which book is open.
    private static let while_ = 3 * 3600

    func leave() {
        left = .now
        account?.leave()
    }
    private var left: Date?
}
