/// What is known about the pages of a work that tells how they pair up, by
/// global index. The long strips are known to `ReaderWork` by themselves.
public struct PairEvidence: Equatable, Sendable {
    /// How the book is read. The server measures every page as one of a book
    /// that opens to the right.
    public var direction: ReadingDirection
    /// Lean and join (`PageFacts`) where the server measured any.
    private var measured: [Int: Spreads.Page] = [:]
    /// First pages of volumes. A cover stands alone; the first page of a
    /// later chapter, or of a volume nothing is known about, need not.
    public private(set) var covers: Set<Int> = []
    /// Scans of two pages at once (`Spreads.isDoublePage`).
    public var doublePages: Set<Int> = []
    /// The reader's corrections; each speaks about its page and the next.
    public var pins: [Int: PagePin] = [:]

    public init(direction: ReadingDirection = .rightToLeft) {
        self.direction = direction
    }

    /// What `/api/v1/book` says about how chapter `c` of `work` pairs up. The
    /// shapes of the pages are not taken from it: the app may know them
    /// better.
    public mutating func learn(from book: BookFacts, chapter c: Int, of work: ReaderWork) {
        let leaf = work.chapters[c].fullPath, pages = work.pages(ofChapter: c)
        guard let range = book.range(ofLeaf: leaf), let first = pages.first else { return }
        if book.leaves.first.map({ ServerPath.same($0, leaf) }) == true {
            covers.insert(first)
        } else {
            covers.remove(first)
        }
        var numbers: ServerPathMap<Int> = [:]
        for i in range { numbers[book.pages[i].name] = i }
        for page in pages {
            var now: Spreads.Page?
            // Until every page was looked at, a page may lean only because
            // its partner is still to come.
            if book.complete, let i = numbers[work.images[page].name] {
                // The join is with the page that follows on the server.
                let isFollowed = page + 1 < pages.upperBound
                    && numbers[work.images[page + 1].name] == i + 1
                let facts = book.pages[i], join = isFollowed ? facts.join : 0
                if facts.lean != 0 || join != 0 { now = .init(lean: facts.lean, join: join) }
            }
            if measured[page] != now { measured[page] = now }
        }
    }

    func page(_ page: Int) -> Spreads.Page {
        var known = measured[page] ?? .init()
        if direction == .leftToRight {
            // The first page of a pair is the left-hand one there. The join
            // compares the edges that then lie outside: it says nothing.
            known.lean = -known.lean
            known.join = 0
        }
        known.isLone = doublePages.contains(page)
        return known
    }
}

extension ReaderWork {
    /// The pages of chapter `c` as `Spreads` takes them.
    public func pairPages(ofChapter c: Int) -> [Spreads.Page] {
        pages(ofChapter: c).map { page in
            var known = evidence.page(page)
            known.isLone = known.isLone || longStrips.contains(page)
            return known
        }
    }

    /// What is on screen at once, chapter by chapter.
    func faces(ofChapter c: Int) -> [Range<Int>] {
        pageMode == .spread ? openings(ofChapter: c) : pages(ofChapter: c).map { $0..<$0 + 1 }
    }

    /// On single pages: spreads `a` and `b` are the two pages that lie open
    /// side by side in the book, so that no sheet is turned between them.
    public func isOneOpening(_ a: Int, _ b: Int) -> Bool {
        guard pageMode == .single, abs(a - b) == 1,
              spreads.indices.contains(a), spreads.indices.contains(b),
              let first = spreads[min(a, b)].first, let second = spreads[max(a, b)].first
        else { return false }
        return openings(ofChapter: chapterInfo(at: first).chapterIdx)
            .contains { $0.contains(first) && $0.contains(second) }
    }

    /// The pages that lie open together, however many of them the screen
    /// shows. Pages of two chapters never face each other.
    private func openings(ofChapter c: Int) -> [Range<Int>] {
        let pages = pages(ofChapter: c), start = pages.lowerBound
        var pins: [Int: PagePin] = [:]
        for (page, pin) in evidence.pins where pages.contains(page) { pins[page - start] = pin }
        return Spreads.faces(pairPages(ofChapter: c), hasCover: evidence.covers.contains(start), pins: pins)
            .map { $0.lowerBound + start..<$0.upperBound + start }
    }
}
