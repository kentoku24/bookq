import BookqCore
import UIKit

/// Where the next book is picked: what is being read, then every cover.
@MainActor
final class ShelfController: UIViewController, UICollectionViewDelegate, UISearchTextFieldDelegate {
    var onOpen: ((Work, Spot) -> Void)?
    var onSettings: (() -> Void)?
    var onSignIn: (() -> Void)?
    var onPair: (() -> Void)?
    /// The line about the other device was touched.
    var onPairNote: (() -> Void)?
    var needsSignIn = false { didSet { if isViewLoaded { showNews() } } }

    private enum Section: Hashable { case reading, more, works }
    private enum Item: Hashable {
        case reading(String)
        case more
        case work(String)
    }

    private let account: Account
    private let name = NameView()
    private static let nameKind = "name"
    private lazy var scenes = Scenes(account: account)
    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: layout())
    private var source: UICollectionViewDiffableDataSource<Section, Item>!
    private var works: [String: Work] = [:]
    private var reading: [String: Ongoing] = [:]
    private var index = TitleIndex([])
    private var indexed = 0
    private var query = ""
    private var showsAll = false
    /// Volumes here, and how many of their pages.
    private var onDevice: [LibraryPath: Int] = [:]
    private let bar = UIView()
    private let field = UISearchTextField()
    private let told = UIStackView()
    private let news = UILabel(.text(.footnote), .quiet, lines: 0)
    private lazy var signIn = UIButton(configuration: .plain(), primaryAction: UIAction { [weak self] _ in self?.onSignIn?() })
    private let empty = UILabel(.text(.body), .quiet, lines: 0)
    private lazy var sort = UIButton.named("並べ替え", "arrow.up.arrow.down") {}
    private lazy var pairing = UIButton.named("ペアリング", "person.2") { [weak self] in self?.onPair?() }
    /// How things stand with the other device.
    private lazy var pairNote = UIButton(configuration: .plain(), primaryAction: UIAction { [weak self] _ in self?.onPairNote?() })

    init(account: Account) {
        self.account = account
        super.init(nibName: nil, bundle: nil)
        account.library.changed.listen(self) { [weak self] in self?.reload() }
        // Comes often while something is fetched; only the line matters here.
        account.originals.progress.listen(self) { [weak self] in
            if let self, isCutOff != wasCutOff { reload() }
        }
        Preferences.shared.changed.listen(self) { [weak self] in self?.toneChanged() }
        account.pair.changed.listen(self) { [weak self] in self?.showPair() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var tone: Tone { .now(Preferences.shared.paper, brightness: UIScreen.main.brightness) }
    private lazy var shownTone = tone

    private func toneChanged() {
        guard tone != shownTone, isViewLoaded else { return }
        shownTone = tone
        reconfigureReading()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .ink
        view.accessibilityIdentifier = "shelf"
        grid.backgroundColor = .clear
        grid.delegate = self
        grid.keyboardDismissMode = .onDrag
        grid.alwaysBounceVertical = true
        let pulled = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.lookForMore() })
        pulled.tintColor = .quiet
        grid.refreshControl = pulled
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)
        makeBar()
        empty.textAlignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -40),
            empty.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -56),
        ])
        name.onPull = { [weak self] in self?.reveal() }
        // The shelf only moves up and down; it waits until this is neither.
        grid.panGestureRecognizer.require(toFail: name.pan)
        makeSource()
        reload()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let inset = bar.bounds.height - view.safeAreaInsets.bottom + 12
        if grid.contentInset.bottom != inset {
            grid.contentInset.bottom = inset
            grid.verticalScrollIndicatorInsets.bottom = inset
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let wasAtTop = isAtTop
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            // The first of them is large on a narrow screen only.
            reconfigureReading()
            if wasAtTop { goToTop() }
        }
    }

    private func makeBar() {
        bar.backgroundColor = .panel
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        field.placeholder = "作品をさがす"
        field.backgroundColor = UIColor(white: 1, alpha: 0.08)
        field.textColor = .words
        field.font = .text(.body)
        field.adjustsFontForContentSizeCategory = true
        field.returnKeyType = .done
        field.autocorrectionType = .no
        field.delegate = self
        field.accessibilityIdentifier = "search"
        field.addAction(UIAction { [weak self] _ in self?.search() }, for: .editingChanged)
        sort.showsMenuAsPrimaryAction = true
        let settings = UIButton.named("設定", "gearshape") { [weak self] in self?.onSettings?() }
        pairing.accessibilityIdentifier = "pairBtn"
        for b in [pairing, sort, settings] { b.setContentHuggingPriority(.required, for: .horizontal) }
        let row = UIStackView(arrangedSubviews: [field, pairing, sort, settings])
        row.spacing = 14
        row.alignment = .center

        // What the reader should know stands above the field, off the covers.
        var c = UIButton.Configuration.filled()
        c.attributedTitle = AttributedString("サインインし直す", attributes: AttributeContainer([.font: UIFont.text(.subheadline, .semibold)]))
        c.baseBackgroundColor = .words
        c.baseForegroundColor = .ink
        signIn.configuration = c
        signIn.setContentHuggingPriority(.required, for: .horizontal)
        signIn.setContentCompressionResistancePriority(.required, for: .horizontal)
        told.addArrangedSubview(news)
        told.addArrangedSubview(signIn)
        told.spacing = 14
        told.alignment = .center
        for v in [told, news, signIn] { v.isHidden = true }
        pairNote.isHidden = true
        pairNote.contentHorizontalAlignment = .leading
        pairNote.accessibilityIdentifier = "pairNote"
        let all = UIStackView(arrangedSubviews: [told, pairNote, row])
        all.axis = .vertical
        all.spacing = 8
        all.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(all)
        let wide = all.leadingAnchor.constraint(equalTo: bar.safeAreaLayoutGuide.leadingAnchor, constant: 16)
        wide.priority = .init(990)
        let low = all.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        low.priority = .defaultHigh
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            all.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            low,
            all.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -6),
            all.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            all.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            wide,
        ])
        sortMenu()
        showPair()
    }

    private func showPair() {
        guard isViewLoaded else { return }
        let pair = account.pair, isOn = pair.member != nil
        pairing.configuration?.image = UIImage(systemName: isOn ? "person.2.fill" : "person.2")
        pairing.isEnabled = isOn || account.originals.isOnline
        var c = UIButton.Configuration.plain()
        c.contentInsets = .init(top: 6, leading: 0, bottom: 6, trailing: 0)
        c.baseForegroundColor = .words
        c.attributedTitle = AttributedString(PairWords.note(pair) ?? "", attributes: AttributeContainer([.font: UIFont.text(.subheadline)]))
        c.image = UIImage(systemName: "chevron.forward")
        c.preferredSymbolConfigurationForImage = .init(textStyle: .caption1)
        c.imagePlacement = .trailing
        c.imagePadding = 6
        pairNote.configuration = c
        pairNote.isHidden = !isOn
    }

    private func sortMenu() {
        let now = Preferences.shared.order
        sort.menu = UIMenu(children: Preferences.Order.allCases.map { o in
            UIAction(title: o.title, state: o == now ? .on : .off) { [weak self] _ in
                Preferences.shared.order = o
                self?.sortMenu()
                self?.reload()
            }
        })
    }

    // MARK: Contents

    private func search() {
        query = field.text ?? ""
        reload()
        grid.setContentOffset(CGPoint(x: 0, y: -grid.adjustedContentInset.top), animated: false)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func reload() {
        guard isViewLoaded, source != nil else { return }
        let library = account.library
        let shelf = library.shelf
        name.isRevealed = library.isRevealed
        works = Dictionary(library.works.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        reading = Dictionary(shelf.reading.map { ($0.work.id, $0) }, uniquingKeysWith: { a, _ in a })
        reindex()

        var s = NSDiffableDataSourceSnapshot<Section, Item>()
        var list = library.works
        // The snapshot takes nothing twice, and ends the app over it.
        func once(_ ids: [String]) -> [String] {
            var seen = Set<String>()
            return ids.filter { seen.insert($0).inserted }
        }
        if query.isEmpty {
            let some = once(shelf.reading.map(\.work.id)).map(Item.reading)
            if !some.isEmpty {
                let few = 1 + 4
                s.appendSections([.reading])
                s.appendItems(showsAll || some.count <= few ? some : Array(some.prefix(few)))
                if some.count > few {
                    s.appendSections([.more])
                    s.appendItems([.more])
                }
            }
        } else {
            list = list.filter { index.matches($0.title, query) || ($0.author.map { index.matches($0, query) } ?? false) }
        }
        switch Preferences.shared.order {
        case .title: list.sort { index.comes($0.title, before: $1.title) }
        case .added:
            let at = Dictionary(list.map { ($0.id, $0.books.map(\.added).max() ?? 0) }, uniquingKeysWith: max)
            list.sort { at[$0.id]! > at[$1.id]! }
        case .read: list.sort { (shelf.lastRead($0) ?? 0) > (shelf.lastRead($1) ?? 0) }
        }
        s.appendSections([.works])
        s.appendItems(once(list.map(\.id)).map(Item.work))
        let had = Set(source.snapshot().itemIdentifiers)
        s.reconfigureItems(s.itemIdentifiers.filter(had.contains))
        // Whoever has not scrolled sees what has come in above.
        let wasAtTop = isAtTop
        source.apply(s, animatingDifferences: false)
        if wasAtTop, !had.isEmpty { goToTop() }
        showNews()

        wasCutOff = isCutOff
        if isCutOff { findLocal() } else { onDevice = [:] }
    }

    /// Hidden works come and go. Only now there is anything to do with them.
    private func reveal() {
        let on = !account.library.isRevealed
        account.library.reveal(on)
        say(on ? "全表示モードにしました。もう一度右端まで引くと戻ります" : "通常モードに戻しました")
    }

    /// Books that were just put into the library's folders.
    private func lookForMore() {
        Task {
            let done = await account.library.lookForMore()
            grid.refreshControl?.endRefreshing()
            // When nothing can be reached, the news say so already.
            if !done, !isCutOff { say("ライブラリを調べ直せませんでした。しばらくしてから、もう一度お試しください") }
        }
    }

    private var isAtTop: Bool { grid.contentOffset.y <= -grid.adjustedContentInset.top + 1 }

    private func goToTop() {
        grid.layoutIfNeeded()
        grid.contentOffset.y = -grid.adjustedContentInset.top
    }

    private func reconfigureReading() {
        var s = source.snapshot()
        guard s.sectionIdentifiers.contains(.reading) else { return }
        s.reconfigureItems(s.itemIdentifiers(inSection: .reading))
        source.apply(s, animatingDifferences: false)
    }

    private var saying: Task<Void, Never>?

    /// For a moment, in place of the news.
    func say(_ words: String) {
        saying?.cancel()
        tell(words)
        UIAccessibility.post(notification: .announcement, argument: words)
        saying = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { saying = nil; showNews() }
        }
    }

    private var wasCutOff = false
    private var isCutOff: Bool { !account.originals.isOnline || account.library.isStale }

    /// Out of reach of the server, only what is on the device can be opened.
    private func findLocal() {
        let store = account.store
        Task {
            let usage = await Task.detached { store.usage() }.value
            // Those that are hidden are not here, as far as anybody can tell.
            let have = usage.filter { account.library.work(with: $0.key) != nil }.mapValues(\.files)
            guard have != onDevice, isCutOff else { return }
            onDevice = have
            var s = source.snapshot()
            s.reconfigureItems(s.itemIdentifiers)
            await source.apply(s, animatingDifferences: false)
            showNews()
        }
    }

    private func reindex() {
        let titles = account.library.works.flatMap { [$0.title, $0.author].compactMap { $0 } }
        guard titles.hashValue != indexed else { return }
        indexed = titles.hashValue
        Task {
            index = await Task.detached(priority: .userInitiated) { TitleIndex(titles) }.value
            reload()
        }
    }

    private func tell(_ words: String?) {
        news.text = words
        news.isHidden = words == nil
        told.isHidden = news.isHidden && signIn.isHidden
    }

    private func showNews() {
        let library = account.library
        signIn.isHidden = !needsSignIn
        showPair()
        guard saying == nil else { return }
        let rest = onDevice.isEmpty ? "" : "。明るい表紙の本は、このまま読めます"
        let words = needsSignIn ? "サインインの期限が切れました\(rest)"
            : isCutOff && library.isLoaded ? "\(account.originals.isOnline ? "サーバーにつながりません" : "圏外です")\(rest)" : nil
        tell(words)
        empty.text = !library.isLoaded ? (library.isStale && !needsSignIn ? "サーバーにつながりません" : nil)
            : library.works.isEmpty ? "まだ本がありません"
            : !query.isEmpty && source.snapshot().numberOfItems == 0 ? "「\(query)」は見つかりませんでした" : nil
    }

    // MARK: Layout

    private func layout() -> UICollectionViewLayout {
        let c = UICollectionViewCompositionalLayoutConfiguration()
        c.interSectionSpacing = 0
        c.boundarySupplementaryItems = [
            .init(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(48)),
                  elementKind: Self.nameKind, alignment: .top),
        ]
        return UICollectionViewCompositionalLayout(sectionProvider: { [weak self] i, env in
            guard let self, let section = source.sectionIdentifier(for: i) else { return nil }
            let width = env.container.effectiveContentSize.width
            let side: CGFloat = 16
            switch section {
            case .reading: return readingLayout(width - side * 2, side)
            case .more:
                let s = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44))
                let sec = NSCollectionLayoutSection(group: .horizontal(layoutSize: s, subitems: [NSCollectionLayoutItem(layoutSize: s)]))
                sec.contentInsets = .init(top: 0, leading: side, bottom: 0, trailing: side)
                return sec
            case .works:
                let columns = max(3, Int((width / 158).rounded(.down)))
                let gap: CGFloat = 14
                let w = ((width - side * 2 - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(w), heightDimension: .estimated(w * 1.42 + 50)))
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(w * 1.42 + 50)),
                    repeatingSubitem: item, count: columns)
                group.interItemSpacing = .fixed(gap)
                let sec = NSCollectionLayoutSection(group: group)
                sec.interGroupSpacing = 22
                sec.contentInsets = .init(top: 16, leading: side, bottom: 24, trailing: side)
                if source.snapshot().sectionIdentifiers.contains(.reading) { sec.boundarySupplementaryItems = [head()] }
                return sec
            }
        }, configuration: c)
    }

    /// The last book large, the others smaller beneath it; on a wide screen
    /// all of one size.
    private func readingLayout(_ width: CGFloat, _ side: CGFloat) -> NSCollectionLayoutSection {
        let gap: CGFloat = 14
        func cell(_ w: CGFloat) -> NSCollectionLayoutItem {
            NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(w.rounded(.down)),
                                                     heightDimension: .estimated(w * 9 / 16 + 52)))
        }
        func row(_ items: [NSCollectionLayoutItem], _ w: CGFloat) -> NSCollectionLayoutGroup {
            let g = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .absolute(width), heightDimension: .estimated(w * 9 / 16 + 52)), subitems: items)
            g.interItemSpacing = .fixed(gap)
            return g
        }
        let group: NSCollectionLayoutGroup
        if width < 620 {
            let half = (width - gap) / 2
            let pair = row([cell(half), cell(half)], half)
            let n = max(0, (showsAll ? reading.count : min(reading.count, 5)) - 1)
            let rows = [row([cell(width)], width)] + Array(repeating: pair, count: (n + 1) / 2)
            group = .vertical(layoutSize: .init(widthDimension: .absolute(width), heightDimension: .estimated(300 + CGFloat(n) * 80)),
                              subitems: rows)
            group.interItemSpacing = .fixed(18)
        } else {
            // Low and wide, a phone on its side: covers stay in view below.
            let columns = width > 1000 || view.bounds.height < 500 ? 3 : 2
            let w = (width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            group = row(Array(repeating: cell(w), count: columns), w)
        }
        let s = NSCollectionLayoutSection(group: group)
        s.interGroupSpacing = 18
        s.contentInsets = .init(top: 10, leading: side, bottom: 12, trailing: side)
        s.boundarySupplementaryItems = [head()]
        return s
    }

    private func head() -> NSCollectionLayoutBoundarySupplementaryItem {
        .init(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(30)),
              elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
    }

    // MARK: Cells

    private func makeSource() {
        let scene = UICollectionView.CellRegistration<SceneCell, String> { [weak self] cell, i, id in
            guard let self, let p = reading[id] else { return }
            let large = i.item == 0 && grid.bounds.width < 652
            cell.show(p, large: large, here: isCutOff ? onDevice[p.spot.book] ?? 0 : nil)
            let width = Int((large ? grid.bounds.width - 32 : 420) * max(traitCollection.displayScale, 1))
            let tone = tone
            cell.load { [scenes] in await scenes.image(p, width: width, aspect: 16 / 9, tone: tone) }
            cell.onMore = { [weak self] in self?.showVolumes(p.work) }
            cell.accessibilityIdentifier = "reading:\(p.work.title)"
        }
        let cover = UICollectionView.CellRegistration<CoverCell, String> { [weak self] cell, _, id in
            guard let self, let w = works[id] else { return }
            let start = account.library.shelf.start(w)
            let shown = w.books.first { $0.path == start?.book } ?? w.books[0]
            let shelf = account.library.shelf
            cell.show(w, cover: shown, account.covers, isRead: w.lastBook.map(shelf.isDone) == true,
                      dim: isCutOff && !w.books.contains { self.onDevice[$0.path] != nil })
            cell.onMore = { [weak self] in self?.showVolumes(w) }
            cell.accessibilityIdentifier = "work:\(w.title)"
        }
        let more = UICollectionView.CellRegistration<MoreCell, Int> { cell, _, n in cell.label.text = "読みかけをすべて見る (\(n))" }
        source = .init(collectionView: grid) { [weak self] c, i, item in
            switch item {
            case .reading(let id): c.dequeueConfiguredReusableCell(using: scene, for: i, item: id)
            case .work(let id): c.dequeueConfiguredReusableCell(using: cover, for: i, item: id)
            case .more: c.dequeueConfiguredReusableCell(using: more, for: i, item: self?.reading.count ?? 0)
            }
        }
        let head = UICollectionView.SupplementaryRegistration<HeadView>(elementKind: UICollectionView.elementKindSectionHeader) {
            [weak self] v, _, i in
            v.label.text = self?.source.sectionIdentifier(for: i.section) == .reading ? "続きを読む" : "すべての作品"
        }
        let top = UICollectionView.SupplementaryRegistration<UICollectionReusableView>(elementKind: Self.nameKind) { [name] v, _, _ in
            guard name.superview !== v else { return }
            name.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(name)
            NSLayoutConstraint.activate([
                name.topAnchor.constraint(equalTo: v.topAnchor),
                name.bottomAnchor.constraint(equalTo: v.bottomAnchor),
                name.leadingAnchor.constraint(equalTo: v.safeAreaLayoutGuide.leadingAnchor),
                name.trailingAnchor.constraint(equalTo: v.safeAreaLayoutGuide.trailingAnchor),
            ])
        }
        source.supplementaryViewProvider = { c, kind, i in
            kind == Self.nameKind ? c.dequeueConfiguredReusableSupplementary(using: top, for: i)
                : c.dequeueConfiguredReusableSupplementary(using: head, for: i)
        }
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.35
        grid.addGestureRecognizer(hold)
    }

    func collectionView(_ c: UICollectionView, didSelectItemAt i: IndexPath) {
        field.resignFirstResponder()
        switch source.itemIdentifier(for: i) {
        case .reading(let id): if let p = reading[id] { open(p.work, p.spot) }
        case .work(let id):
            guard let w = works[id] else { break }
            // Without a single volume that can be opened, the list says why.
            if let s = account.library.shelf.start(w) { open(w, s) } else { showVolumes(w) }
        case .more:
            showsAll.toggle()
            reload()
            grid.collectionViewLayout.invalidateLayout()
        case nil: break
        }
    }

    /// A book that is neither here nor within reach stays closed, and the
    /// shelf says why.
    private func open(_ w: Work, _ spot: Spot) {
        guard isCutOff, onDevice[spot.book] == nil else { onOpen?(w, spot); return }
        let store = account.store
        Task {
            // The line may have gone only just now.
            if await Task.detached(operation: { store.usage()[spot.book] != nil }).value { onOpen?(w, spot); return }
            await account.library.refresh()
            guard !account.library.isConcealed(spot.book) else { return }
            if !isCutOff { onOpen?(w, spot); return }
            say("「\(w.title)」はまだ端末にありません。サーバーにつながると読めます")
        }
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let i = grid.indexPathForItem(at: g.location(in: grid)) else { return }
        switch source.itemIdentifier(for: i) {
        case .reading(let id): if let p = reading[id] { showVolumes(p.work) }
        case .work(let id): if let w = works[id] { showVolumes(w) }
        default: break
        }
    }

    private func showVolumes(_ w: Work) {
        guard presentedViewController == nil else { return }
        let v = VolumesController(work: w, account: account)
        v.onOpen = { [weak self] spot in
            self?.dismiss(animated: true)
            self?.open(w, spot)
        }
        v.asSheet()
        present(v, animated: true)
    }
}

// MARK: Cells

/// The strip of panels where reading stopped.
private final class SceneCell: UICollectionViewCell {
    private let image = UIView()
    private let title = UILabel(.text(.headline, .semibold), lines: 2)
    private let place = UILabel(.figures(.subheadline), .quiet, lines: 2)
    private var loading: Task<Void, Never>?
    private var shown = ""
    var onMore: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        image.backgroundColor = .panel
        image.layer.contentsGravity = .resizeAspectFill
        image.clipsToBounds = true
        let words = UIStackView(arrangedSubviews: [title, place])
        words.axis = .vertical
        words.spacing = 2
        words.isUserInteractionEnabled = true
        words.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(more)))
        for v in [image, words] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        let ratio = image.heightAnchor.constraint(equalTo: image.widthAnchor, multiplier: 9 / 16)
        ratio.priority = .init(999)
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: contentView.topAnchor),
            image.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            image.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            ratio,
            words.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 8),
            words.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            words.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            words.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "巻の一覧") { [weak self] _ in self?.onMore?(); return true }]
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func more() { onMore?() }

    /// `here`: the pages on the device, when only those can be read.
    func show(_ p: Ongoing, large: Bool, here: Int?) {
        let now = "\(p.work.id)\0\(p.spot.book.raw)\0\(p.spot.page)"
        if now != shown { image.layer.contents = nil }
        shown = now
        title.font = large ? .text(.title3, .semibold) : .text(.subheadline, .semibold)
        title.text = p.work.title
        place.font = large ? .figures(.subheadline) : .figures(.footnote)
        let volume = p.work.books.count > 1 ? p.book.label + "  " : ""
        place.text = p.isFresh ? "\(volume)はじめから" : "\(volume)\(p.spot.page + 1) / \(p.book.pages)"
        if let here, here > 0, here < p.book.pages { place.text! += "  端末に\(here)ページ" }
        if p.work.isHidden { place.text! += "  非表示" }
        contentView.alpha = here == 0 ? 0.4 : p.work.isHidden ? 0.55 : 1
        accessibilityLabel = "続きを読む、\(p.work.title)、\(volume)\(p.isFresh ? "はじめから" : "\(p.spot.page + 1)ページ")"
            + (p.work.isHidden ? "、非表示" : "")
    }

    func load(_ get: @escaping @MainActor () async -> Picture?) {
        loading?.cancel()
        loading = Task { [weak self] in
            let p = await get()
            guard !Task.isCancelled, let self, let p else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            image.layer.contents = p.surface
            CATransaction.commit()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        image.layer.contents = nil
        shown = ""
    }

    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? 0.7 : 1 } }
}

/// A cover standing on the shelf, at its own proportions, with nothing on it.
private final class CoverCell: UICollectionViewCell {
    /// Lays the cover on the shelf's edge, whatever its proportions.
    private final class Stand: UIView {
        let image = UIImageView()
        override func layoutSubviews() {
            super.layoutSubviews()
            let a = image.image.map { $0.size.width / max($0.size.height, 1) } ?? 0.704
            let w = min(bounds.width, bounds.height * a), h = w / a
            image.frame = CGRect(x: 0, y: bounds.height - h, width: w, height: h)
        }
    }

    private let box = Stand()
    private var image: UIImageView { box.image }
    private let title = UILabel(.text(.footnote, .medium), lines: 2)
    private let count = UILabel(.figures(.footnote), .quiet)
    private var loading: Task<Void, Never>?
    private var shown: String?
    private var shape: NSLayoutConstraint?
    var onMore: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        image.backgroundColor = .panel
        image.contentMode = .scaleToFill
        let words = UIStackView(arrangedSubviews: [title, count])
        words.axis = .vertical
        words.spacing = 1
        words.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(more)))
        box.addSubview(image)
        for v in [box, words] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        let ratio = box.heightAnchor.constraint(equalTo: box.widthAnchor, multiplier: 1.42)
        ratio.priority = .init(999)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: contentView.topAnchor),
            box.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            ratio,
            words.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 7),
            words.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            words.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            words.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "巻の一覧") { [weak self] _ in self?.onMore?(); return true }]
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func more() { onMore?() }

    func show(_ w: Work, cover b: BookSummary, _ covers: Covers, isRead: Bool, dim: Bool) {
        title.text = w.title
        let n = w.volumes.count, isLost = w.firstBook == nil
        count.text = [w.isHidden ? "非表示" : nil, n > 1 ? "\(n)冊" : nil, isLost ? "開けません" : isRead ? "読了" : nil].compactMap { $0 }.joined(separator: "  ")
        count.isHidden = count.text!.isEmpty
        contentView.alpha = dim ? 0.35 : w.isHidden ? 0.55 : 1
        accessibilityLabel = "\(w.title)、\(n)冊" + (w.isHidden ? "、非表示" : "") + (isLost ? "、開けません" : isRead ? "、読了" : "") + (dim ? "、いまは読めません" : "")
        let key = b.cover.raw + b.v
        guard key != shown else { return }
        shown = key
        loading?.cancel()
        if let ready = covers.ready(b.cover, version: b.v) {
            put(ready)
            return
        }
        image.image = nil
        box.setNeedsLayout()
        loading = Task { [weak self] in
            let i = await covers.image(of: b)
            guard !Task.isCancelled, let self, let i else { return }
            put(i)
            image.alpha = 0
            UIView.animate(withDuration: 0.15, delay: 0, options: .allowUserInteraction) { self.image.alpha = 1 }
        }
    }

    private func put(_ i: UIImage) {
        image.image = i
        box.setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loading?.cancel()
        image.image = nil
        shown = nil
    }

    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? 0.7 : 1 } }
}

/// The app's name, at the head of the shelf. Pulled to the right edge of the
/// screen it reveals hidden works, and the next time hides them again. The app
/// never says so before somebody has done it.
final class NameView: UIView, UIGestureRecognizerDelegate {
    var onPull: (() -> Void)?
    private(set) lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(pulled))
    private let label = UILabel(.text(.title3, .bold))
    /// So much of the way across the window.
    private static let far = 0.9

    var isRevealed = false {
        didSet {
            label.textColor = isRevealed ? UIColor(red: 0.95, green: 0.36, blue: 0.33, alpha: 1) : .words
            label.accessibilityValue = isRevealed ? "全表示モード" : nil
            label.accessibilityCustomActions = isRevealed
                ? [UIAccessibilityCustomAction(name: "通常モードに戻す") { [weak self] _ in self?.onPull?(); return true }] : nil
        }
    }

    init() {
        super.init(frame: .zero)
        label.text = "bookq"
        label.isUserInteractionEnabled = true
        label.accessibilityTraits = .header
        label.accessibilityIdentifier = "name"
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        label.addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Rightwards, or it is the shelf that is being moved.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return super.gestureRecognizerShouldBegin(g) }
        let t = pan.translation(in: window)
        return t.x > 1.2 * abs(t.y)
    }

    @objc private func pulled() {
        switch pan.state {
        case .began, .changed: label.transform = CGAffineTransform(translationX: max(pan.translation(in: window).x, 0), y: 0)
        case .ended, .cancelled, .failed:
            let isFar = pan.state == .ended && window.map { pan.location(in: $0).x >= $0.bounds.width * Self.far } == true
            UIView.animate(springDuration: 0.3, bounce: 0) { self.label.transform = .identity }
            if isFar { onPull?() }
        default: break
        }
    }
}

private final class HeadView: UICollectionReusableView {
    let label = UILabel(.text(.subheadline, .semibold), .quiet)

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.accessibilityTraits = .header
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class MoreCell: UICollectionViewCell {
    let label = UILabel(.text(.subheadline), .quiet)

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            label.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }
    override var accessibilityLabel: String? { get { label.text } set {} }
}
