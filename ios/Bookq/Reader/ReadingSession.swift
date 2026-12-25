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
    /// The volume was hidden.
    var onConceal: (() -> Void)?

    private var books: [LibraryPath: LoadedBook] = [:]
    private var loading: [LibraryPath: Task<Void, Never>] = [:]
    /// These have changed since the server was asked. Its answer decides
    /// nothing, and they are loaded once more.
    private var again: Set<LibraryPath> = []
    /// Volumes whose list of pages is the one the server has. Others may have
    /// changed since they were last read here.
    private var verified: Set<LibraryPath> = []
    /// Places that the list here does not have; the one on its way may. Until
    /// then they bear a number beyond its end.
    private var awaited: [Spot: (part: LibraryPath, index: Int)] = [:]
    /// Read from the files here, for pages the server has not looked at yet.
    private var sizes: [String: CGSize] = [:]
    private var resizing: Task<Void, Never>?
    private var pins: [LibraryPath: [Int: Pin]] = [:]
    private var lastStamp = 0
    private var closed = false

    /// `stamp`: for a book opened again at launch, what was known then.
    init(account: Account, work: Work, spot: Spot, back: Spot? = nil, stamp: Int? = nil) {
        self.account = account
        self.work = work
        depths = account.store.value("depths") ?? []
        way = Wayfinder(at: spot)
        leaf = Leaf(book: spot.book, face: Face(first: spot.page, count: 1))
        ensure(spot.book, now: true)
        let here = stamp == nil ? place(spot) : reopened(spot)
        way = Wayfinder(at: back.map(reopened) ?? here)
        if back != nil { way.jump(to: here) }
        leaf = leaf(at: here)
        if !isStandIn { way.regroup(to: leaf.face.pages.contains(here.page) ? here.page : leaf.face.first) }
        refreshMarks()
        account.openWork = work
        account.store.touch(spot.book)
        account.originals.tryAgain()
        lastStamp = stamp ?? newestReading()?.ts ?? 0
        remember()

        account.originals.arrived.listen(self) { [weak self] in self?.landed($0) }
        account.library.moved.listen(self) { [weak self] in self?.lookElsewhere($0) }
        account.library.changed.listen(self) { [weak self] in self?.refreshWork() }
        account.library.notesChanged.listen(self) { [weak self] in self?.notesChanged() }
        Preferences.shared.changed.listen(self) { [weak self] in self?.preferencesChanged() }

        // Another device went on, and that had not been answered yet.
        if stamp != nil { lookAgain() }
    }

    /// The reader comes back after a while: what was read elsewhere in the
    /// meantime goes before what is still on this screen.
    func rest() { way.rest() }

    func close() {
        closed = true
        for t in loading.values { t.cancel() }
        resizing?.cancel()
    }

    // MARK: Books

    subscript(book: LibraryPath) -> LoadedBook? { books[book] }
    var current: LoadedBook { books[leaf.book]! }

    private func install(_ b: LoadedBook, at path: LibraryPath) {
        var b = sized(b)
        let known = b.isGuess ? [:] : pins[path] ?? account.library.pins(in: b.book)
        pins[path] = b.isGuess ? nil : known
        b.group(paired: paired, pins: known)
        books[path] = b
    }

    /// Make sure that `path` can be shown, at least roughly, and is on its way
    /// if it is not all there.
    private func ensure(_ path: LibraryPath, now: Bool = false) {
        if let b = books[path] { return account.previews.load(b, soon: now) }
        let trims = Preferences.shared.trims
        var tag: String?
        if let kept = account.store.book(path) {
            install(LoadedBook(kept.book, trims: trims), at: path)
            tag = Self.tag(kept)
            measure(path)
        } else if let s = work.books.first(where: { $0.path == path }) {
            install(LoadedBook(guessing: s, work: work.title), at: path)
        } else {
            let s = BookSummary(path: path, label: "", pages: 1, cover: path.child(""))
            install(LoadedBook(guessing: s, work: work.title), at: path)
        }
        account.previews.load(books[path]!, soon: now)
        load(path, etag: tag)
    }

    private static func tag(_ kept: (book: Book, etag: String?)) -> String? { kept.book.complete ? kept.etag : nil }

    /// The server may have another list now. One that is on its way may be
    /// from before that.
    private func reload(_ path: LibraryPath) {
        verified.remove(path)
        guard loading[path] == nil else { again.insert(path); return }
        // Another list may have been put on the device in the meantime.
        load(path, etag: account.store.book(path).flatMap { $0.book == books[path]?.book ? Self.tag($0) : nil })
    }

    // MARK: Places and lists

    /// What is on screen only stands in for the page they want.
    private var isStandIn: Bool { awaited[way.here] != nil }

    /// Where `spot` is in the list here. The shelf counts the pages as the
    /// server does now.
    private func place(_ spot: Spot) -> Spot {
        ensure(spot.book)
        guard let b = books[spot.book],
              let at = work.books.first(where: { $0.path == spot.book })?.locate(spot.page) else { return spot }
        if verified.contains(spot.book) || has(b.book, at.part.path, at.index) {
            return Spot(book: spot.book, page: b.book.page(of: at.part.path, at.index) ?? min(spot.page, b.count - 1))
        }
        return wait(for: at.part.path, at.index, in: spot.book, near: spot.page)
    }

    /// The list here and the shelf may count the pages of `part` differently.
    /// Then the record says which of them `index` goes by.
    private func has(_ book: Book, _ part: LibraryPath, _ index: Int) -> Bool {
        guard let here = book.parts.first(where: { $0.path == part }), index < here.pages else { return false }
        guard let there = work.books.first(where: { $0.path == book.path })?.parts.first(where: { $0.path == part }),
              there.pages != here.pages, let r = account.library.readings[part] else { return true }
        return r.page != index || r.total != there.pages
    }

    private func wait(for part: LibraryPath, _ index: Int, in book: LibraryPath, near page: Int) -> Spot {
        if let known = awaited.first(where: { $0.key.book == book && $0.value == (part, index) }) { return known.key }
        var there = Spot(book: book, page: max(page, books[book]!.count))
        while awaited[there] != nil { there.page += 1 }
        awaited[there] = (part, index)
        return there
    }

    /// The same for a place from the last time, which the list had already,
    /// or did not have yet.
    private func reopened(_ spot: Spot) -> Spot {
        guard let b = books[spot.book], spot.page >= b.count else { return spot }
        let p = Shelf(works: [work], readings: account.library.readings).progress(in: work, orLast: true)
        return place(p?.book == spot.book ? p! : spot)
    }

    /// The page to show for `spot`: itself, or the nearest one there is.
    private func shown(_ spot: Spot) -> Int {
        awaited[spot].flatMap { books[spot.book]?.book.page(of: $0.part, $0.index) } ?? spot.page
    }

    /// The number of that page on the shelf.
    private func counted(_ spot: Spot) -> Int {
        guard let at = awaited[spot] ?? books[spot.book]?.book.locate(spot.page).map({ ($0.part.path, $0.index) }) else { return spot.page }
        return work.books.first { $0.path == spot.book }?.page(of: at.part, at.index) ?? spot.page
    }

    /// Another list took the place of `old`, or `old` is all there is.
    private func recount(_ path: LibraryPath, from old: LoadedBook?) {
        let book = books[path]!.book, before = awaited
        awaited = awaited.filter { $0.key.book != path }
        way.recount(path) { page in
            if let a = before[Spot(book: path, page: page)] {
                guard verified.contains(path) || has(book, a.part, a.index) else {
                    return wait(for: a.part, a.index, in: path, near: page).page
                }
                return book.page(of: a.part, a.index) ?? min(page, book.pages.count - 1)
            }
            guard let old, !old.isGuess else {
                return old?.book.locate(page).flatMap { book.page(of: $0.part.path, $0.index) } ?? min(page, book.pages.count - 1)
            }
            return book.page(page, of: old.book)
        }
    }

    /// The server has no other list. What this one does not have is not there.
    private func confirm(_ path: LibraryPath) {
        guard !closed, !again.contains(path) else { return }
        verified.insert(path)
        guard awaited.keys.contains(where: { $0.book == path }) else { return }
        let page = shown(way.here)
        recount(path, from: books[path])
        if path == leaf.book { regroup(moved: shown(way.here) != page) }
        remember()
    }

    // MARK: Sizes

    // The server looks at a volume when it is opened for the first time, and
    // pages come faster than it says how large they are. Some it may not have
    // been able to read when it did. A page drawn in the wrong shape is seen
    // at once; the files say it, too.

    private func sized(_ b: LoadedBook) -> LoadedBook {
        guard !b.isGuess, !sizes.isEmpty else { return b }
        var book = b.book
        for (i, r) in b.refs.enumerated() where book.pages[i].width == 0 {
            guard let r, let s = sizes[r.name] else { continue }
            book.pages[i].width = Int(s.width)
            book.pages[i].height = Int(s.height)
        }
        return book == b.book ? b : LoadedBook(book, trims: Preferences.shared.trims)
    }

    /// Pages of `b` that are here without anyone knowing their size.
    private func unsized(_ b: LoadedBook, _ pages: Range<Int>) -> [(name: String, url: URL)] {
        guard !b.isGuess else { return [] }
        return pages.clamped(to: 0..<b.count).compactMap { i in
            guard b.book.pages[i].width == 0, let r = b.refs[i], sizes[r.name] == nil, account.originals.has(r) else { return nil }
            return (r.name, account.originals.url(r))
        }
    }

    /// At once for what is on screen.
    private func peek(_ b: LoadedBook) {
        guard b.book.path == leaf.book else { return }
        for f in unsized(b, leaf.face.pages) { sizes[f.name] = Renderer.size(of: f.url) }
    }

    private func measure(_ path: LibraryPath, _ pages: Range<Int> = 0..<Int.max) {
        guard let b = books[path] else { return }
        let files = unsized(b, pages)
        guard !files.isEmpty else { return }
        Task {
            let found = await Task.detached { files.compactMap { f in Renderer.size(of: f.url).map { (f.name, $0) } } }.value
            guard !closed, !found.isEmpty else { return }
            sizes.merge(found) { $1 }
            reshape(path)
        }
    }

    private func reshape(_ path: LibraryPath) {
        guard let b = books[path], b.book.lacksSizes else { return }
        install(b, at: path)
        path == leaf.book ? regroup() : onRegroup?(false)
    }

    private func landed(_ ref: PageRef) {
        guard !closed, let b = books[ref.book], !b.isGuess, b.book.lacksSizes else { return }
        if ref.book == leaf.book, leaf.face.pages.contains(where: { b.refs.indices.contains($0) && b.refs[$0] == ref }) {
            let known = sizes.count
            peek(b)
            if sizes.count != known { reshape(ref.book) }
            return
        }
        if ref.book == leaf.book { measureNearby() }
    }

    /// The pages that come next, a few at a time. The server knows the rest
    /// before anyone gets there.
    private func measureNearby() {
        guard resizing == nil, !current.isGuess, current.book.lacksSizes else { return }
        resizing = Task {
            try? await Task.sleep(for: .milliseconds(150))
            resizing = nil
            if !Task.isCancelled { measure(leaf.book, max(0, leaf.face.first - 3)..<(leaf.face.last + 12)) }
        }
    }

    /// Another volume is about to be looked at.
    func prepare(_ path: LibraryPath) { ensure(path) }

    private func load(_ path: LibraryPath, etag: String?) {
        guard loading[path] == nil else { return }
        loading[path] = Task {
            defer {
                loading[path] = nil
                if again.remove(path) != nil, !closed { reload(path) }
            }
            var tag = etag, isWhole = etag != nil, isListed = false, pause = 1.0
            while !Task.isCancelled, !closed {
                again.remove(path)
                // The server looks first at what was waited for last. That is
                // the volume on screen, not the ones around it.
                let wait = isListed && path == leaf.book ? 25000 : 0
                do {
                    switch try await account.client.book(path, etag: tag, wait: wait) {
                    case .same:
                        confirm(path)
                        if isWhole { return }
                        // The server has not got to it yet.
                        try? await Task.sleep(for: .seconds(1))
                    case .new(let book, let fresh):
                        // It may have some again later. Nothing is decided.
                        guard !book.pages.isEmpty else { return }
                        let all = account.store.take(book, etag: fresh)
                        if all.complete, !book.complete, let b = books[path], !b.isGuess, b.book.complete, b.book.hasPages(of: all) {
                            // It looks at them anew, and knows less than is known here.
                            confirm(path)
                        } else {
                            let had = books[path]?.stamp
                            arrived(all)
                            if books[path]?.stamp != had { await account.originals.tidy(path) }
                        }
                        if book.complete { return }
                        tag = fresh
                        isWhole = false
                        isListed = true
                    }
                    if path != leaf.book { try? await Task.sleep(for: .seconds(2)) }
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

    /// The server told more about a volume.
    func arrived(_ book: Book) {
        let old = books[book.path], page = shown(way.here)
        let fresh = LoadedBook(book, trims: Preferences.shared.trims)
        peek(fresh)
        // They go by the number of the page.
        pins[book.path] = nil
        install(fresh, at: book.path)
        if !again.contains(book.path) { verified.insert(book.path) }
        recount(book.path, from: old)
        remember()
        measure(book.path)
        account.previews.load(books[book.path]!, soon: book.path == leaf.book)
        guard book.path == leaf.book else {
            onRegroup?(false)
            changed.send()
            return
        }
        refreshMarks()
        // Pages may have been added in front of this one.
        regroup(moved: shown(way.here) != page)
    }

    /// The pages pair differently now. What is on screen stays as it is if
    /// it still makes sense; the next turn goes by the new pairs. `moved`: it
    /// has another number, or another page belongs there.
    private func regroup(moved: Bool = false) {
        let b = current, page = shown(way.here), face = b.face(with: page)
        if leaf.isEnd, face.last >= b.count - 1 {
            // Past the last page, whichever that is now.
            leaf = Leaf(book: leaf.book, face: b.face(with: b.count - 1), isEnd: true)
            onRegroup?(false)
            changed.send()
            return
        }
        // Someone at the end goes back to the page they had read last when
        // there is more after it.
        let stays = way.moved && !moved && !leaf.isEnd && Spreads.allows(leaf.face, in: b.book.pages)
            && leaf.face.pages.contains(page) && (leaf.face.count == 1 || paired)
        if !stays { leaf = Leaf(book: leaf.book, face: face) }
        if !isStandIn { way.regroup(to: leaf.face.pages.contains(page) ? page : leaf.face.first) }
        moved ? onMove?() : onRegroup?(false)
        changed.send()
    }

    private func refreshWork() {
        let library = account.library
        guard let w = library.work(with: leaf.book) else {
            // One that is only gone from the library is read to the end.
            if library.isConcealed(leaf.book) { onConceal?() }
            return
        }
        // No way leads to what has been hidden meanwhile.
        if let e = elsewhere, library.isConcealed(e.spot.book) {
            elsewhere = nil
            changed.send()
        }
        if let b = way.back, library.isConcealed(b.book) {
            way.follow(way.here)
            remember()
            changed.send()
        }
        guard w != work else {
            if !missed.isEmpty, !account.library.isStale { lookAgain() }
            return
        }
        let old = work
        work = w
        if let e = elsewhere, e.work.id == old.id {
            // The same page, wherever it is now.
            let at = old.books.first { $0.path == e.spot.book }?.locate(e.spot.page)
            let page = at.flatMap { a in w.books.first { $0.path == e.spot.book }?.page(of: a.part.path, a.index) }
            elsewhere = Elsewhere(work: w, spot: Spot(book: e.spot.book, page: page ?? e.spot.page))
        }
        account.openWork = w
        // Only when the shelf says so: it and the list may disagree for a
        // while, and asking again would not help.
        for path in Array(books.keys) where w.index(of: path).map({ w.books[$0] }) != old.index(of: path).map({ old.books[$0] }) {
            reload(path)
        }
        onRegroup?(false)
        changed.send()
        lookAgain()
    }

    private func notesChanged() {
        pins = [:]
        for path in Array(books.keys) { install(books[path]!, at: path) }
        refreshMarks()
        regroup()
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
        leaf = Leaf(book: leaf.book, face: current.face(with: shown(way.here)))
    }

    // MARK: Neighbours

    private func leaf(at spot: Spot) -> Leaf {
        ensure(spot.book)
        return Leaf(book: spot.book, face: books[spot.book]!.face(with: shown(spot)))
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
            // The last pages are read once they are turned.
            if !isStandIn, way.turn(to: spot(of: new), forward: forward) { save() }
            remember()
            changed.send()
            return
        }
        if isStandIn {
            leaveStandIn()
            way.jump(to: spot(of: new))
        } else if forward, way.back == nil, new.book != old.book {
            save(spot(of: old))
        }
        depths.removeAll { $0.book == new.book && $0.page != new.face.first && !isAwaited($0) }
        if new.book != old.book {
            refreshMarks()
            account.store.touch(new.book)
        }
        if way.turn(to: spot(of: new), forward: forward) { save() }
        measureNearby()
        remember()
        changed.send()
    }

    /// The page they wanted is the one to come back to.
    private func leaveStandIn() { if isStandIn { way.follow(way.here) } }

    /// What is remembered of a face: the page read first, or the very last
    /// page of the volume, which is what "finished" means everywhere.
    private func spot(of l: Leaf) -> Spot {
        let end = books[l.book]!.count - 1
        return Spot(book: l.book, page: l.face.pages.contains(end) ? end : l.face.first)
    }

    func jump(to spot: Spot) {
        ensure(spot.book)
        let l = leaf(at: spot)
        leaveStandIn()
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
        follow(place(e.spot))
    }

    private func follow(_ there: Spot) {
        way.jump(to: there, sure: true)
        show(leaf(at: there))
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

    private func save() { save(way.kept) }

    private func save(_ spot: Spot) {
        guard awaited[spot] == nil, let at = books[spot.book]?.book.locate(spot.page) else { return }
        if let r = newestReading(), r.part == at.part.path, r.page == at.index {
            // Known already. Written anew, it would win over what another
            // device has read since.
            lastStamp = max(lastStamp, r.ts)
            return
        }
        account.library.record(at.part, page: at.index)
        lastStamp = account.library.readings[at.part.path]?.ts ?? lastStamp
        account.sync.push()
    }

    /// How far down the strip read last in a volume the reader was. One may
    /// fill thirty screens, and other devices only know the page.
    private struct Depth: Codable {
        var book: LibraryPath
        var page: Int
        var at: Double
    }
    private var depths: [Depth]

    func depth(of l: Leaf) -> Double? {
        depths.first { $0.book == l.book && $0.page == l.face.first }?.at
    }

    func sank(to depth: Double, in l: Leaf) {
        guard !closed, abs((self.depth(of: l) ?? 0) - depth) > 1e-6 else { return }
        depths.removeAll { $0.book == l.book && ($0.page == l.face.first || !isAwaited($0)) }
        depths.insert(Depth(book: l.book, page: l.face.first, at: depth), at: 0)
        account.store.set("depths", Array(depths.prefix(30)))
    }

    /// The reader is elsewhere for a moment and may come back to this.
    private func isAwaited(_ d: Depth) -> Bool { way.back.map { $0.book == d.book && $0.page == d.page } ?? false }

    private func remember() {
        guard !closed else { return }
        account.open = Account.Open(spot: way.here, back: way.back, reading: true, stamp: lastStamp)
    }

    // MARK: Other devices

    private func newestReading() -> Reading? {
        work.books.flatMap(\.parts).compactMap { account.library.readings[$0.path] }.max { $0.ts < $1.ts }
    }

    private var unanswered = 0
    /// Read elsewhere, and the shelf could not be had to tell where that is.
    private var missed: [Reading] = []

    private func lookElsewhere(_ news: [Reading]) {
        guard !unheard(news).isEmpty else { return decide(news) }
        // At launch the places arrive before the shelf does.
        Task { [weak self, library = account.library] in
            await library.refresh()
            guard let self, !closed else { return }
            let lost = library.isStale ? Set(unheard(news)) : []
            missed += lost
            decide(news.filter { !lost.contains($0) })
        }
    }

    /// The shelf knows more now, perhaps where another device went on.
    private func lookAgain() {
        var news = missed
        missed = []
        if let r = newestReading(), r.ts > lastStamp { news.append(r) }
        if !news.isEmpty { lookElsewhere(news) }
    }

    /// What is about pages that the shelf here does not know.
    private func unheard(_ news: [Reading]) -> [Reading] {
        var open = Dictionary(news.filter { $0.ts > lastStamp }.map { ($0.part, $0) }) { $0.ts > $1.ts ? $0 : $1 }
        for w in [work] + account.library.works where !open.isEmpty {
            for p in w.books.lazy.flatMap(\.parts) {
                // How many pages another work has makes no difference here.
                if let r = open[p.path], r.total == p.pages || w.id != work.id { open[p.path] = nil }
            }
        }
        return Array(open.values)
    }

    private func decide(_ news: [Reading]) {
        let found = news.compactMap { r -> (index: Int, spot: Spot, ts: Int)? in
            for (i, b) in work.books.enumerated() {
                if let p = b.page(of: r.part, r.page) { return (i, Spot(book: b.path, page: p), r.ts) }
            }
            return nil
        }
        guard let r = found.max(by: { $0.ts < $1.ts }) else { return lookFurther(news) }
        // Followed or offered already.
        guard r.ts != lastStamp else { return }
        let isNewer = r.ts > lastStamp
        // As the shelf counts.
        var spot = r.spot
        if isNewer {
            lastStamp = r.ts
            guard let p = Shelf(works: [work], readings: account.library.readings).progress(in: work, orLast: true) else { return }
            spot = p
        } else {
            // Written before the last turn here, but only known now. Worth a
            // word if it is further on. The pages of a copy say nothing about
            // that.
            let i = work.index(of: way.kept.book) ?? 0
            guard !work.books[r.index].isCopy, r.index >= i, r.index > i || spot.page > counted(way.kept) else { return }
        }
        let there = place(spot)
        guard there != way.kept, there != way.here, !leaf.face.pages.contains(there.page) || there.book != leaf.book else { return }
        if isNewer, !way.moved, way.back == nil { follow(there) } else { offer(Elsewhere(work: work, spot: spot)) }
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
        if !isStandIn { way.regroup(to: leaf.face.first) }
        onMove?()
        changed.send()
    }

    var hasCorrections: Bool { !(pins[leaf.book] ?? [:]).isEmpty }

    func clearCorrections() {
        account.library.setPins([:], clear: Array((pins[leaf.book] ?? [:]).keys), in: current.book)
        leaf = Leaf(book: leaf.book, face: current.face(with: shown(way.here)))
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
            // One of these lasts for a while, and is as large as six others.
            if out.count(where: { $0.book.book.pages[$0.page].isStrip }) > 5 { break }
            ahead = ahead.flatMap { leaf(after: $0) }
            if i < 4 { behind = behind.flatMap { leaf(before: $0) } }
        }
        return out
    }

    /// Pages in the order the reader will need them.
    func wants() -> [Originals.Want] {
        account.previews.load(current)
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

    /// What is said after the last volume.
    var ending: (title: String, note: String) {
        let last = label(leaf.book), lost = work.damaged(between: leaf.book, and: nil)
        let more = !lost.isEmpty ? "\(Self.names(lost))はファイルが壊れていて開けません\n"
            : last.isEmpty || work.lastBook?.path != leaf.book ? "" : "続きが届いたら、棚のいちばん上に出ます\n"
        return (last.isEmpty ? "\(work.title)を読み終えました" : "\(last)まで読みました", more + "もう一度めくると棚に戻ります")
    }

    /// Said when another volume begins, with what had to be passed over.
    func arrival(from old: LibraryPath) -> (text: String, isPlain: Bool) {
        let lost = work.damaged(between: old, and: leaf.book)
        return lost.isEmpty ? (label(leaf.book), true) : ("\(label(leaf.book))  （\(Self.names(lost))は開けません）", false)
    }

    private static func names(_ books: [BookSummary]) -> String {
        books.count > 2 ? "\(books[0].label)ほか\(books.count - 1)冊" : books.map(\.label).joined(separator: "と")
    }

    /// "48ページ", with the volume when it is not the one on screen.
    func name(_ e: Elsewhere) -> String {
        guard e.work.id != work.id else { return name(e.spot.book, e.spot.page) }
        let book = e.work.books.count > 1 ? e.work.books.first { $0.path == e.spot.book }?.label ?? "" : ""
        return "「\(e.work.title)」\(book) \(e.spot.page + 1)ページ"
    }

    /// Where the way back leads in the volume on screen.
    var origin: Int? { way.back.flatMap { $0.book == leaf.book ? min(shown($0), current.count - 1) : nil } }

    func name(_ spot: Spot) -> String { name(spot.book, awaited[spot] == nil ? spot.page : counted(spot)) }

    private func name(_ book: LibraryPath, _ page: Int) -> String {
        let volume = book == leaf.book || work.books.count < 2 ? "" : label(book) + " "
        return "\(volume)\(page + 1)ページ"
    }

    var chapter: String? {
        let b = current.book
        guard b.parts.count > 1, let t = b.locate(leaf.face.first)?.part.title, !t.isEmpty else { return nil }
        return t
    }
}
