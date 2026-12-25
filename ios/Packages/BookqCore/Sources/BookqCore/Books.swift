import Foundation

// The library as the server resolves it: works, their volumes, and the pages
// of one volume (`/api/v1/works`, `/api/v1/book`).

/// One folder of a volume, usually a chapter. Reading positions are kept per
/// part, so web and Android continue at the same page.
public struct Part: Hashable, Sendable, Codable {
    public var path: LibraryPath
    public var title: String
    public var pages: Int

    public init(path: LibraryPath, title: String, pages: Int) {
        self.path = path
        self.title = title
        self.pages = pages
    }
}

extension [Part] {
    /// The part that `page` of the volume lies in, and its index there.
    fileprivate func locate(_ page: Int) -> (part: Part, index: Int)? {
        guard page >= 0 else { return nil }
        var start = 0
        for p in self {
            if page < start + p.pages { return (p, page - start) }
            start += p.pages
        }
        return nil
    }
}

/// A volume as the shelf knows it.
public struct BookSummary: Hashable, Sendable, Codable {
    public var path: LibraryPath
    public var label: String
    public var kind: String
    /// For another file of a volume: the one that is read in its place.
    public var of: LibraryPath?
    /// 0 when the file is damaged and cannot be opened.
    public var pages: Int
    public var cover: LibraryPath
    public var v: String
    /// When it arrived in the library, in seconds.
    public var added: Int
    private var partList: [Part]?
    /// The file that the server cannot read just now. All the rest is what it
    /// said while it could (`ClosedFiles`). It never says this itself.
    public internal(set) var closed: LibraryPath?

    enum CodingKeys: String, CodingKey {
        case path, label, kind, of, pages, cover, v, added
        case partList = "parts"
    }

    public init(path: LibraryPath, label: String, kind: String = "volume", of: LibraryPath? = nil, pages: Int,
                cover: LibraryPath, v: String = "", added: Int = 0, parts: [Part]? = nil) {
        self.path = path
        self.label = label
        self.kind = kind
        self.of = of
        self.pages = pages
        self.cover = cover
        self.v = v
        self.added = added
        partList = parts
    }

    /// Another file of a volume that is there already. It can be opened, but
    /// reading on never leads to it.
    public var isCopy: Bool { kind == "alternate" }
    public var isDamaged: Bool { pages == 0 }

    public var parts: [Part] { partList ?? [Part(path: path, title: label, pages: pages)] }

    /// The part `page` lies in and its index there.
    public func locate(_ page: Int) -> (part: Part, index: Int)? { parts.locate(page) }

    /// The page of the volume that `index` of `part` is.
    public func page(of part: LibraryPath, _ index: Int) -> Int? {
        var start = 0
        for p in parts {
            if p.path == part { return start + min(max(index, 0), max(p.pages - 1, 0)) }
            start += p.pages
        }
        return nil
    }

    /// It is listed without the pages of a file that is damaged, or that the
    /// server cannot read just now.
    var hasHoles: Bool { pages == 0 || partList?.contains { $0.pages == 0 } == true }

    /// The pages are what `old` has. What it stands for among the others is
    /// what the server says now.
    func with(contentsOf old: BookSummary) -> BookSummary {
        var b = self
        b.pages = old.pages
        b.partList = old.partList
        b.cover = old.cover
        b.v = old.v
        b.added = old.added
        b.closed = path
        return b
    }
}

public struct Work: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var title: String
    public var author: String?
    /// Top-level folders to hide when the reader hides the work. Others may
    /// lie in them too.
    public var roots: [LibraryPath]
    /// In the order they are read, then other files of the same volumes.
    public var books: [BookSummary]

    public init(id: String, title: String, author: String? = nil,
                roots: [LibraryPath] = [], books: [BookSummary]) {
        self.id = id
        self.title = title
        self.author = author
        self.roots = roots
        self.books = books
    }

    public func index(of book: LibraryPath) -> Int? {
        books.firstIndex { $0.path == book }
    }

    /// The volumes that are read one after the other.
    public var volumes: [BookSummary] { books.filter { !$0.isCopy } }

    private static func isRead(_ b: BookSummary) -> Bool { !b.isCopy && !b.isDamaged }

    /// Where reading begins.
    public var firstBook: BookSummary? { books.first(where: Self.isRead) }
    public var lastBook: BookSummary? { books.last(where: Self.isRead) }

    /// What is read next. After a copy, what follows the volume it stands for.
    public func book(after path: LibraryPath) -> BookSummary? {
        place(of: path).flatMap { books[($0 + 1)...].first(where: Self.isRead) }
    }

    public func book(before path: LibraryPath) -> BookSummary? {
        guard let i = index(of: path), !books[i].isCopy else { return nil }
        return books[..<i].last(where: Self.isRead)
    }

    private func place(of path: LibraryPath) -> Int? {
        guard let i = index(of: path) else { return nil }
        return books[i].isCopy ? books[i].of.flatMap(index(of:)) : i
    }

    /// It is one of the volumes, or stands for one.
    public func isPlaced(_ path: LibraryPath) -> Bool { place(of: path) != nil }

    /// Works that leave the shelf when this one is hidden. Hiding works on
    /// whole folders, and a work is gone once all of its folders are.
    public func leaving(with all: [Work]) -> [Work] {
        let folders = Set(roots)
        return others(in: all).filter { !$0.roots.isEmpty && folders.isSuperset(of: $0.roots) }
    }

    /// Works that stay on the shelf then, without some of their volumes.
    public func thinning(with all: [Work]) -> [Work] {
        let folders = Set(roots)
        return others(in: all).filter { !folders.isDisjoint(with: $0.roots) && !folders.isSuperset(of: $0.roots) }
    }

    /// Hidden works that return when this one does: a single folder of theirs
    /// is enough.
    public func returning(with hidden: [Work]) -> [Work] {
        let folders = Set(roots)
        return others(in: hidden).filter { !folders.isDisjoint(with: $0.roots) }
    }

    /// `all` without this work, which may have changed since.
    private func others(in all: [Work]) -> [Work] {
        let own = Set(books.map(\.path))
        return all.filter { w in !w.books.contains { own.contains($0.path) } }
    }

    /// Volumes that are passed over between these two, because they cannot be
    /// opened. Without `b`: up to the end.
    public func damaged(between a: LibraryPath, and b: LibraryPath?) -> [BookSummary] {
        guard let i = place(of: a) else { return [] }
        guard let b else { return books[(i + 1)...].filter { $0.isDamaged && !$0.isCopy } }
        guard let j = place(of: b), abs(i - j) > 1 else { return [] }
        return books[(min(i, j) + 1)..<max(i, j)].filter { $0.isDamaged && !$0.isCopy }
    }
}

/// One page and what it tells about itself. Sizes are 0 until the server has
/// looked at the page.
public struct Page: Hashable, Sendable, Codable {
    public var name: String
    public var version: String
    public var width: Int
    public var height: Int
    /// Blank margin as a fraction of the page.
    public var trim: Margins
    /// Positive: looks like a right-hand page. Negative: a left-hand one.
    public var lean: Double
    /// How well the drawing runs on into the next page.
    public var join: Double
    /// Heights (fractions) of the gutters between tiers of panels.
    public var cuts: [Double]

    enum CodingKeys: String, CodingKey { case n, v, w, h, trim, lean, join, cuts }

    public init(name: String, version: String = "", width: Int = 0, height: Int = 0,
                trim: Margins = .none, lean: Double = 0, join: Double = 0, cuts: [Double] = []) {
        self.name = name
        self.version = version
        self.width = width
        self.height = height
        self.trim = trim
        self.lean = lean
        self.join = join
        self.cuts = cuts
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .n)
        version = try c.decode(String.self, forKey: .v)
        width = try c.decodeIfPresent(Int.self, forKey: .w) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .h) ?? 0
        let t = try c.decodeIfPresent([Double].self, forKey: .trim) ?? []
        trim = t.count == 4 ? Margins(left: t[0], top: t[1], right: t[2], bottom: t[3]) : .none
        lean = try c.decodeIfPresent(Double.self, forKey: .lean) ?? 0
        join = try c.decodeIfPresent(Double.self, forKey: .join) ?? 0
        cuts = try c.decodeIfPresent([Double].self, forKey: .cuts) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .n)
        try c.encode(version, forKey: .v)
        try c.encode(width, forKey: .w)
        try c.encode(height, forKey: .h)
        try c.encode([trim.left, trim.top, trim.right, trim.bottom], forKey: .trim)
        try c.encode(lean, forKey: .lean)
        try c.encode(join, forKey: .join)
        try c.encode(cuts, forKey: .cuts)
    }

    /// A scan of a whole double page.
    public var isWide: Bool { Double(width) > Double(height) * 1.05 }

    /// Drawn to be scrolled: a screen shows only a piece of it at a size that
    /// can be read. (`is_strip` on the server.)
    public var isStrip: Bool { width > 0 && Double(width) <= Double(height) * 0.4 }

    /// Takes no partner.
    public var isLone: Bool { isWide || isStrip }

    /// Width over height; the common tankōbon scan until the size is known.
    public var aspect: Double {
        width > 0 && height > 0 ? Double(width) / Double(height) : 0.703
    }
}

public struct Margins: Hashable, Sendable {
    public var left, top, right, bottom: Double

    public init(left: Double, top: Double, right: Double, bottom: Double) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let none = Margins(left: 0, top: 0, right: 0, bottom: 0)
}

/// A volume with its pages.
public struct Book: Hashable, Sendable, Codable {
    public var path: LibraryPath
    public var work: String
    public var label: String
    /// Every page has been looked at.
    public var complete: Bool
    public var parts: [Part]
    public var pages: [Page]

    public init(path: LibraryPath, work: String, label: String, complete: Bool = true,
                parts: [Part], pages: [Page]) {
        self.path = path
        self.work = work
        self.label = label
        self.complete = complete
        self.parts = parts
        self.pages = pages
    }

    /// Some pages are without a size. Even one that has looked at every page
    /// may not have been able to read these just then.
    public var lacksSizes: Bool { pages.contains { $0.width == 0 } }

    /// The same pages in the same order, whatever is known about them.
    public func hasPages(of other: Book) -> Bool {
        parts.elementsEqual(other.parts) { $0.path == $1.path && $0.pages == $1.pages }
            && pages.elementsEqual(other.pages) { $0.version == $1.version && LibraryPath($0.name) == LibraryPath($1.name) }
    }

    /// This, with what `old` knows about pages that this one says nothing
    /// about, as long as they are the same.
    public func keeping(factsOf old: Book) -> Book {
        guard lacksSizes else { return self }
        let files = files, before = old.files
        var known: [LibraryPath: Int] = [:]
        for (i, f) in before.enumerated() where old.pages[i].width > 0 { known[f] = i }
        guard !known.isEmpty else { return self }
        /// Page `i` here is page `k` there.
        func isSame(_ i: Int, _ k: Int) -> Bool {
            files.indices.contains(i) && before.indices.contains(k) && files[i] == before[k] && pages[i].version == old.pages[k].version
        }
        var b = self
        for i in files.indices {
            let isBare = pages[i].width == 0
            guard isBare || (files.indices.contains(i + 1) && pages[i + 1].width == 0),
                  let k = known[files[i]], isSame(i, k) else { continue }
            if isBare {
                b.pages[i] = old.pages[k]
                // Its folder may count for a part now.
                b.pages[i].name = pages[i].name
            }
            // This is about two pages.
            b.pages[i].join = isSame(i + 1, k + 1) ? old.pages[k].join : 0
        }
        return b
    }

    private var files: [LibraryPath] {
        var start = 0
        return parts.flatMap { p in
            defer { start += p.pages }
            return pages[min(start, pages.count)..<min(start + p.pages, pages.count)].map { p.path.child($0.name) }
        }
    }

    /// The part `page` lies in and its index there.
    public func locate(_ page: Int) -> (part: Part, index: Int)? { parts.locate(page) }

    public func page(of part: LibraryPath, _ index: Int) -> Int? {
        var start = 0
        for p in parts {
            if p.path == part {
                return p.pages == 0 ? nil : start + min(max(index, 0), p.pages - 1)
            }
            start += p.pages
        }
        return nil
    }

    /// Where `page` of an earlier list of this volume is now. Chapters often
    /// use the same names for their pages, so it is looked for in its own.
    public func page(_ page: Int, of old: Book) -> Int {
        let last = pages.count - 1
        guard old.pages.indices.contains(page), let at = old.locate(page) else { return min(max(page, 0), last) }
        let name = LibraryPath(old.pages[page].name)
        func isIt(_ p: Page) -> Bool { LibraryPath(p.name) == name }
        if let start = self.page(of: at.part.path, 0) {
            let part = pages[min(start, last)...min(self.page(of: at.part.path, .max) ?? start, last)]
            let same = start + at.index
            if part.indices.contains(same), isIt(part[same]) { return same }
            return part.firstIndex(where: isIt) ?? min(same, part.endIndex - 1)
        }
        // The chapter has another name now, or is gone.
        if old.pages.count(where: isIt) == 1, pages.count(where: isIt) == 1, let i = pages.firstIndex(where: isIt) { return i }
        return min(page, last)
    }

    /// Where `page` lives on the server.
    public func file(_ page: Int) -> LibraryPath? {
        guard pages.indices.contains(page), let at = locate(page) else { return nil }
        return at.part.path.child(pages[page].name)
    }

    /// First page of each part, with its title.
    public var chapters: [(page: Int, title: String)] {
        var start = 0
        return parts.map { p in
            defer { start += p.pages }
            return (start, p.title)
        }
    }
}
