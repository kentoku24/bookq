import BookqCore
import Foundation

/// What one screenful shows.
struct Leaf: Hashable {
    let book: LibraryPath
    let face: Face
    /// The page after the newest volume.
    var isEnd = false
}

/// One work being read: where the reader is, and what lies on either side.
///
/// This is the only place that knows the page. The pager, the controls, the
/// external screen and the store all take it from here. It has no numbering
/// that spans volumes: every leaf knows its neighbours, and at the end of a
/// volume the neighbour is simply the cover of the next one.
@MainActor
final class ReadingSession {
    let account: Account
    private(set) var work: Work
    private(set) var leaf: Leaf
    private(set) var way: Wayfinder
    private(set) var marks: Set<Int> = []
    /// Where another device went on, while this one is in use.
    struct Elsewhere: Equatable {
        var work: Work
        var spot: Spot
    }
    private(set) var elsewhere: Elsewhere?
    private(set) var paired = false

    /// The place, the marks or the offers changed.
    let changed = Signal()
    /// The leaves around the current one are different now. True when the
    /// reader asked for it and wants to see it on this page, too.
    var onRegroup: ((Bool) -> Void)?
    /// The session moved by itself; show `leaf`.
    var onMove: (() -> Void)?

    private var books: [LibraryPath: LoadedBook] = [:]
    private var loading: [LibraryPath: Task<Void, Never>] = [:]
    private var pins: [LibraryPath: [Int: Pin]] = [:]
    private var lastStamp = 0
    private var closed = false

    /// `stamp`: for a book opened again at launch, what was known then.
    init(account: Account, work: Work, spot: Spot, back: Spot? = nil, stamp: Int? = nil) {
        self.account = account
        self.work = work
        way = Wayfinder(at: back ?? spot)
        leaf = Leaf(book: spot.book, face: Face(first: spot.page, count: 1))
        if back != nil { way.jump(to: spot) }
        ensure(spot.book, now: true)
        leaf = leaf(at: spot)
        way.regroup(to: leaf.face.pages.contains(spot.page) ? spot.page : leaf.face.first)
        refreshMarks()
        account.openWork = work
        account.store.touch(spot.book)
        account.originals.tryAgain()
        lastStamp = stamp ?? newestReading()?.ts ?? 0
        remember()

        account.library.moved.listen(self) { [weak self] in self?.lookElsewhere($0) }
        account.library.changed.listen(self) { [weak self] in self?.refreshWork() }
        account.library.notesChanged.listen(self) { [weak self] in self?.notesChanged() }
        Preferences.shared.changed.listen(self) { [weak self] in self?.preferencesChanged() }

        // Another device went on, and that had not been answered yet.
        if stamp != nil, let r = newestReading(), r.ts > lastStamp { lookElsewhere([r]) }
    }

    /// The reader comes back after a while: what was read elsewhere in the
    /// meantime goes before what is still on this screen.
    func rest() { way.rest() }

    func close() {
        closed = true
        for t in loading.values { t.cancel() }
    }

    // MARK: Books

    subscript(book: LibraryPath) -> LoadedBook? { books[book] }
    var current: LoadedBook { books[leaf.book]! }

    private func install(_ b: LoadedBook, at path: LibraryPath) {
        var b = b
        let known = b.isGuess ? [:] : pins[path] ?? account.library.pins(in: b.book)
        pins[path] = b.isGuess ? nil : known
        b.group(paired: paired, pins: known)
        books[path] = b
    }

    /// Make sure that `path` can be shown, at least roughly, and is on its way
    /// if it is not all there.
    private func ensure(_ path: LibraryPath, now: Bool = false) {
        guard books[path] == nil else { return }
        let trims = Preferences.shared.trims
        var tag: String?
        if let kept = account.store.book(path) {
            install(LoadedBook(kept.book, trims: trims), at: path)
            tag = kept.book.complete ? kept.etag : nil
            if !kept.book.complete { measure(path) }
        } else if let s = work.books.first(where: { $0.path == path }) {
            install(LoadedBook(guessing: s, work: work.title), at: path)
        } else {
            let s = BookSummary(path: path, label: "", pages: 1, cover: path.child(""))
            install(LoadedBook(guessing: s, work: work.title), at: path)
        }
        account.previews.load(books[path]!, soon: now)
        load(path, etag: tag)
    }

    /// The volume was put on the device before the server had looked at all of
    /// its pages. The files here say how large they are.
    private func measure(_ path: LibraryPath) {
        let b = books[path]!, o = account.originals
        let files = b.refs.enumerated().compactMap { i, r in
            r.flatMap { b.book.pages[i].width == 0 && o.has($0) ? (i, o.url($0)) : nil }
        }
        guard !files.isEmpty else { return }
        Task {
            let sizes = await Task.detached { files.compactMap { i, u in Renderer.size(of: u).map { (i, $0) } } }.value
            guard !closed, var book = books[path]?.book, !book.complete, books[path]!.stamp == b.stamp else { return }
            for (i, s) in sizes where book.pages[i].width == 0 {
                book.pages[i].width = Int(s.width)
                book.pages[i].height = Int(s.height)
            }
            arrived(book)
        }
    }

    /// Another volume is about to be looked at.
    func prepare(_ path: LibraryPath) { ensure(path) }

    private func load(_ path: LibraryPath, etag: String?) {
        guard loading[path] == nil else { return }
        loading[path] = Task {
            defer { loading[path] = nil }
            var tag = etag, isWhole = etag != nil, wait = 0, pause = 1.0
            while !Task.isCancelled, !closed {
                do {
                    switch try await account.client.book(path, etag: tag, wait: wait) {
                    case .same:
                        if isWhole { return }
                        // The server has not got to it yet.
                        try? await Task.sleep(for: .seconds(1))
                    case .new(let book, let fresh):
                        guard !book.pages.isEmpty else { return }
                        account.store.keep(book, etag: fresh)
                        arrived(book)
                        if book.complete { return }
                        tag = fresh
                        isWhole = false
                        wait = 25000
                    }
                } catch Client.Failure.status(404) {
                    return
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(for: .seconds(pause))
                    pause = min(30, pause * 2)
                }
            }
        }
    }

    private func arrived(_ book: Book) {
        let old = books[book.path]
        let fresh = LoadedBook(book, trims: Preferences.shared.trims)
        install(fresh, at: book.path)
        account.previews.load(books[book.path]!, soon: book.path == leaf.book)
        guard book.path == leaf.book else {
            onRegroup?(false)
            changed.send()
            return
        }
        // Pages may have been added in front of this one.
        var page = way.here.page
        if let old, !old.isGuess, old.book.pages.indices.contains(page) {
            let name = LibraryPath(old.book.pages[page].name)
            if !book.pages.indices.contains(page) || LibraryPath(book.pages[page].name) != name {
                page = book.pages.firstIndex { LibraryPath($0.name) == name } ?? min(page, book.pages.count - 1)
            }
        }
        refreshMarks()
        regroup(around: page)
    }

    /// The pages pair differently now. What is on screen stays as it is if
    /// it still makes sense; the next turn goes by the new pairs.
    private func regroup(around page: Int) {
        guard !leaf.isEnd else { onRegroup?(false); return }
        let b = current
        let stays = way.moved && Spreads.allows(leaf.face, in: b.book.pages) && leaf.face.pages.contains(page)
            && (leaf.face.count == 1 || paired)
        if !stays { leaf = Leaf(book: leaf.book, face: b.face(with: page)) }
        way.regroup(to: leaf.face.pages.contains(page) ? page : leaf.face.first)
        onRegroup?(false)
        changed.send()
    }

    private func refreshWork() {
        guard let w = account.library.work(with: leaf.book), w != work else { return }
        work = w
        account.openWork = w
        onRegroup?(false)
        changed.send()
    }

    private func notesChanged() {
        pins = [:]
        for path in Array(books.keys) { install(books[path]!, at: path) }
        refreshMarks()
        regroup(around: way.here.page)
    }

    private func preferencesChanged() {
        let trims = Preferences.shared.trims
        var again = false
        for (path, b) in books where !b.isGuess && (b.cropping != .off) != trims {
            let new = LoadedBook(b.book, trims: trims)
            again = again || new.cropping != b.cropping
            install(new, at: path)
        }
        if again { onRegroup?(true) }
    }

    func setPaired(_ on: Bool) {
        guard on != paired else { return }
        paired = on
        for path in Array(books.keys) { install(books[path]!, at: path) }
        guard !leaf.isEnd else { return }
        leaf = Leaf(book: leaf.book, face: current.face(with: way.here.page))
    }

    // MARK: Neighbours

    private func leaf(at spot: Spot) -> Leaf {
        ensure(spot.book)
        return Leaf(book: spot.book, face: books[spot.book]!.face(with: spot.page))
    }

    func leaf(after l: Leaf) -> Leaf? {
        guard !l.isEnd, let b = books[l.book] else { return nil }
        if l.face.last + 1 < b.count { return Leaf(book: l.book, face: b.face(with: l.face.last + 1)) }
        guard let next = work.book(after: l.book) else { return Leaf(book: l.book, face: l.face, isEnd: true) }
        return leaf(at: Spot(book: next.path, page: 0))
    }

    func leaf(before l: Leaf) -> Leaf? {
        guard let b = books[l.book] else { return nil }
        if l.isEnd { return Leaf(book: l.book, face: b.face(with: b.count - 1)) }
        if l.face.first > 0 { return Leaf(book: l.book, face: b.face(with: l.face.first - 1)) }
        guard let p = work.book(before: l.book) else { return nil }
        return leaf(at: Spot(book: p.path, page: .max))
    }

    // MARK: Moving

    /// The reader turned one leaf. The place is on disk when this returns.
    func turned(to new: Leaf, forward: Bool) {
        let old = leaf
        leaf = new
        if elsewhere != nil {
            // Reading on here for a while is an answer, too.
            unanswered += 1
            if unanswered > 8 { elsewhere = nil }
        }
        if new.isEnd {
            changed.send()
            return
        }
        if new.book != old.book {
            refreshMarks()
            account.store.touch(new.book)
        }
        if way.turn(to: spot(of: new), forward: forward) { save() }
        remember()
        changed.send()
    }

    /// What is remembered of a face: the page read first, or the very last
    /// page of the volume, which is what "finished" means everywhere.
    private func spot(of l: Leaf) -> Spot {
        let end = books[l.book]!.count - 1
        return Spot(book: l.book, page: l.face.pages.contains(end) ? end : l.face.first)
    }

    func jump(to spot: Spot) {
        ensure(spot.book)
        let l = leaf(at: spot)
        way.jump(to: Spot(book: l.book, page: l.face.pages.contains(spot.page) ? spot.page : l.face.first))
        show(l)
    }

    func goBack() {
        way.goBack()
        show(leaf(at: way.here))
        save()
    }

    func followElsewhere() {
        guard let e = elsewhere, e.work.id == work.id else { return }
        elsewhere = nil
        way.follow(way.kept)
        way.jump(to: e.spot, sure: true)
        show(leaf(at: e.spot))
    }

    /// Continue here, not at the place the reader came from.
    func settle() {
        guard way.back != nil else { return }
        way.follow(way.here)
        save()
        remember()
        changed.send()
    }

    private func show(_ l: Leaf) {
        let other = l.book != leaf.book
        leaf = l
        if other {
            refreshMarks()
            account.store.touch(l.book)
        }
        remember()
        onMove?()
        changed.send()
    }

    private func save() {
        guard let b = books[way.kept.book]?.book, let at = b.locate(way.kept.page) else { return }
        account.library.record(at.part, page: at.index)
        lastStamp = account.library.readings[at.part.path]?.ts ?? lastStamp
        account.sync.push()
    }

    private func remember() {
        account.open = Account.Open(spot: way.here, back: way.back, reading: true, stamp: lastStamp)
    }

    // MARK: Other devices

    private func newestReading() -> Reading? {
        work.books.flatMap(\.parts).compactMap { account.library.readings[$0.path] }.max { $0.ts < $1.ts }
    }

    private var unanswered = 0

    private func lookElsewhere(_ news: [Reading]) {
        let found = news.compactMap { r -> (index: Int, spot: Spot, ts: Int)? in
            for (i, b) in work.books.enumerated() {
                if let p = b.page(of: r.part, r.page) { return (i, Spot(book: b.path, page: p), r.ts) }
            }
            return nil
        }
        guard let r = found.max(by: { $0.ts < $1.ts }) else { return lookFurther(news) }
        let isNewer = r.ts > lastStamp
        let place: Spot?
        if isNewer {
            lastStamp = r.ts
            place = Shelf(works: [work], readings: account.library.readings).progress(in: work, orLast: true)
        } else {
            // Written before the last turn here, but only known now. Worth a
            // word if it is further on.
            let here = (work.index(of: way.kept.book) ?? 0, way.kept.page)
            place = (r.index, r.spot.page) > here ? r.spot : nil
        }
        guard let place, place != way.kept, !leaf.face.pages.contains(place.page) || place.book != leaf.book else { return }
        if isNewer, !way.moved, way.back == nil {
            way.jump(to: place, sure: true)
            show(leaf(at: place))
        } else {
            offer(Elsewhere(work: work, spot: place))
        }
    }

    /// Someone who has just picked this device up may want to go on with the
    /// other book they had in hand last.
    private func lookFurther(_ news: [Reading]) {
        let library = account.library
        guard !way.moved, way.back == nil, let r = news.max(by: { $0.ts < $1.ts }),
              !library.readings.values.contains(where: { $0.ts > r.ts }),
              let other = library.works.first(where: { $0.books.contains { b in b.parts.contains { $0.path == r.part } } }),
              let spot = library.shelf.progress(in: other, orLast: false) else { return }
        offer(Elsewhere(work: other, spot: spot))
    }

    private func offer(_ e: Elsewhere) {
        elsewhere = e
        unanswered = 0
        changed.send()
    }

    // MARK: Marks and pairs

    private func refreshMarks() {
        marks = current.isGuess ? [] : account.library.marks(in: current.book)
    }

    var isMarked: Bool { leaf.face.pages.contains { marks.contains($0) } }

    func toggleMark() {
        guard !current.isGuess, !leaf.isEnd else { return }
        if isMarked {
            for p in leaf.face.pages where marks.contains(p) { account.library.setMark(false, p, in: current.book) }
        } else {
            account.library.setMark(true, leaf.face.first, in: current.book)
        }
        changed.send()
    }

    /// The reader says how the pages here belong together.
    func correct(_ face: Face) {
        let b = current
        guard !b.isGuess else { return }
        let c = Spreads.correction(face, pageCount: b.count)
        account.library.setPins(c.set, clear: c.clear, in: b.book)
        leaf = Leaf(book: leaf.book, face: current.face(with: face.first))
        way.regroup(to: leaf.face.first)
        onMove?()
        changed.send()
    }

    var hasCorrections: Bool { !(pins[leaf.book] ?? [:]).isEmpty }

    func clearCorrections() {
        account.library.setPins([:], clear: Array((pins[leaf.book] ?? [:]).keys), in: current.book)
        leaf = Leaf(book: leaf.book, face: current.face(with: way.here.page))
        onMove?()
        changed.send()
    }

    // MARK: What to fetch

    /// Pages a fast hand may reach in the next second, nearest first.
    func nearby() -> [(book: LoadedBook, page: Int)] {
        var out: [(book: LoadedBook, page: Int)] = []
        func add(_ l: Leaf?) {
            guard let l, !l.isEnd, let b = books[l.book] else { return }
            out += l.face.pages.map { (b, $0) }
        }
        var ahead: Leaf? = leaf, behind = leaf(before: leaf)
        for i in 0..<9 {
            add(ahead)
            if i < 5 { add(behind) }
            ahead = ahead.flatMap { leaf(after: $0) }
            behind = behind.flatMap { leaf(before: $0) }
        }
        return out
    }

    /// Pages in the order the reader will need them.
    func wants() -> [Originals.Want] {
        var out: [Originals.Want] = []
        func add(_ l: Leaf?, _ u: Originals.Urgency) {
            guard let l, !l.isEnd, let b = books[l.book] else { return }
            for p in l.face.pages { if let r = b.refs[p] { out.append(.init(ref: r, urgency: u)) } }
        }
        add(leaf, .now)
        var ahead = leaf(after: leaf), behind = leaf(before: leaf)
        for i in 0..<(paired ? 5 : 10) {
            add(ahead, .soon)
            if i < 2 { add(behind, .soon) }
            ahead = ahead.flatMap { leaf(after: $0) }
            if i < 1 { behind = behind.flatMap { leaf(before: $0) } }
        }
        func all(_ path: LibraryPath, from: Int, _ u: Originals.Urgency) {
            guard let b = books[path], !b.isGuess else { return }
            for p in from..<max(from, b.count) { if let r = b.refs[p] { out.append(.init(ref: r, urgency: u)) } }
        }
        all(leaf.book, from: leaf.face.last + 1, .rest)
        if let next = work.book(after: leaf.book) {
            ensure(next.path)
            all(next.path, from: 0, .next)
        }
        all(leaf.book, from: 0, .next)
        return out
    }

    // MARK: Words

    /// Which volume that is; empty when the work is a single one.
    func label(_ book: LibraryPath) -> String {
        work.books.count < 2 ? "" : work.books.first { $0.path == book }?.label ?? books[book]?.book.label ?? ""
    }

    /// "48ページ", with the volume when it is not the one on screen.
    func name(_ e: Elsewhere) -> String {
        guard e.work.id != work.id else { return name(e.spot) }
        let book = e.work.books.count > 1 ? e.work.books.first { $0.path == e.spot.book }?.label ?? "" : ""
        return "「\(e.work.title)」\(book) \(e.spot.page + 1)ページ"
    }

    func name(_ spot: Spot) -> String {
        let volume = spot.book == leaf.book || work.books.count < 2 ? "" : label(spot.book) + " "
        return "\(volume)\(spot.page + 1)ページ"
    }

    var chapter: String? {
        let b = current.book
        guard b.parts.count > 1, let t = b.locate(leaf.face.first)?.part.title, !t.isEmpty else { return nil }
        return t
    }
}
