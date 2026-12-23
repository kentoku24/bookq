import BookqCore
import UIKit

/// The volumes of one work: open one, keep one on the device, hide the work.
@MainActor
final class VolumesController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onOpen: ((Spot) -> Void)?

    private let work: Work
    private let account: Account
    private let table = UITableView(frame: .zero, style: .plain)
    private var usage: [LibraryPath: (files: Int, bytes: Int)] = [:]
    private var kept: Set<LibraryPath> = []
    private var shelf: Shelf
    private let more = UIButton()

    /// Only looking for a page: the volume in view now.
    private let showing: LibraryPath?

    init(work: Work, account: Account, showing: LibraryPath? = nil) {
        self.work = work
        self.showing = showing
        self.account = account
        shelf = account.library.shelf
        super.init(nibName: nil, bundle: nil)
        account.originals.progress.listen(self) { [weak self] in self?.count() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func asSheet() {
        overrideUserInterfaceStyle = .dark
        guard let s = sheetPresentationController else { return }
        s.detents = work.books.count > 5 ? [.medium(), .large()] : [.medium()]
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
        for v in [head, table] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 26),
            head.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            head.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            table.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 12),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        count()
    }

    private var scrolled = false

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !scrolled, table.bounds.height > 0 else { return }
        scrolled = true
        if let i = current.flatMap(work.index(of:)), i > 2 {
            table.layoutIfNeeded()
            table.scrollToRow(at: IndexPath(row: i, section: 0), at: .middle, animated: false)
        }
    }

    private func menu() -> UIMenu {
        var actions: [UIAction] = []
        let from = shelf.start(work).flatMap { work.index(of: $0.book) } ?? 0
        let ahead = work.books[from...].filter { !kept.contains($0.path) }.map(\.path)
        if work.books.count > 1, !ahead.isEmpty {
            let title = from == 0 ? "すべて端末に置く" : "\(work.books[from].label) から先を端末に置く"
            actions.append(UIAction(title: title, image: UIImage(systemName: "arrow.down.to.line")) { [weak self] _ in
                self?.keep(ahead, true)
            })
        }
        let mine = work.books.map(\.path).filter(kept.contains)
        if mine.count > 1 {
            actions.append(UIAction(title: "すべて端末から外す", image: UIImage(systemName: "xmark")) { [weak self] _ in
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
        actions.append(UIAction(title: "棚から隠す", image: UIImage(systemName: "eye.slash")) { [weak self] _ in self?.askToHide() })
        return UIMenu(children: actions)
    }

    private func askToHide() {
        let a = UIAlertController(title: "「\(work.title)」を棚から隠しますか？", message: "設定からいつでも戻せます。", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "やめる", style: .cancel))
        a.addAction(UIAlertAction(title: "隠す", style: .default) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.account.client.setHidden(self.work.roots, true)
                    await self.account.library.refresh()
                    self.dismiss(animated: true)
                } catch {
                    let f = UIAlertController(title: "隠せませんでした", message: "サーバーにつながっているときに、もう一度お試しください。",
                                              preferredStyle: .alert)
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
            table.reloadData()
            let menu = menu()
            more.menu = menu
            more.isHidden = menu.children.isEmpty
        }
    }

    func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { work.books.count }

    func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
        let cell = t.dequeueReusableCell(withIdentifier: "volume", for: i) as! VolumeCell
        let b = work.books[i.row]
        let o = account.originals
        let waiting = !o.isOnline ? "つながると端末に入ります" : o.isWaitingForWiFi ? "Wi-Fi につながると端末に入ります"
            : o.isCramped ? "空き容量が足りません" : "端末に入れています"
        let files = min(usage[b.path]?.files ?? 0, b.pages), whole = files >= b.pages
        let read = shelf.isDone(b) ? "読了" : shelf.page(in: b).map { "\($0 + 1) / \(b.pages)" }
        let state = whole ? "\(read ?? "\(b.pages)ページ")   端末にあります"
            : kept.contains(b.path) ? [read, "\(waiting) \(files) / \(b.pages)"].compactMap { $0 }.joined(separator: "\n")
            : read ?? "\(b.pages)ページ"
        cell.show(b, state: state, isKept: kept.contains(b.path), current: current == b.path, account.covers)
        cell.onKeep = { [weak self] in self.map { $0.keep([b.path], !$0.kept.contains(b.path)) } }
        cell.accessibilityIdentifier = "volume:\(b.label)"
        return cell
    }

    func tableView(_ t: UITableView, didSelectRowAt i: IndexPath) {
        let b = work.books[i.row]
        // A finished volume is opened to be read again.
        let page = shelf.isDone(b) ? 0 : shelf.page(in: b) ?? 0
        onOpen?(Spot(book: b.path, page: page))
    }

    private func keep(_ books: [LibraryPath], _ on: Bool) {
        let store = account.store, automatic = Set(account.automatic)
        Task {
            await Task.detached { for b in books { store.setKept(b, on) } }.value
            if !on { for b in books where !automatic.contains(b) { await account.originals.remove(b) } }
            account.keepOnDevice()
            count()
        }
    }
}

private final class VolumeCell: UITableViewCell {
    private let cover = UIImageView()
    private let title = UILabel(.text(.body, .medium), lines: 0)
    private let state = UILabel(.figures(.footnote), .quiet, lines: 0)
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

    func show(_ b: BookSummary, state text: String, isKept: Bool, current: Bool, _ covers: Covers) {
        title.text = b.label
        title.font = .text(.body, current ? .bold : .medium)
        state.text = text
        var c = UIButton.Configuration.plain()
        c.attributedTitle = AttributedString(isKept ? "端末から外す" : "端末に置く", attributes: AttributeContainer([.font: UIFont.text(.footnote, upTo: .accessibilityMedium)]))
        c.baseForegroundColor = isKept ? .quiet : .words
        keep.configuration = c
        loading?.cancel()
        cover.image = covers.ready(b.cover, version: b.v, width: 200)
        if cover.image == nil {
            loading = Task { [weak self] in
                let i = await covers.image(b.cover, version: b.v, width: 200)
                if !Task.isCancelled { self?.cover.image = i }
            }
        }
    }
}
