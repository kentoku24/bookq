import BookqCore
import UIKit

/// Everything there is to operate, at the bottom, within reach of a thumb.
@MainActor
final class ControlsView: UIView {
    enum Action { case shelf, overview, mark }
    var onAction: ((Action) -> Void)?
    var onJump: ((Int) -> Void)?
    var onPairing: (() -> Void)?

    private let session: ReadingSession
    private let account: Account
    private let work = UILabel(.text(.subheadline), .quiet)
    private let volume = UILabel(.text(.headline, .semibold))
    private let count = UILabel(.figures(.subheadline), .quiet)
    let scrubber = Scrubber()
    private let bubble = UIView()
    private let bubbleImage = UIImageView()
    private let bubbleText = UILabel(.figures(.footnote, .medium))
    private lazy var mark = UIButton.named("しおり", "bookmark") { [weak self] in self?.onAction?(.mark) }
    private lazy var light = UIButton.named("明るさ", "moon") { [weak self] in self?.toggle(.light) }
    private lazy var pairs = UIButton.named("表示", "book.pages", spoken: "見開きと余白") { [weak self] in self?.toggle(.pairs) }
    private enum Drawer { case light, pairs }
    private var drawer: Drawer?
    private let drawerHost = UIStackView()
    var isWide = false { didSet { if isWide != oldValue { redraw() } } }
    /// A phone on its side: the page must stay in view, so everything takes
    /// two rows, and an open drawer takes the place of the upper one.
    var isLow = false { didSet { if isLow != oldValue { UIView.performWithoutAnimation(reshape) } } }
    private let line = UIStackView()
    private let all = UIStackView()
    private let buttons = UIStackView()
    private var width: NSLayoutConstraint!
    private var above: NSLayoutConstraint!
    private var below: NSLayoutConstraint!

    init(session: ReadingSession) {
        self.session = session
        account = session.account
        super.init(frame: .zero)
        backgroundColor = .panel
        accessibilityIdentifier = "controls"
        maximumContentSizeCategory = .accessibilityMedium

        volume.lineBreakMode = .byTruncatingMiddle
        volume.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.accessibilityIdentifier = "pageCount"
        line.addArrangedSubview(volume)
        line.addArrangedSubview(count)
        line.spacing = 12
        line.alignment = .firstBaseline
        for b in [
            .named("棚", "books.vertical") { [weak self] in self?.onAction?(.shelf) },
            .named("一覧", "square.grid.3x3", spoken: "ページ一覧") { [weak self] in self?.onAction?(.overview) },
            mark, light, pairs,
        ] as [UIButton] { buttons.addArrangedSubview(b) }
        buttons.distribution = .fillEqually
        drawerHost.axis = .vertical
        drawerHost.isHidden = true
        for v in [work, line, scrubber, drawerHost, buttons] { all.addArrangedSubview(v) }
        all.axis = .vertical
        all.spacing = 2
        all.setCustomSpacing(4, after: line)
        all.translatesAutoresizingMaskIntoConstraints = false
        addSubview(all)
        width = all.widthAnchor.constraint(equalToConstant: 640)
        width.priority = .init(990)
        above = all.topAnchor.constraint(equalTo: topAnchor, constant: 14)
        below = all.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -2)
        NSLayoutConstraint.activate([
            above, below,
            all.centerXAnchor.constraint(equalTo: centerXAnchor),
            all.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: 20),
            width,
        ])

        bubble.backgroundColor = .panel
        bubble.isHidden = true
        bubble.isUserInteractionEnabled = false
        bubbleText.textAlignment = .center
        bubbleImage.contentMode = .scaleAspectFit
        bubble.addSubview(bubbleImage)
        bubble.addSubview(bubbleText)
        addSubview(bubble)
        scrubber.onScrub = { [weak self] page, x in self?.preview(page, x) }
        scrubber.onDone = { [weak self] page in
            self?.bubble.isHidden = true
            if let page { self?.onJump?(page) } else { self?.refresh() }
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let b = session.current, face = session.leaf.face
        let label = session.label(session.leaf.book)
        work.text = session.work.title
        let alone = label.isEmpty || session.work.books.count == 1
        workIsShown = !alone
        makeRoom()
        let name = alone ? session.work.title : isLow ? "\(session.work.title)  \(label)" : label
        volume.text = [name, session.chapter].compactMap { $0 }.joined(separator: "  ")
        count.text = face.pages.map { "\($0 + 1)" }.joined(separator: "–") + " / \(b.count)"
        count.accessibilityLabel = "\(b.count)ページ中" + face.pages.map { "\($0 + 1)" }.joined(separator: "、") + "ページ"
        if !scrubber.isTracking {
            scrubber.count = b.count
            scrubber.chapters = b.book.chapters.map(\.page)
            scrubber.marks = session.marks
            scrubber.origin = session.way.back.flatMap { $0.book == session.leaf.book ? $0.page : nil }
            scrubber.page = face.first
            scrubber.accessibilityValue = "\(face.first + 1) / \(b.count)"
        }
        let on = session.isMarked
        mark.rename(on ? "しおりを外す" : "しおり", on ? "bookmark.fill" : "bookmark")
        if drawer == .pairs { fillPairs() }
    }

    private func reshape() {
        // A row that is hidden while it hands the line over stays flat.
        let open = drawer
        closeDrawer()
        all.layoutIfNeeded()
        flatten()
        refresh()
        if let open { show(open) }
    }

    /// The screen has another shape; an open drawer is for the one before.
    private func redraw() {
        refresh()
        if drawer == .light { fillLight() }
    }

    private func preview(_ page: Int, _ x: CGFloat) {
        count.text = "\(page + 1) / \(session.current.count)"
        let b = session.current
        let tone = Tone.now(Preferences.shared.paper, brightness: UIScreen.main.brightness)
        let image = account.previews.image(b, page, tone: tone)
        bubbleImage.layer.contents = image?.surface
        let title = b.book.locate(page)?.part.title
        bubbleText.text = b.book.parts.count > 1 ? "\(title ?? "")  \(page + 1)" : "\(page + 1)"
        let h: CGFloat = image == nil ? 0 : min(200, (superview?.bounds.height ?? 600) * 0.34)
        let aspect = image.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? 1, isStrip = aspect <= 0.4
        let w = image == nil ? 90 : max(h * (isStrip ? 0.703 : aspect), 90)
        let text = max(bubbleText.intrinsicContentSize.width + 20, w)
        let size = CGSize(width: text + 12, height: h + 34)
        let c = scrubber.convert(CGPoint(x: x, y: 0), to: self)
        bubble.frame = CGRect(x: min(max(c.x - size.width / 2, 8), bounds.width - size.width - 8),
                              y: -size.height - 6, width: size.width, height: size.height)
        bubbleImage.frame = CGRect(x: 6, y: 6, width: size.width - 12, height: h)
        // Of a long strip, the top.
        bubbleImage.layer.contentsGravity = isStrip ? .resize : .resizeAspect
        bubbleImage.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: isStrip ? min(1, aspect * h / (size.width - 12)) : 1)
        bubbleText.frame = CGRect(x: 6, y: h + 6, width: size.width - 12, height: 28)
        bubble.isHidden = false
    }

    // MARK: Drawers

    private var workIsShown = true

    /// Title, line and count in one row; the names beside their symbols.
    private func flatten() {
        scrubber.removeFromSuperview()
        if isLow { line.insertArrangedSubview(scrubber, at: 1) } else { all.insertArrangedSubview(scrubber, at: 2) }
        line.alignment = isLow ? .center : .firstBaseline
        line.spacing = isLow ? 18 : 12
        volume.setContentHuggingPriority(isLow ? .required : .defaultLow, for: .horizontal)
        least.isActive = isLow
        width.constant = isLow ? 760 : 640
        // Every point counts there; the names end above the home indicator.
        above.constant = isLow ? 2 : 14
        below.constant = isLow ? 9 : -2
        for case let b as UIButton in buttons.arrangedSubviews {
            b.configuration?.imagePlacement = isLow ? .leading : .top
            b.configuration?.contentInsets = .init(top: isLow ? 4 : 8, leading: 2, bottom: isLow ? 4 : 8, trailing: 2)
        }
    }
    private lazy var least = scrubber.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)

    private func makeRoom() {
        let full = isLow && drawer != nil
        // Only what changes: inside an animation a stack view counts how
        // often it is told, and then loses track.
        func hide(_ v: UIView, _ on: Bool) { if v.isHidden != on { v.isHidden = on } }
        hide(work, !workIsShown || full || isLow)
        hide(line, full)
        hide(drawerHost, drawer == nil)
    }

    func closeDrawer() {
        drawer = nil
        makeRoom()
        light.configuration?.baseForegroundColor = .words
        pairs.configuration?.baseForegroundColor = .words
    }

    private func toggle(_ d: Drawer) {
        let open = drawer != d
        closeDrawer()
        if open { show(d) }
        UIView.animate(springDuration: 0.3, bounce: 0) { self.superview?.layoutIfNeeded() }
        UIAccessibility.post(notification: .layoutChanged, argument: open ? drawerHost : nil)
    }

    private func show(_ d: Drawer) {
        drawer = d
        d == .light ? fillLight() : fillPairs()
        makeRoom()
        (d == .light ? pairs : light).configuration?.baseForegroundColor = .quiet
    }

    private func fill(_ rows: [UIView]) {
        for v in drawerHost.arrangedSubviews { v.removeFromSuperview() }
        drawerHost.spacing = isLow ? 8 : 14
        drawerHost.isLayoutMarginsRelativeArrangement = true
        drawerHost.directionalLayoutMargins = .init(top: isLow ? 0 : 10, leading: 0, bottom: isLow ? 4 : 10, trailing: 0)
        for r in rows { drawerHost.addArrangedSubview(r) }
    }

    private func row(_ title: String, _ control: UIView) -> UIStackView {
        let l = UILabel(.text(.subheadline), .quiet)
        l.text = title
        l.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        let s = UIStackView(arrangedSubviews: [l, control])
        s.spacing = 16
        s.alignment = .center
        return s
    }

    private func choices<T: CaseIterable & Equatable>(_ now: T, _ title: @escaping (T) -> String,
                                                      _ pick: @escaping (T) -> Void) -> UISegmentedControl {
        let all = Array(T.allCases)
        let s = UISegmentedControl(items: all.map(title))
        s.selectedSegmentIndex = all.firstIndex(of: now) ?? 0
        s.selectedSegmentTintColor = UIColor(white: 1, alpha: 0.22)
        s.setTitleTextAttributes([.foregroundColor: UIColor.words, .font: UIFont.text(.footnote, upTo: .accessibilityMedium)], for: .normal)
        s.addAction(UIAction { a in pick(all[(a.sender as! UISegmentedControl).selectedSegmentIndex]) }, for: .valueChanged)
        return s
    }

    private func fillLight() {
        let p = Preferences.shared
        let paper = choices(p.paper, { $0.title }) { p.paper = $0 }
        paper.accessibilityLabel = "紙の色"
        let shade = UISlider()
        shade.minimumTrackTintColor = .quiet
        shade.maximumTrackTintColor = .faint
        shade.minimumValueImage = UIImage(systemName: "sun.min")
        shade.maximumValueImage = UIImage(systemName: "moon.zzz")
        shade.tintColor = .quiet
        shade.value = Float(p.shade)
        shade.accessibilityLabel = "さらに暗く"
        shade.addAction(UIAction { a in p.shade = Double((a.sender as! UISlider).value) }, for: .valueChanged)
        let rows = [row("紙", paper), row("暗く", shade)]
        fill(isLow ? [beside(rows, .fillEqually)] : rows)
    }

    private func fillPairs() {
        let p = Preferences.shared, wide = isWide
        let mode = choices(p.pairing(wide: wide), { $0.title }) { [weak self] in
            p.setPairing($0, wide: wide)
            self?.onPairing?()
            self?.fillPairs()
        }
        let trims = UISwitch()
        trims.isOn = p.trims
        trims.onTintColor = UIColor(white: 1, alpha: 0.35)
        trims.accessibilityLabel = "余白を詰める"
        trims.addAction(UIAction { a in p.trims = (a.sender as! UISwitch).isOn }, for: .valueChanged)
        let r = row("余白を詰める", trims)
        r.distribution = isLow ? .fill : .equalSpacing
        if isLow { trims.setContentHuggingPriority(.required, for: .horizontal) }
        var rows: [UIView] = [isLow ? beside([mode, r], .fill) : mode]
        if session.paired, !session.leaf.isEnd, !session.current.isGuess {
            rows.append(PairPicker(session, height: isLow ? 84 : 104))
            if session.hasCorrections {
                var c = UIButton.Configuration.plain()
                c.attributedTitle = AttributedString("この巻の直しをすべて取り消す", attributes: AttributeContainer([.font: UIFont.text(.footnote)]))
                c.baseForegroundColor = .quiet
                rows.append(UIButton(configuration: c, primaryAction: UIAction { [weak self] _ in self?.session.clearCorrections() }))
            }
        }
        if !isLow { rows.append(r) }
        fill(rows)
    }

    private func beside(_ views: [UIView], _ how: UIStackView.Distribution) -> UIStackView {
        let s = UIStackView(arrangedSubviews: views)
        s.spacing = 24
        s.alignment = .center
        s.distribution = how
        return s
    }
}

/// How the pages here could belong together, as pictures. Touch the one that
/// is right.
@MainActor
final class PairPicker: UIStackView {
    init(_ session: ReadingSession, height: CGFloat) {
        super.init(frame: .zero)
        axis = .horizontal
        spacing = 14
        distribution = .fillEqually
        let b = session.current, now = session.leaf.face
        for face in Spreads.alternatives(for: now.first, in: b.book.pages, now: now).prefix(4) {
            let v = Choice(session, b, face, chosen: face == now)
            v.addAction(UIAction { _ in if face != now { session.correct(face) } }, for: .touchUpInside)
            addArrangedSubview(v)
        }
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init(coder: NSCoder) { fatalError() }

    private final class Choice: UIControl {
        private var images: [UIView] = []
        private var aspects: [CGFloat] = []
        private let caption = UILabel(.figures(.caption2), .quiet)
        private let line = UIView()

        init(_ session: ReadingSession, _ b: LoadedBook, _ face: Face, chosen: Bool) {
            super.init(frame: .zero)
            for p in face.pages.reversed() {
                let v = UIView()
                v.isUserInteractionEnabled = false
                v.backgroundColor = UIColor(white: 0.8, alpha: 1)
                v.layer.contents = session.account.previews.image(b, p, tone: .cream)?.surface
                images.append(v)
                aspects.append(b.book.pages[p].aspect)
                addSubview(v)
            }
            caption.text = face.pages.map { "\($0 + 1)" }.reversed().joined(separator: "・")
            caption.textAlignment = .center
            caption.textColor = chosen ? .words : .quiet
            line.backgroundColor = chosen ? .words : .clear
            alpha = chosen ? 1 : 0.75
            addSubview(caption)
            addSubview(line)
            isAccessibilityElement = true
            accessibilityTraits = chosen ? [.button, .selected] : .button
            accessibilityLabel = face.count == 2 ? "\(face.first + 1)ページと\(face.last + 1)ページを組む" : "\(face.first + 1)ページだけ"
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            var h = bounds.height - 24
            let total = aspects.reduce(0, +)
            if total * h > bounds.width { h = bounds.width / total }
            var x = (bounds.width - total * h) / 2
            for (v, a) in zip(images, aspects) {
                v.frame = CGRect(x: x, y: bounds.height - 24 - h, width: a * h - 0.5, height: h)
                x += a * h
            }
            caption.frame = CGRect(x: 0, y: bounds.height - 20, width: bounds.width, height: 16)
            line.frame = CGRect(x: bounds.midX - 14, y: bounds.height - 2, width: 28, height: 2)
        }
    }
}
