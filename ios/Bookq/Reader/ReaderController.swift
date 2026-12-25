import BookqCore
import UIKit

@MainActor
protocol ReaderHost: AnyObject {
    func readerWantsToClose(_ reader: ReaderController)
    /// Go on in another book.
    func readerWantsToOpen(_ work: Work, _ spot: Spot)
    /// The reader is being pulled away, `y` points so far.
    func readerPulled(_ y: CGFloat)
    /// True when the screen was dark and this only woke it.
    func readerTouched() -> Bool
}

/// A book, and nothing else until it is asked for.
@MainActor
final class ReaderController: UIViewController, PagerDelegate {
    let session: ReadingSession
    private let account: Account
    private let pictures: Pictures
    private lazy var pager = PagerView(session: session, pictures: pictures, previews: account.previews, tone: tone)
    private lazy var controls = ControlsView(session: session)
    private let notice = NoticeView()
    private var controlsBottom: NSLayoutConstraint!
    private var controlsShown = false
    private var overview: OverviewController?
    private var brightness: NSObjectProtocol?
    weak var host: ReaderHost?

    init(session: ReadingSession) {
        self.session = session
        account = session.account
        pictures = Pictures(originals: session.account.originals)
        shownBook = session.leaf.book
        super.init(nibName: nil, bundle: nil)
        session.onMove = { [weak self] in self?.moved() }
        session.onConceal = { [weak self] in
            guard let self else { return }
            presentedViewController?.dismiss(animated: false)
            host?.readerWantsToClose(self)
        }
        session.onRegroup = { [weak self] asked in
            self?.pager.regroup(now: asked)
            self?.makeWay()
            ExternalScreen.shared.regroup()
            self?.speak()
            self?.fetch()
        }
        session.changed.listen(self) { [weak self] in self?.sessionChanged() }
        Preferences.shared.changed.listen(self) { [weak self] in self?.pager.tone = self?.tone ?? .white }
        brightness = NotificationCenter.default.addObserver(
            forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pager.tone = self?.tone ?? .white }
            }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var tone: Tone { .now(Preferences.shared.paper, brightness: UIScreen.main.brightness) }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { !controlsShown }

    override func viewDidLoad() {
        super.viewDidLoad()
        PerfMonitor.shared?.opening()
        view.backgroundColor = .ink
        view.accessibilityIdentifier = "reader"
        pager.delegate = self
        pager.frame = view.bounds
        pager.isAccessibilityElement = true
        pager.accessibilityIdentifier = "page"
        pager.accessibilityTraits = [.adjustable, .image]
        view.addSubview(pager)
        view.addSubview(notice)
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.isHidden = true
        view.addSubview(controls)
        controlsBottom = controls.topAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlsBottom,
        ])
        controls.onAction = { [weak self] a in
            guard let self else { return }
            switch a {
            case .shelf: host?.readerWantsToClose(self)
            case .overview: openOverview()
            case .mark: session.toggleMark()
            }
        }
        controls.onJump = { [weak self] page in
            guard let self else { return }
            session.jump(to: Spot(book: session.leaf.book, page: page))
        }
        controls.onPairing = { [weak self] in self?.arrange() }
        PerfMonitor.shared?.attach(to: view)
        ExternalScreen.shared.begin(self) { [weak self] in self?.arrange() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.size != pager.bounds.size || !arranged else { makeWay(); placeNotice(); return }
        let first = !arranged
        arranged = true
        arrange()
        // Opened again at launch, perhaps where another device went on.
        if first, session.way.back != nil || session.elsewhere != nil {
            offered = session.elsewhere
            offer()
        } else if first, reminds {
            remind()
        }
        makeWay()
        placeNotice()
    }
    private var arranged = false

    /// It has been a while: which book is this?
    var reminds = false
    func remind() {
        guard !notice.hasAction, excuse == nil, !session.leaf.isEnd else { return }
        let label = session.label(session.leaf.book)
        notice.show(label.isEmpty ? session.work.title : "\(session.work.title)  \(label)", for: 2.5, action: nil)
        placeNotice()
    }

    /// The page moves up from behind the controls, if that uncovers most of
    /// what they hide. For less it stays where it is.
    private func makeWay() {
        var up: CGFloat = 0
        if controlsShown, let v = pager.current, !v.isEnlarged, let h = v.layout?.size.height {
            let room = (view.bounds.height - h) / 2
            let hidden = controls.bounds.height - room
            up = max(0, min(hidden, room - view.safeAreaInsets.top))
            if up < hidden * 0.6 { up = 0 }
        }
        pager.transform = up > 0 ? CGAffineTransform(translationX: 0, y: -up.rounded()) : .identity
    }

    /// Decide between one page and two for the shape of the screen.
    private func arrange() {
        let size = view.bounds.size
        guard size.width > 0 else { return }
        let wide = size.width > size.height * 1.1
        let paired: Bool = switch Preferences.shared.pairing(wide: wide) {
        // A television shows both pages; this screen turns them.
        case .auto: wide || ExternalScreen.shared.isConnected
        case .single: false
        case .pair: true
        }
        session.setPaired(paired)
        controls.isWide = wide
        controls.isLow = size.height < 500
        pager.zoom = Preferences.shared.zoom(wide: wide)
        pager.other = ExternalScreen.shared.size
        pager.transform = .identity
        if pager.bounds.size == size { pager.reset() } else { pager.frame = CGRect(origin: .zero, size: size) }
        pager.layoutIfNeeded()
        makeWay()
        fetch()
        speak()
        ExternalScreen.shared.reset()
        waitForPage()
        if let v = pager.current { PerfMonitor.shared?.opened(v) }
    }

    private func fetch() { account.originals.want(session.wants()) }

    private var closed = false

    /// Before it leaves the screen: the next book may be opened while this
    /// one is still sliding away.
    func willClose() {
        guard !closed else { return }
        closed = true
        session.close()
        account.originals.want([])
        waiting?.cancel()
        pager.close()
        ExternalScreen.shared.end(self)
        if let brightness { NotificationCenter.default.removeObserver(brightness) }
    }

    /// The system wants memory back: everything not on screen can be redrawn.
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        pager.slim()
    }

    // MARK: Session

    private func moved() {
        pager.jump()
        makeWay()
        fetch()
        speak()
        ExternalScreen.shared.reset()
        shownBook = session.leaf.book
        offer()
        waitForPage()
    }

    private func sessionChanged() {
        if controlsShown { controls.refresh() }
        if session.elsewhere != offered {
            offered = session.elsewhere
            offer()
        }
        overview?.refresh()
    }
    private var offered: ReadingSession.Elsewhere?

    /// What the reader may want to do next, if anything.
    private func offer() {
        if let e = session.elsewhere {
            notice.show("別の端末の続き  \(session.name(e))へ", for: 10) { [weak self] in
                guard let self else { return }
                notice.hide()
                e.work.id == session.work.id ? session.followElsewhere() : host?.readerWantsToOpen(e.work, e.spot)
            }
        } else if let back = session.way.back {
            notice.show("\(session.name(back))へ戻る", for: controlsShown ? nil : 5) { [weak self] in
                self?.notice.hide()
                self?.session.goBack()
            }
        } else {
            notice.hide()
        }
        placeNotice()
    }

    private func placeNotice() {
        let bottom = controlsShown ? controls.frame.minY : view.bounds.height - max(view.safeAreaInsets.bottom, 12)
        notice.place(in: view.bounds, above: bottom - 10)
    }

    private var waiting: Task<Void, Never>?
    /// What the notice says about the page that does not come.
    private var excuse: String?

    /// A page that does not come needs a reason.
    private func waitForPage() {
        waiting?.cancel()
        if excuse != nil { notice.hide() }
        excuse = nil
        guard pager.current?.isSharp != true, !session.leaf.isEnd else { return }
        waiting = Task { [weak self] in
            for beat in 1... {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                if pager.current?.isSharp == true {
                    if excuse != nil { notice.hide() }
                    excuse = nil
                    return
                }
                guard beat >= 5, let e = reason(late: beat >= 14), e != excuse, !notice.hasAction else { continue }
                excuse = e
                notice.show(e, for: nil, action: nil)
                placeNotice()
            }
        }
    }

    private func reason(late: Bool) -> String? {
        let o = account.originals
        let ref = session.current.refs[session.leaf.face.first]
        if let ref, o.isMissing(ref) { return "このページは読み込めませんでした" }
        if !o.isOnline { return "圏外です。このページはまだ端末にありません" }
        if account.library.isStale || ref.map(o.isStuck) == true { return "サーバーにつながりません。このページはまだ端末にありません" }
        return late ? "ページが届くのを待っています" : nil
    }

    // MARK: Pager

    func pagerTappedMiddle() { setControls(!controlsShown) }

    func pagerTurned(to leaf: Leaf, forward: Bool) {
        _ = host?.readerTouched()
        if controlsShown { setControls(false) }
        fetch()
        speak()
        ExternalScreen.shared.turned(forward: forward)
        waitForPage()
        if leaf.isEnd {
            endSince = CACurrentMediaTime()
            notice.hide()
            return
        }
        if session.elsewhere != nil {
            // Stays until it is answered or leaves by itself.
        } else if leaf.book != shownBook {
            let word = session.arrival(from: shownBook)
            notice.show(word.text, for: word.isPlain ? 1.6 : 4, action: nil)
            placeNotice()
        } else if session.way.back == nil, notice.hasAction {
            notice.hide()
        }
        shownBook = leaf.book
    }
    private var shownBook: LibraryPath
    private var endSince = 0.0

    func pagerHitEnd(forward: Bool) {
        // Going on after the last volume means being done with the book. Not
        // for someone who is still tapping through its last pages: they have
        // to stop for a moment first.
        guard forward, session.leaf.isEnd else { return }
        let now = CACurrentMediaTime(), paused = now - endSince > 0.5
        endSince = now
        if paused { host?.readerWantsToClose(self) }
    }

    func pagerPulled(_ y: CGFloat, _ velocity: CGFloat, _ state: UIGestureRecognizer.State) {
        switch state {
        case .began, .changed:
            if controlsShown, abs(y) > 12 { setControls(false) }
            host?.readerPulled(max(0, y))
        default:
            // Taken away by the system: nobody let go.
            guard state == .ended else { host?.readerPulled(0); return }
            if y > 90 || (y > 24 && velocity > 700) {
                host?.readerWantsToClose(self)
            } else {
                host?.readerPulled(0)
                if y < -60 || (y < -20 && velocity < -600) { openOverview() }
            }
        }
    }

    func pagerZoomed(_ zoom: CGFloat) {
        let s = view.bounds.size
        Preferences.shared.setZoom(zoom, wide: s.width > s.height * 1.1)
        UIView.animate(withDuration: 0.2) { self.makeWay() }
    }

    func pagerLooked(_ depth: Double, byHand: Bool) {
        if controlsShown, byHand { setControls(false) }
        ExternalScreen.shared.follow(depth)
        speak()
    }

    // MARK: Controls

    private func setControls(_ on: Bool) {
        guard on != controlsShown else { return }
        controlsShown = on
        if on {
            controls.closeDrawer()
            controls.refresh()
            controls.isHidden = false
            view.layoutIfNeeded()
        }
        controlsBottom.isActive = false
        controlsBottom = on ? controls.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            : controls.topAnchor.constraint(equalTo: view.bottomAnchor)
        controlsBottom.isActive = true
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        UIView.animate(springDuration: 0.28, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.view.layoutIfNeeded()
            self.makeWay()
            if self.session.way.back != nil || self.notice.hasAction { self.offer() } else { self.placeNotice() }
        } completion: { _ in
            if !self.controlsShown { self.controls.isHidden = true }
        }
        UIAccessibility.post(notification: .screenChanged, argument: on ? controls : pager)
    }

    private func openOverview() {
        guard overview == nil else { return }
        setControls(false)
        notice.hide()
        let o = OverviewController(session: session, tone: tone)
        o.onPick = { [weak self] spot in
            self?.closeOverview()
            if let spot { self?.session.jump(to: spot) }
        }
        overview = o
        addChild(o)
        o.view.frame = view.bounds
        o.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(o.view)
        o.view.layoutIfNeeded()
        o.view.transform = CGAffineTransform(translationX: 0, y: view.bounds.height)
        UIView.animate(springDuration: 0.36, bounce: 0) { o.view.transform = .identity }
        o.didMove(toParent: self)
        pager.accessibilityElementsHidden = true
        UIAccessibility.post(notification: .screenChanged, argument: o.view)
    }

    private func closeOverview() {
        guard let o = overview else { return }
        overview = nil
        o.willMove(toParent: nil)
        pager.accessibilityElementsHidden = false
        UIView.animate(springDuration: 0.3, bounce: 0) {
            o.view.transform = CGAffineTransform(translationX: 0, y: self.view.bounds.height)
        } completion: { _ in
            o.view.removeFromSuperview()
            o.removeFromParent()
        }
        UIAccessibility.post(notification: .screenChanged, argument: pager)
    }

    // MARK: Without looking, without touching

    private func speak() {
        let leaf = session.leaf
        if leaf.isEnd {
            let words = session.ending
            pager.accessibilityLabel = "\(words.title)。" + words.note.replacingOccurrences(of: "\n", with: "。")
            pager.accessibilityValue = nil
        } else {
            pager.accessibilityLabel = [session.work.title, session.label(leaf.book), session.chapter]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let pages = leaf.face.pages.map { "\($0 + 1)" }.joined(separator: "、")
            let depth = pager.current?.depth.map { "、\(Int(($0 * 100).rounded()))パーセント" } ?? ""
            pager.accessibilityValue = "\(pages)ページ\(depth)、全\(session.current.count)ページ"
        }
        pager.accessibilityHint = "上下にスワイプでめくる。ダブルタップで操作を表示"
        pager.onIncrement = { [weak self] in self?.pager.advance(true) }
        pager.onDecrement = { [weak self] in self?.pager.advance(false) }
        pager.onActivate = { [weak self] in self?.pagerTappedMiddle() }
    }

    override func accessibilityPerformEscape() -> Bool {
        if overview != nil { closeOverview() } else if controlsShown { setControls(false) } else { host?.readerWantsToClose(self) }
        return true
    }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        func key(_ input: String, _ action: Selector, _ title: String) -> UIKeyCommand {
            let k = UIKeyCommand(title: title, action: action, input: input)
            k.wantsPriorityOverSystemBehavior = true
            return k
        }
        return [
            key(UIKeyCommand.inputLeftArrow, #selector(keyForward), "次のページ"),
            key(" ", #selector(keyForward), "次のページ"),
            key(UIKeyCommand.inputDownArrow, #selector(keyForward), "次のページ"),
            key(UIKeyCommand.inputRightArrow, #selector(keyBack), "前のページ"),
            key(UIKeyCommand.inputUpArrow, #selector(keyBack), "前のページ"),
            key("g", #selector(keyOverview), "ページ一覧"),
            key("b", #selector(keyMark), "しおり"),
            key(UIKeyCommand.inputEscape, #selector(keyClose), "閉じる"),
        ]
    }

    @objc private func keyForward() { key { overview?.scroll(true) ?? pager.advance(true) } }
    @objc private func keyBack() { key { overview?.scroll(false) ?? pager.advance(false) } }
    @objc private func keyOverview() { key { overview == nil ? openOverview() : closeOverview() } }
    @objc private func keyMark() { key { session.toggleMark() } }
    @objc private func keyClose() { key { _ = accessibilityPerformEscape() } }
    private func key(_ action: () -> Void) {
        if host?.readerTouched() == true { return }
        action()
    }
}

/// One line at the bottom of the page that leaves by itself.
@MainActor
final class NoticeView: UIControl {
    private let label = UILabel(.text(.callout, .semibold), lines: 0)
    private var action: (() -> Void)?
    private var leaving: Task<Void, Never>?
    private var shown = false
    /// The UI tests look later than a reader does, on a slow machine by many
    /// seconds. They ask for lines that stay longer.
    private let least = UserDefaults.standard.double(forKey: "noticeSeconds")
    var hasAction: Bool { shown && action != nil }

    init() {
        super.init(frame: .zero)
        backgroundColor = .panel
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        alpha = 0
        isHidden = true
        label.textAlignment = .center
        addSubview(label)
        isAccessibilityElement = true
        accessibilityIdentifier = "notice"
        addAction(UIAction { [weak self] _ in self?.action?() }, for: .touchUpInside)
        maximumContentSizeCategory = .accessibilityLarge
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, for seconds: Double?, action: (() -> Void)?) {
        label.text = text
        accessibilityLabel = text
        accessibilityTraits = action == nil ? .staticText : .button
        self.action = action
        isUserInteractionEnabled = action != nil
        shown = true
        isHidden = false
        leaving?.cancel()
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.alpha = 1 }
        guard let seconds else { return }
        leaving = Task { [weak self, least] in
            try? await Task.sleep(for: .seconds(max(seconds, least)))
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() {
        guard shown else { return }
        shown = false
        leaving?.cancel()
        UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState]) { self.alpha = 0 } completion: { _ in
            if !self.shown { self.isHidden = true }
        }
    }

    func place(in area: CGRect, above bottom: CGFloat) {
        let most = area.width - 40
        var s = label.sizeThatFits(CGSize(width: most - 32, height: .greatestFiniteMagnitude))
        s.width = min(s.width + 32, most)
        s.height = max(s.height + 20, action == nil ? 36 : 44)
        frame = CGRect(x: ((area.width - s.width) / 2).rounded(), y: bottom - s.height, width: s.width, height: s.height)
        label.frame = bounds.insetBy(dx: 16, dy: 0)
    }
}
