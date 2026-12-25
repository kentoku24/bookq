import BookqCore
import UIKit

/// The volumes of one work: open one, keep one on the device. While hidden
/// works are revealed, also hide this one or put it back.
@MainActor
final class VolumesController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onOpen: ((Spot) -> Void)?

    private let work: Work
    /// The volumes as they are read, then other files of the same ones.
    private let rows: [[BookSummary]]
    private let account: Account
    private let table = UITableView(frame: .zero, style: .plain)
    private var usage: [LibraryPath: (files: Int, bytes: Int)] = [:]
    private var kept: Set<LibraryPath> = []
    private var shelf: Shelf
    /// What a row says.
    private struct Line: Equatable {
        var state: String
        /// Without one the volume cannot be opened.
        var action: String?
        var isCurrent: Bool
    }
    /// As the table shows them.
    private var lines: [[Line]] = []
    private let more = UIButton()
    private lazy var read = UIButton(primaryAction: UIAction { [weak self] _ in
        guard let self, let s = shelf.start(work) else { return }
        onOpen?(s)
    })

    /// Only looking for a page: the volume in view now.
    private let showing: LibraryPath?

    init(work: Work, account: Account, showing: LibraryPath? = nil) {
        self.work = work
        rows = [work.volumes, work.books.filter(\.isCopy)].filter { !$0.isEmpty }
        self.showing = showing
        self.account = account
        shelf = account.library.shelf
        super.init(nibName: nil, bundle: nil)
        account.originals.progress.listen(self) { [weak self] in self?.count() }
        account.library.changed.listen(self) { [weak self] in
            guard let self else { return }
            // Someone has hidden one of them.
            if self.work.books.contains(where: { account.library.isConcealed($0.path) }) { return dismiss(animated: true) }
            count()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func asSheet() {
        overrideUserInterfaceStyle = .dark
        guard let s = sheetPresentationController else { return }
        // As tall as it needs to be: no volume hides below the edge while
        // there is room.
        let fit = UISheetPresentationController.Detent.custom(identifier: .init("fit")) { [weak self] c in
            guard let self, isViewLoaded, table.bounds.width > 0 else { return c.maximumDetentValue * 0.55 }
            return min(table.frame.minY + table.contentSize.height + 8, c.maximumDetentValue * (work.books.count > 5 ? 0.6 : 1))
        }
        s.detents = work.books.count > 5 ? [fit, .large()] : [fit]
        s.prefersGrabberVisible = true
    }

    /// The volume to point out.
    private var current: LibraryPath? { showing ?? (shelf.lastRead(work) == nil ? nil : shelf.start(work)?.book) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .panel
        view.accessibilityIdentifier = "volumes"
        let title = UILabel(.text(.title3, .semibold), lines: 0)
        title.text = work.title
        title.accessibilityTraits = .header
        let author = UILabel(.text(.subheadline), .quiet, lines: 0)
        author.text = work.author
        author.isHidden = work.author == nil
        let words = UIStackView(arrangedSubviews: [title, author])
        words.axis = .vertical
        words.spacing = 2
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: "ellipsis")
        c.baseForegroundColor = .words
        more.configuration = c
        more.accessibilityLabel = "この作品の操作"
        more.showsMenuAsPrimaryAction = true
        more.setContentHuggingPriority(.required, for: .horizontal)
        more.setContentCompressionResistancePriority(.required, for: .horizontal)
        let head = UIStackView(arrangedSubviews: [words, more])
        head.alignment = .top
        head.spacing = 8
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = .faint
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 72
        table.register(VolumeCell.self, forCellReuseIdentifier: "volume")
        nameRead()
        let top = UIStackView(arrangedSubviews: [head, read])
        top.axis = .vertical
        top.spacing = 14
        for v in [top, table] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 26),
            top.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            top.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            table.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 12),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        count()
    }

    /// The one thing most people come here for, and where it leads.
    private func nameRead() {
        read.isHidden = showing != nil
        guard let s = shelf.start(work), let b = work.books.first(where: { $0.path == s.book }) else {
            read.isHidden = true
            return
        }
        let begun = shelf.page(in: b) != nil && !shelf.isDone(b)
        let words = begun ? "続きを読む" : shelf.isDone(b) ? "もう一度読む" : "読みはじめる"
        let place = [work.books.count > 1 ? b.label : nil, begun ? "\(s.page + 1)ページ" : nil].compactMap { $0 }.joined(separator: " ")
        var c = UIButton.Configuration.filled()
        c.attributedTitle = AttributedString([words, place].filter { !$0.isEmpty }.joined(separator: "  "),
                                             attributes: AttributeContainer([.font: UIFont.text(.body, .semibold)]))
        c.titleLineBreakMode = .byTruncatingMiddle
        c.baseBackgroundColor = .words
        c.baseForegroundColor = .ink
        c.contentInsets = .init(top: 12, leading: 16, bottom: 12, trailing: 16)
        read.configuration = c
        read.accessibilityIdentifier = "readOn"
    }

    private var scrolled = false
    private var shownHeight: CGFloat = 0

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if table.contentSize.height != shownHeight {
            shownHeight = table.contentSize.height
            sheetPresentationController?.invalidateDetents()
        }
        guard !scrolled, table.bounds.height > 0 else { return }
        scrolled = true
        for (s, r) in rows.enumerated() {
            guard let i = r.firstIndex(where: { $0.path == current }), i > 2 || s > 0 else { continue }
            table.layoutIfNeeded()
            table.scrollToRow(at: IndexPath(row: i, section: s), at: .middle, animated: false)
        }
    }

    private func menu() -> UIMenu {
        var actions: [UIAction] = []
        // What will be read from here on, one after the other.
        let first = shelf.start(work).flatMap { s in work.books.first { $0.path == s.book } }
        var all: [BookSummary] = [], at = first
        while let b = at {
            all.append(b)
            at = work.book(after: b.path)
        }
        let ahead = all.map(\.path).filter { !kept.contains($0) }
        if all.count > 1, let first, !ahead.isEmpty {
            let title = first == work.firstBook ? "すべてダウンロード" : "\(first.label)から先をダウンロード"
            actions.append(UIAction(title: title, image: UIImage(systemName: "arrow.down.to.line")) { [weak self] _ in
                self?.keep(ahead, true)
            })
        }
        let mine = work.books.map(\.path).filter(kept.contains)
        if mine.count > 1 {
            actions.append(UIAction(title: "ダウンロードをすべて削除", image: UIImage(systemName: "trash")) { [weak self] _ in
                self?.keep(mine, false)
            })
        }
        if showing != nil { return UIMenu(children: actions) }
        if shelf.reading.contains(where: { $0.work.id == work.id }) {
            actions.append(UIAction(title: "読みかけから外す", image: UIImage(systemName: "tray")) { [weak self] _ in
                guard let self else { return }
                account.library.rest(work)
                dismiss(animated: true)
            })
        }
        if account.library.isRevealed {
            actions.append(work.isHidden
                ? UIAction(title: "棚に戻す", image: UIImage(systemName: "eye")) { [weak self] _ in self?.askToShow() }
                : UIAction(title: "棚から隠す", image: UIImage(systemName: "eye.slash")) { [weak self] _ in self?.askToHide() })
        }
        return UIMenu(children: actions)
    }

    private func askToShow() {
        let others = work.returning(with: account.library.works.filter(\.isHidden))
        ask("「\(work.title)」を棚に戻しますか？", (others.isEmpty ? "" : "同じフォルダにある\(others.names)も一緒に戻ります。")
            + "このサーバーを使う全員の棚に出ます。", "戻す", hides: false)
    }

    private func askToHide() {
        let works = account.library.works.filter { !$0.isHidden }, others = work.leaving(with: works), parts = work.thinning(with: works)
        let along = (others.isEmpty ? "" : "同じフォルダにある\(others.names)も一緒に隠れます。")
            + (parts.isEmpty ? "" : "\(parts.names)は一部の巻が隠れます。")
        ask("「\(work.title)」を棚から隠しますか？", "\(along)このサーバーを使う全員の棚から消えます。全表示モードでいつでも戻せます。",
            "隠す", hides: true)
    }

    private func ask(_ title: String, _ message: String, _ go: String, hides: Bool) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "やめる", style: .cancel))
        a.addAction(UIAlertAction(title: go, style: .default) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.account.client.setHidden(self.work.roots, hides)
                    await self.account.library.refreshAfterChange()
                    self.dismiss(animated: true)
                } catch {
                    let f = UIAlertController(title: hides ? "隠せませんでした" : "棚に戻せませんでした",
                                              message: "サーバーにつながっているときに、もう一度お試しください。", preferredStyle: .alert)
                    f.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(f, animated: true)
                }
            }
        })
        present(a, animated: true)
    }

    private func count() {
        let store = account.store
        Task {
            let (u, k) = await Task.detached { (store.usage(), store.keptBooks()) }.value
            usage = u
            kept = Set(k)
            // Read on elsewhere in the meantime?
            shelf = account.library.shelf
            nameRead()
            let old = lines
            lines = rows.map { $0.map(line) }
            if old.isEmpty {
                table.reloadData()
            } else {
                // Reloading would hand the cells out anew, and a finger that
                // is on a button would lose it.
                table.reconfigureRows(at: lines.enumerated().flatMap { s, r in
                    r.indices.filter { r[$0] != old[s][$0] }.map { IndexPath(row: $0, section: s) }
                })
            }
            let menu = menu()
            more.menu = menu
            more.isHidden = menu.children.isEmpty
        }
    }

    func numberOfSections(in t: UITableView) -> Int { rows.count }
    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { rows[s].count }

    func tableView(_ t: UITableView, heightForHeaderInSection s: Int) -> CGFloat { s == 0 ? 0 : UITableView.automaticDimension }

    func tableView(_ t: UITableView, viewForHeaderInSection s: Int) -> UIView? {
        guard s > 0 else { return nil }
        let v = UIView(), label = UILabel(.text(.subheadline, .semibold), .quiet)
        v.backgroundColor = .panel
        label.text = "同じ巻の別のファイル"
        label.accessibilityTraits = .header
        label.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: v.topAnchor, constant: 18),
            label.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -6),
            label.leadingAnchor.constraint(equalTo: v.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: v.safeAreaLayoutGuide.trailingAnchor, constant: -20),
        ])
        return v
    }

    private func line(_ b: BookSummary) -> Line {
        guard !b.isDamaged else { return Line(state: "ファイルが壊れていて開けません", action: nil, isCurrent: false) }
        let o = account.originals
        let waiting = !o.isOnline || account.library.isStale ? "つながるとダウンロードします" : o.isWaitingForWiFi ? "Wi-Fi につながるとダウンロードします"
            : o.isCramped ? "空き容量が足りません" : "ダウンロード中"
        let files = min(usage[b.path]?.files ?? 0, b.pages), whole = files >= b.pages
        let read = shelf.isDone(b) ? "読了" : shelf.page(in: b).map { "\($0 + 1) / \(b.pages)" }
        let state = whole ? "\(read ?? "\(b.pages)ページ")   \(kept.contains(b.path) ? "ダウンロード済み" : "圏外でも読めます")"
            : kept.contains(b.path) ? [read, "\(waiting) \(files) / \(b.pages)"].compactMap { $0 }.joined(separator: "\n")
            : read ?? "\(b.pages)ページ"
        return Line(state: state, action: !kept.contains(b.path) ? "ダウンロード" : whole ? "削除" : "やめる", isCurrent: current == b.path)
    }

    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let cell = t.dequeueReusableCell(withIdentifier: "volume", for: i) as! VolumeCell
        let b = rows[i.section][i.row], l = line(b)
        cell.accessibilityIdentifier = "volume:\(b.label)"
        cell.show(b, state: l.state, action: l.action, current: l.isCurrent, account.covers)
        cell.onKeep = { [weak self] in self.map { $0.keep([b.path], !$0.kept.contains(b.path)) } }
        return cell
    }

    func tableView(_ t: UITableView, willSelectRowAt i: IndexPath) -> IndexPath? {
        rows[i.section][i.row].isDamaged ? nil : i
    }

    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) {
        let b = rows[i.section][i.row]
        // A finished volume is opened to be read again.
        let page = shelf.isDone(b) ? 0 : shelf.page(in: b) ?? 0
        onOpen?(Spot(book: b.path, page: page))
    }

    private func keep(_ books: [LibraryPath], _ on: Bool) {
        Task {
            await account.keep(books, on)
            count()
        }
    }
}

extension [Work] {
    /// 「潮風」「夜汽車」「灯台」ほか 2 作品
    var names: String {
        prefix(3).map { "「\($0.title)」" }.joined() + (count > 3 ? "ほか \(count - 3) 作品" : "")
    }
}

private final class VolumeCell: UITableViewCell {
    private let cover = UIImageView()
    private let title = UILabel(.text(.body, .medium), lines: 0)
    private let state = UILabel(.figures(.subheadline), .quiet, lines: 0)
    private let keep = UIButton(configuration: .plain())
    private var loading: Task<Void, Never>?
    var onKeep: (() -> Void)?

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        let selected = UIView()
        selected.backgroundColor = UIColor(white: 1, alpha: 0.08)
        selectedBackgroundView = selected
        cover.contentMode = .scaleAspectFit
        let words = UIStackView(arrangedSubviews: [title, state])
        words.axis = .vertical
        words.spacing = 3
        keep.addAction(UIAction { [weak self] _ in self?.onKeep?() }, for: .touchUpInside)
        keep.setContentHuggingPriority(.required, for: .horizontal)
        keep.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [cover, words, keep])
        row.spacing = 14
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            cover.widthAnchor.constraint(equalToConstant: 40),
            cover.heightAnchor.constraint(equalToConstant: 57),
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.trailingAnchor, constant: -8),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Without an `action` it cannot be opened.
    func show(_ b: BookSummary, state text: String, action: String?, current: Bool, _ covers: Covers) {
        title.text = b.label
        title.font = .text(.body, current ? .bold : .medium)
        state.text = text
        title.textColor = action == nil ? .quiet : .words
        selectionStyle = action == nil ? .none : .default
        keep.isHidden = action == nil
        var c = UIButton.Configuration.plain()
        c.attributedTitle = AttributedString(action ?? "", attributes: AttributeContainer([.font: UIFont.text(.subheadline, upTo: .accessibilityMedium)]))
        c.baseForegroundColor = .quiet
        keep.configuration = c
        keep.accessibilityLabel = "\(b.label)を\(action ?? "")"
        loading?.cancel()
        cover.image = covers.ready(b.cover, version: b.v, width: 200)
        if cover.image == nil {
            loading = Task { [weak self] in
                let i = await covers.image(of: b, width: 200)
                if !Task.isCancelled { self?.cover.image = i }
            }
        }
    }
}
