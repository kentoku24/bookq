import BookqCore
import UIKit

@MainActor
protocol PairReaderHost: AnyObject {
    func pairReaderWantsToClose(_ reader: PairReaderController)
    func pairReaderWantsPairing()
    func readerPulled(_ y: CGFloat)
    func readerTouched() -> Bool
}

/// This device's half of a spread. Pages do not turn here: turning is asked
/// for, and both devices follow what the server says.
@MainActor
final class PairReaderController: UIViewController, UIGestureRecognizerDelegate {
    weak var host: PairReaderHost?
    private let account: Account
    private let pair: PairStore
    private let pages: PairPages
    private let pictures: Pictures
    private let canvas = PairCanvas()
    private let words = UILabel(.text(.body), .quiet, lines: 0)
    private let notice = NoticeView()
    private let controls = PairControls()
    private var controlsBottom: NSLayoutConstraint!
    private var controlsShown = false
    private let taps = TapStream()
    private let pan = PagePan()
    private var brightness: NSObjectProtocol?

    /// This side of a spread, laid out.
    private struct Laid: Equatable {
        var leaf: Leaf
        var stamp: String
        var aspect: Double
        var size: CGSize
    }

    /// By spread: the one on screen, and those beside it.
    private var faces: [Int: (view: FaceView, laid: Laid)] = [:]
    private var here = 0
    private var zoom: CGFloat = 1
    /// This device cannot show the book.
    private var isBarred = false

    init(account: Account) {
        self.account = account
        pair = account.pair
        pages = PairPages(account)
        pictures = Pictures(originals: account.originals)
        super.init(nibName: nil, bundle: nil)
        pair.changed.listen(self) { [weak self] in self?.refresh() }
        pages.changed.listen(self) { [weak self] in self?.refresh() }
        pictures.onReady = { [weak self] _ in self?.draw(animated: true) }
        account.previews.changed.listen(self) { [weak self] in self?.draw(animated: false) }
        Preferences.shared.changed.listen(self) { [weak self] in self?.draw(animated: true) }
        brightness = NotificationCenter.default.addObserver(
            forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.draw(animated: true) }
            }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var tone: Tone { .now(Preferences.shared.paper, brightness: UIScreen.main.brightness) }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { !controlsShown }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .ink
        view.accessibilityIdentifier = "pairReader"
        canvas.frame = view.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.accessibilityIdentifier = "pairPage"
        canvas.onTurn = { [weak self] forward in self?.advance(forward) }
        canvas.onActivate = { [weak self] in self?.toggleControls() }
        view.addSubview(canvas)
        words.textAlignment = .center
        words.isUserInteractionEnabled = false
        words.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(words)
        view.addSubview(notice)
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.isHidden = true
        view.addSubview(controls)
        controlsBottom = controls.topAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            words.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            words.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            words.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -64),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlsBottom,
        ])
        controls.onAction = { [weak self] a in
            guard let self else { return }
            switch a {
            case .shelf: host?.pairReaderWantsToClose(self)
            case .swap: pair.swapSides()
            case .shift: pair.setOffset(pair.state?.offset == 1 ? 0 : 1)
            case .pairing: host?.pairReaderWantsPairing()
            }
        }
        controls.onJump = { [weak self] page in
            guard let self, let table = pair.manifest?.spreadTable, let c = chapter, table.indices.contains(c.lo + page) else { return }
            pair.go(to: table[c.lo + page].right)
        }
        taps.handler = { [weak self] p in self?.tapped(p) }
        taps.isMuted = { [weak self] in self?.current?.isGliding == true }
        taps.slack = { [weak self] in self?.current?.isEnlarged == true ? 12 : TapStream.slip }
        taps.delegate = self
        canvas.addGestureRecognizer(taps)
        pan.holdsBack = { [weak self] in self?.current?.isEnlarged != true }
        pan.addTarget(self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.allowedScrollTypesMask = .continuous
        canvas.addGestureRecognizer(pan)
        refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        controls.isLow = view.bounds.height < 500
        if view.bounds.size != shownSize {
            shownSize = view.bounds.size
            refresh()
        }
        placeNotice()
    }
    private var shownSize = CGSize.zero

    private var closed = false

    func willClose() {
        guard !closed else { return }
        closed = true
        waiting?.cancel()
        pages.close()
        pictures.want([])
        account.originals.want([])
        Renderer.forgetStrips()
        if let brightness { NotificationCenter.default.removeObserver(brightness) }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        Renderer.forgetStrips()
    }

    // MARK: Where the pair is

    private var current: FaceView? { faces[here]?.view }

    private var chapter: (lo: Int, hi: Int)? {
        guard let p = pair.projection, let table = pair.manifest?.spreadTable else { return nil }
        return PairModel.chapterRange(in: table, index: p.spreadIndex)
    }

    /// This device's page of a spread.
    private func page(_ n: Int) -> PairPageRef? {
        guard let table = pair.manifest?.spreadTable, table.indices.contains(n), let role = pair.role, let state = pair.state else { return nil }
        return PairModel.project(spread: table[n], role: role, leaderSide: state.leaderSide).ref
    }

    private func refresh() {
        guard isViewLoaded, !closed, canvas.bounds.width > 0 else { return }
        let now = pair.projection
        if let now {
            if now.ref != shownPage {
                // The other one may be turning while nobody touches this.
                _ = host?.readerTouched()
                shownPage = now.ref
                zoom = 1
                waitForPage()
            }
            here = now.spreadIndex
        } else {
            shownPage = nil
        }
        layOut(now != nil)
        draw(animated: false)
        speak(now)
        tellControls(now)
        tellNotice()
    }
    private var shownPage: PairPageRef?

    private func layOut(_ isOpen: Bool) {
        var wants: [Originals.Want] = [], keep: Set<Int> = []
        isBarred = false
        for n in isOpen ? [here, here + 1, here - 1] + Array((here + 2)...(here + 10)) + [here - 2] : [] {
            guard let page = page(n) else { continue }
            guard case .here(let b, let i) = pages.find(page) else {
                if n == here, case .none = pages.find(page) { isBarred = true }
                continue
            }
            if let ref = b.refs[i] { wants.append(.init(ref: ref, urgency: n == here ? .now : abs(n - here) <= 3 ? .soon : .rest)) }
            guard abs(n - here) <= 1 || n == here + 2 else { continue }
            keep.insert(n)
            let laid = Laid(leaf: Leaf(book: b.book.path, face: Face(first: i, count: 1)), stamp: b.stamp,
                            aspect: b.book.pages[i].aspect, size: canvas.bounds.size)
            if faces[n]?.laid == laid { continue }
            let v = faces[n]?.view ?? face()
            // Turned or resized, a long page stays where it was read.
            let depth = faces[n]?.laid.leaf == laid.leaf ? v.depth : nil
            v.frame = canvas.bounds
            v.scroll.frame = v.bounds
            v.show(laid.leaf, of: b, depth: depth)
            faces[n] = (v, laid)
        }
        for (n, f) in faces where !keep.contains(n) {
            f.view.removeFromSuperview()
            faces[n] = nil
        }
        for (n, f) in faces {
            f.view.isHidden = n != here
            if n != here { f.view.setZoom(1, fromEnd: n < here) }
        }
        canvas.front = current
        account.originals.want(wants)
    }

    private func face() -> FaceView {
        let v = FaceView(frame: canvas.bounds)
        canvas.addSubview(v)
        v.onLook = { [weak self] _ in self?.draw(animated: true) }
        v.onZoom = { [weak self, weak v] z in
            guard let self, v === current else { return }
            zoom = z
            draw(animated: true)
        }
        v.onPinch = { [weak self] in
            self?.taps.forget()
            self?.pan.isEnabled = false
            self?.pan.isEnabled = true
        }
        return v
    }

    private func draw(animated: Bool) {
        guard !closed else { return }
        let tone = tone
        func sharpness(_ n: Int) -> CGFloat { n == here ? zoom : 1 }
        pictures.want([here, here + 1, here - 1, here + 2].flatMap { faces[$0]?.view.keys(tone: tone, sharpness: sharpness($0)) ?? [] })
        if !faces.values.contains(where: \.view.isStrip) { Renderer.forgetStrips() }
        for (n, f) in faces {
            f.view.update(pictures, account.previews, tone: tone, sharpness: sharpness(n), animated: animated && n == here)
        }
    }

    // MARK: Words

    private func title(_ page: PairPageRef?) -> String {
        guard let page, case .here(let b, let i) = pages.find(page) else { return "" }
        let work = account.library.work(with: b.book.path), at = b.book.locate(i)
        let label = work.map { $0.books.count > 1 } == true ? b.book.label : ""
        let part = b.book.parts.count > 1 ? at?.part.title ?? "" : ""
        return [work?.title ?? b.book.work, label, part].filter { !$0.isEmpty }.joined(separator: "  ")
    }

    private func speak(_ now: PairProjection?) {
        let text: String? = if let now {
            now.ref == nil ? "空白" : isBarred ? "この端末では開けない作品です" : nil
        } else if pair.phase == .selecting || !pair.hasBook && pair.phase == .paused {
            "開始者が作品を選んでいます"
        } else {
            "作品を開いています…"
        }
        words.text = text
        words.isHidden = text == nil
        canvas.accessibilityLabel = text ?? title(now?.ref)
        canvas.accessibilityValue = now.map { "\($0.spreadIndex + 1)、全\($0.spreadTotal)見開き" }
        canvas.accessibilityHint = "上下にスワイプでめくる。ダブルタップで操作を表示"
    }

    private func tellControls(_ now: PairProjection?) {
        let c = chapter
        controls.content = .init(title: title(now?.ref), index: now?.spreadIndex ?? 0, total: now?.spreadTotal ?? 0,
                                 first: c?.lo ?? 0, count: c.map { $0.hi - $0.lo + 1 } ?? 1,
                                 isShifted: pair.state?.offset == 1, isLive: pair.isReading && !isBarred)
    }

    /// What keeps the pair from going on, for as long as it does.
    private var hindrance: String? {
        if pair.isReconnecting { return "つなぎ直しています…" }
        switch pair.phase {
        case .paused: return "相手が離席しています"
        case .loading: return pair.projection == nil ? nil : "読み込んでいます…"
        default: return excuse
        }
    }
    private var saying: Task<Void, Never>?
    private var told: String?

    private func tellNotice() {
        guard saying == nil, told != hindrance else { return }
        told = hindrance
        if let told { notice.show(told, for: nil, action: nil) } else { notice.hide() }
        placeNotice()
    }

    /// For a moment, in place of what else there is to say.
    func say(_ text: String, for seconds: Double = 4) {
        saying?.cancel()
        notice.show(text, for: nil, action: nil)
        placeNotice()
        UIAccessibility.post(notification: .announcement, argument: text)
        saying = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            saying = nil
            told = nil
            notice.hide()
            tellNotice()
        }
    }

    private func placeNotice() {
        let bottom = controlsShown ? controls.frame.minY : view.bounds.height - max(view.safeAreaInsets.bottom, 12)
        notice.place(in: view.bounds, above: bottom - 10)
    }

    private var waiting: Task<Void, Never>?
    /// Why the page on screen has not come yet.
    private var excuse: String?

    private func waitForPage() {
        waiting?.cancel()
        excuse = nil
        waiting = Task { [weak self] in
            for beat in 1... {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                let isThere = shownPage == nil || isBarred || current?.isSharp == true
                excuse = isThere || beat < 5 ? nil : account.excuse(for: ref, late: beat >= 14)
                tellNotice()
                if isThere { return }
            }
        }
    }

    private var ref: PageRef? {
        guard let shownPage, case .here(let b, let i) = pages.find(shownPage) else { return nil }
        return b.refs[i]
    }

    // MARK: Turning

    /// By a screen, or by a page once there is no more of this one.
    private func advance(_ forward: Bool) {
        if current?.step(forward ? 1 : -1) != true { turn(forward) }
    }

    private func turn(_ forward: Bool) {
        guard let now = pair.projection, pair.isReading, !isBarred else { return }
        guard (0..<now.spreadTotal).contains(now.spreadIndex + (forward ? 1 : -1)) else {
            return say(forward ? "最後のページです" : "最初のページです", for: 1.6)
        }
        pair.turn(forward ? 1 : -1)
        setControls(false)
    }

    private func tapped(_ p: CGPoint) {
        guard current?.scroll.isZooming != true else { return }
        let at = p.x / max(canvas.bounds.width, 1)
        if at < 0.44 { advance(true) } else if at < 0.66 { toggleControls() } else { advance(false) }
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return true }
        guard current?.scroll.isZooming != true else { return false }
        let v = pan.velocity(in: canvas)
        guard let c = current, c.isEnlarged else { return true }
        return abs(v.x) > abs(v.y) * 1.4 && c.isAtEdge(movingRight: v.x > 0)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === taps || other === taps || (g === pan && other is UIPinchGestureRecognizer)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === pan && other is UIPanGestureRecognizer && other.view is UIScrollView
    }

    /// The finger moves along the page, not across.
    private var isAlong = false

    @objc private func panned() {
        let t = pan.travel, v = pan.velocity(in: canvas)
        switch pan.state {
        case .began:
            taps.forget(near: pan.location(in: canvas))
            isAlong = abs(t.x) + abs(v.x) * 0.02 <= abs(t.y) + abs(v.y) * 0.02
        case .changed:
            if isAlong { host?.readerPulled(max(0, t.y)) }
        case .ended:
            // A thumb that slid a little while tapping.
            if hypot(t.x, t.y) < TapStream.slip + 4, pan.age.map({ $0 < 0.45 }) == true, hypot(v.x, v.y) < 400 {
                if isAlong { host?.readerPulled(0) }
                let p = pan.location(in: canvas)
                return tapped(CGPoint(x: p.x - t.x, y: p.y - t.y))
            }
            if isAlong {
                if t.y > 90 || (t.y > 24 && v.y > 700) { host?.pairReaderWantsToClose(self) } else { host?.readerPulled(0) }
            } else if abs(t.x) > 40 || (abs(t.x) > 12 && abs(v.x) > 300) {
                turn(t.x > 0)
            }
        default: if isAlong { host?.readerPulled(0) }
        }
    }

    // MARK: Controls

    private func toggleControls() { setControls(!controlsShown) }

    private func setControls(_ on: Bool) {
        guard on != controlsShown else { return }
        controlsShown = on
        if on {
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
            self.placeNotice()
        } completion: { _ in
            if !self.controlsShown { self.controls.isHidden = true }
        }
        UIAccessibility.post(notification: .screenChanged, argument: on ? controls : canvas)
    }

    override func accessibilityPerformEscape() -> Bool {
        if controlsShown { setControls(false) } else { host?.pairReaderWantsToClose(self) }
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
            key(UIKeyCommand.inputEscape, #selector(keyClose), "閉じる"),
        ]
    }

    @objc private func keyForward() { key { advance(true) } }
    @objc private func keyBack() { key { advance(false) } }
    @objc private func keyClose() { key { _ = accessibilityPerformEscape() } }
    private func key(_ action: () -> Void) {
        if host?.readerTouched() == true { return }
        action()
    }
}

/// Where the page lies. The dark around it belongs to it: two fingers there
/// enlarge it.
private final class PairCanvas: UIView {
    weak var front: FaceView?
    var onTurn: ((Bool) -> Void)?
    var onActivate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .ink
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = [.adjustable, .image]
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, bounds.contains(point) else { return nil }
        return front?.scroll ?? self
    }

    override func accessibilityIncrement() { onTurn?(true) }
    override func accessibilityDecrement() { onTurn?(false) }
    override func accessibilityActivate() -> Bool { onActivate?(); return true }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .right, .next: onTurn?(true)
        case .left, .previous: onTurn?(false)
        default: return false
        }
        return true
    }
}
