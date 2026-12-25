import BookqCore
import UIKit

/// Every page of a volume, small, right to left. For finding a scene again.
@MainActor
final class OverviewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    /// nil: changed their mind.
    var onPick: ((Spot?) -> Void)?

    private let session: ReadingSession
    private let account: Account
    private let tone: Tone
    private var volume: LibraryPath
    private var onlyMarks = false
    /// nil keeps a place free, so that two pages that belong together are
    /// never on different lines.
    private var sections: [(title: String?, pages: [Int?])] = []
    /// Pages with another half beside them, and on which side: -1 is left.
    private var leans: [Int: CGFloat] = [:]
    private var pairs: Bool { session.paired && !onlyMarks && !book.isGuess }
    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: RightToLeftLayout())
    private lazy var marksButton = UIButton.named("しおりだけ", "bookmark") { [weak self] in self?.toggleMarks() }
    private let volumes = UIButton(configuration: .plain())
    private let empty = UILabel(.text(.subheadline), .quiet, lines: 0)
    private let small = NSCache<NSNumber, Picture>()
    private var book: LoadedBook { session[volume] ?? session.current }
    private var marks: Set<Int> = []

    init(session: ReadingSession, tone: Tone) {
        self.session = session
        self.tone = tone
        account = session.account
        volume = session.leaf.book
        super.init(nibName: nil, bundle: nil)
        account.previews.changed.listen(self) { [weak self] in self?.grid.reloadData() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .ink
        view.accessibilityIdentifier = "overview"
        view.accessibilityViewIsModal = true
        grid.backgroundColor = .clear
        grid.semanticContentAttribute = .forceRightToLeft
        grid.dataSource = self
        grid.delegate = self
        grid.register(PageCell.self, forCellWithReuseIdentifier: "page")
        grid.register(HeaderCell.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                      withReuseIdentifier: "head")
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)

        let bar = UIView()
        bar.backgroundColor = .panel
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        volumes.addAction(UIAction { [weak self] _ in self?.chooseVolume() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [
            .named("戻る", "chevron.down") { [weak self] in self?.onPick?(nil) }, volumes, marksButton,
        ])
        row.distribution = .fillEqually
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)
        empty.textAlignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        let wide = row.widthAnchor.constraint(equalToConstant: 520)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            row.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: bar.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            wide,
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: grid.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -64),
        ])
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled))
        pull.delegate = self
        view.addGestureRecognizer(pull)
        reload()
    }

    private var placed = false
    private var shownPairs = false
    private var shownSize = CGSize.zero

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard grid.bounds.width > 0 else { return }
        // Turning the device may change which pages belong together.
        if placed, pairs != shownPairs { reload() } else if placed, cellSize == shownSize { return }
        placed = true
        shownSize = cellSize
        // Only a new one asks for the sizes again.
        grid.setCollectionViewLayout(RightToLeftLayout(), animated: false)
        scrollToHere()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    func refresh() {
        if session[volume] != nil { reload() }
    }

    /// By the keyboard: about a screenful.
    func scroll(_ forward: Bool) {
        let i = grid.adjustedContentInset, h = grid.bounds.height - i.top - i.bottom
        let most = max(-i.top, grid.contentSize.height - grid.bounds.height + i.bottom)
        let y = min(max(grid.contentOffset.y + h * (forward ? 0.8 : -0.8), -i.top), most)
        grid.setContentOffset(CGPoint(x: 0, y: y), animated: true)
    }

    private func reload() {
        let b = book
        marks = b.isGuess ? [] : account.library.marks(in: b.book)
        small.removeAllObjects()
        account.previews.load(b)
        let chapters = b.book.chapters
        shownPairs = pairs
        sections = []
        leans = [:]
        for (i, c) in chapters.enumerated() {
            let end = i + 1 < chapters.count ? chapters[i + 1].page : b.count
            let range = c.page..<max(c.page, end)
            let pages: [Int?] = pairs
                ? b.faces.flatMap { face -> [Int?] in
                    let here = face.pages.filter(range.contains)
                    if here.count == 2 { (leans[here[0]], leans[here[1]]) = (-1, 1) }
                    return here.count == 1 && !b.book.pages[here[0]].isWide ? [here[0], nil] : here
                }
                : range.filter { !onlyMarks || marks.contains($0) }
            if !pages.isEmpty { sections.append((chapters.count > 1 ? c.title : nil, pages)) }
        }
        empty.text = sections.isEmpty ? "この巻にはまだしおりがありません" : nil
        let name = session.label(volume)
        var c = UIButton.Configuration.plain()
        c.attributedTitle = AttributedString(name.isEmpty ? session.work.title : name,
                                             attributes: AttributeContainer([.font: UIFont.text(.subheadline, .semibold)]))
        c.baseForegroundColor = .words
        c.titleLineBreakMode = .byTruncatingMiddle
        if session.work.books.count > 1 {
            c.image = UIImage(systemName: "chevron.up.chevron.down")
            c.preferredSymbolConfigurationForImage = .init(textStyle: .caption2)
            c.imagePlacement = .trailing
            c.imagePadding = 6
        }
        volumes.configuration = c
        volumes.isEnabled = session.work.books.count > 1
        volumes.maximumContentSizeCategory = .extraExtraLarge
        volumes.accessibilityIdentifier = "overviewVolume"
        marksButton.rename(onlyMarks ? "すべて" : "しおりだけ", onlyMarks ? "bookmark.fill" : "bookmark")
        grid.reloadData()
    }

    private func chooseVolume() {
        let v = VolumesController(work: session.work, account: account, showing: volume)
        v.onOpen = { [weak self] spot in
            self?.dismiss(animated: true)
            self?.open(spot.book)
        }
        v.asSheet()
        present(v, animated: true)
    }

    private func open(_ path: LibraryPath) {
        volume = path
        session.prepare(path)
        reload()
        grid.layoutIfNeeded()
        scrollToHere()
    }

    private func toggleMarks() {
        onlyMarks.toggle()
        reload()
        grid.layoutIfNeeded()
        if !onlyMarks { scrollToHere() } else { grid.contentOffset.y = -grid.adjustedContentInset.top }
    }

    private func scrollToHere() {
        grid.layoutIfNeeded()
        guard volume == session.leaf.book else {
            grid.contentOffset.y = -grid.adjustedContentInset.top
            return
        }
        let here = session.leaf.face.first
        for (s, section) in sections.enumerated() {
            if let i = section.pages.firstIndex(of: here) {
                grid.scrollToItem(at: IndexPath(item: i, section: s), at: .centeredVertically, animated: false)
            }
        }
    }

    // MARK: Pull down to go back

    @objc private func pulled(_ g: UIPanGestureRecognizer) {
        let y = max(0, g.translation(in: view).y)
        switch g.state {
        case .changed: view.transform = CGAffineTransform(translationX: 0, y: y)
        case .ended where y > 110 || (y > 20 && g.velocity(in: view).y > 700): onPick?(nil)
        case .ended, .cancelled, .failed:
            UIView.animate(springDuration: 0.25, bounce: 0) { self.view.transform = .identity }
        default: break
        }
    }

    // MARK: Grid

    private var columns: CGFloat {
        let w = grid.bounds.width - grid.safeAreaInsets.left - grid.safeAreaInsets.right
        // On its side a phone shows two rows rather than one large one.
        let n = max(3, (w / (grid.bounds.height < 420 ? 118 : w > 700 ? 168 : 132)).rounded(.down))
        return pairs ? (n / 2).rounded(.up) * 2 : n
    }

    /// What is left over at the sides when all cells are whole points wide.
    private var spare: CGFloat {
        let w = grid.bounds.width - grid.safeAreaInsets.left - grid.safeAreaInsets.right - 32
        return w - cellSize.width * columns - 8 * (columns - 1)
    }

    private var cellSize: CGSize {
        let w = grid.bounds.width - grid.safeAreaInsets.left - grid.safeAreaInsets.right - 32
        let c = ((w - (columns - 1) * 8) / columns).rounded(.down)
        let widest = book.book.pages.lazy.filter { !$0.isLone }.map(\.aspect).first ?? 0.703
        return CGSize(width: c, height: (c / max(widest, 0.5)).rounded() + 24)
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int { sections.count }
    func collectionView(_ c: UICollectionView, numberOfItemsInSection s: Int) -> Int { sections[s].pages.count }

    func collectionView(_ c: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt i: IndexPath) -> CGSize {
        var s = cellSize
        // Both halves of a double page.
        if pairs, let p = sections[i.section].pages[i.item], book.book.pages[p].isWide { s.width = s.width * 2 + 8 }
        return s
    }
    func collectionView(_ c: UICollectionView, layout: UICollectionViewLayout, minimumInteritemSpacingForSectionAt s: Int) -> CGFloat { 8 }
    func collectionView(_ c: UICollectionView, layout: UICollectionViewLayout, minimumLineSpacingForSectionAt s: Int) -> CGFloat { 10 }
    func collectionView(_ c: UICollectionView, layout: UICollectionViewLayout, insetForSectionAt s: Int) -> UIEdgeInsets {
        let safe = grid.safeAreaInsets
        return UIEdgeInsets(top: 8, left: safe.left + 16 + spare / 2, bottom: 20, right: safe.right + 16 + spare / 2)
    }
    func collectionView(_ c: UICollectionView, layout: UICollectionViewLayout, referenceSizeForHeaderInSection s: Int) -> CGSize {
        sections[s].title == nil ? .zero : CGSize(width: c.bounds.width, height: 40)
    }

    func collectionView(_ c: UICollectionView, viewForSupplementaryElementOfKind kind: String, at i: IndexPath) -> UICollectionReusableView {
        let v = c.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "head", for: i) as! HeaderCell
        v.label.text = sections[i.section].title
        return v
    }

    func collectionView(_ c: UICollectionView, cellForItemAt i: IndexPath) -> UICollectionViewCell {
        let cell = c.dequeueReusableCell(withReuseIdentifier: "page", for: i) as! PageCell
        let b = book
        cell.isHidden = sections[i.section].pages[i.item] == nil
        guard let p = sections[i.section].pages[i.item] else { return cell }
        let one = b.book.pages[p]
        cell.show(page: p, aspect: one.isStrip ? 0.703 : one.aspect,
                  isLost: b.book.complete && one.width == 0 || b.refs[p].map(account.originals.isUnreadable) == true,
                  isBare: account.previews.lacks(b, p),
                  here: volume == session.leaf.book && session.leaf.face.pages.contains(p),
                  marked: marks.contains(p), lean: leans[p] ?? 0, tone: tone)
        if let s = small.object(forKey: p as NSNumber) {
            cell.picture = s
        } else if let jpeg = account.previews.jpeg(b, p) {
            let tone = tone, volume = volume
            Task {
                let s = await Task.detached(priority: .userInitiated) { Renderer.small(jpeg, tone: tone) }.value
                guard let s, volume == self.volume else { return }
                small.setObject(s, forKey: p as NSNumber)
                if cell.page == p { cell.picture = s }
            }
        }
        return cell
    }

    func collectionView(_ c: UICollectionView, didSelectItemAt i: IndexPath) {
        if let p = sections[i.section].pages[i.item] { onPick?(Spot(book: volume, page: p)) }
    }

    private final class RightToLeftLayout: UICollectionViewFlowLayout {
        override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }
        override var developmentLayoutDirection: UIUserInterfaceLayoutDirection { .leftToRight }
    }

    private final class HeaderCell: UICollectionReusableView {
        let label = UILabel(.text(.subheadline, .semibold), .quiet)
        override init(frame: CGRect) {
            super.init(frame: frame)
            label.textAlignment = .right
            label.lineBreakMode = .byTruncatingMiddle
            label.accessibilityTraits = .header
            addSubview(label)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() {
            super.layoutSubviews()
            label.frame = bounds.inset(by: UIEdgeInsets(top: 12, left: 16 + safeAreaInsets.left, bottom: 0, right: 16 + safeAreaInsets.right))
        }
    }

    private final class PageCell: UICollectionViewCell {
        private let image = UIView()
        /// Around the pages being read, clear of the paper.
        private let ring = CAShapeLayer()
        /// Which way its other half is.
        private var lean: CGFloat = 0
        private let number = UILabel(.figures(.footnote), .quiet)
        private let mark = UIImageView(image: UIImage(systemName: "bookmark.fill"))
        private var aspect: CGFloat = 0.7
        private(set) var page = 0
        var picture: Picture? {
            didSet {
                image.layer.contents = picture?.surface
                // Of a long strip, the top.
                let a = picture.map { CGFloat($0.width) / CGFloat($0.height) } ?? 1
                image.layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: a <= 0.4 ? min(1, a / aspect) : 1)
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            image.layer.contentsGravity = .resize
            number.textAlignment = .center
            number.maximumContentSizeCategory = .extraExtraLarge
            mark.tintColor = .words
            mark.contentMode = .scaleAspectFit
            number.layer.cornerRadius = 4
            number.clipsToBounds = true
            ring.lineWidth = 3
            ring.strokeColor = UIColor.words.cgColor
            ring.fillColor = nil
            contentView.layer.addSublayer(ring)
            for v in [image, number, mark] { contentView.addSubview(v) }
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) { fatalError() }

        /// `isLost`: its file cannot be opened. `isBare`: there is no small
        /// picture of it. White paper would look like an empty page of the book.
        func show(page: Int, aspect: CGFloat, isLost: Bool, isBare: Bool, here: Bool, marked: Bool, lean: CGFloat, tone: Tone) {
            self.page = page
            self.aspect = aspect
            picture = nil
            image.backgroundColor = isLost || isBare ? .faint : tone.paper
            self.lean = lean
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.isHidden = !here
            CATransaction.commit()
            number.text = "\(page + 1)"
            number.textColor = here ? .ink : .quiet
            number.backgroundColor = here ? .words : .clear
            mark.isHidden = !marked
            accessibilityLabel = "\(page + 1)ページ" + (isLost ? "、開けません" : "") + (here ? "、いま読んでいるページ" : "") + (marked ? "、しおり" : "")
            accessibilityTraits = here ? [.button, .selected] : .button
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let area = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - 24)
            let w = min(area.width, area.height * aspect), h = w / aspect
            // The two halves nearly touch; other pages keep their distance.
            let x = lean == 0 ? (area.width - w) / 2 : lean < 0 ? -3 : area.width - w + 3
            image.frame = CGRect(x: x, y: area.height - h, width: w, height: h).integral
            let r = image.frame.insetBy(dx: -4, dy: -4), path = UIBezierPath()
            if lean == 0 {
                path.append(UIBezierPath(rect: r))
            } else {
                // Open towards the other half.
                let inner = lean < 0 ? image.frame.minX - 1 : image.frame.maxX + 1, outer = lean < 0 ? r.maxX : r.minX
                path.move(to: CGPoint(x: inner, y: r.minY))
                path.addLine(to: CGPoint(x: outer, y: r.minY))
                path.addLine(to: CGPoint(x: outer, y: r.maxY))
                path.addLine(to: CGPoint(x: inner, y: r.maxY))
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.path = path.cgPath
            CATransaction.commit()
            let n = number.intrinsicContentSize.width + 12
            number.frame = CGRect(x: ((bounds.width - n) / 2).rounded(), y: area.height + 6, width: n, height: 18)
            mark.frame = CGRect(x: image.frame.minX, y: area.height + 4, width: 14, height: 15)
        }
    }
}

extension OverviewController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let g = g as? UIPanGestureRecognizer else { return true }
        let v = g.velocity(in: view)
        return v.y > abs(v.x) && grid.contentOffset.y <= -grid.adjustedContentInset.top + 1
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other === grid.panGestureRecognizer
    }
}
