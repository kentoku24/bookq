import Foundation

/// `GET /api/v1/works`: the library as the server resolves it — works,
/// their volumes in reading order, and the chapter folders of a volume.
///
/// The app opens leaf folders (`/api/v1/tree`), while `/api/v1/book` and
/// `/api/v1/book-previews` answer for a volume's own path only and return
/// 404 for one of its chapters. `place(ofLeaf:)` leads from one to the
/// other.
///
/// Not `Equatable`: `String` equality folds NFC and NFD spellings, which
/// are two paths on the server (`ServerPath`).
public struct WorksListing: Codable, Sendable {
    public struct Work: Codable, Sendable {
        public var id: String
        public var title: String
        /// The folder the work is listed under; "" at the top level.
        public var folder: String
        /// Top-level folders that hold the work's volumes.
        public var roots: [String]
        /// In reading order, then other files of the same volumes
        /// (`kind == "alternate"`).
        public var books: [Book]

        public init(id: String, title: String, folder: String = "",
                    roots: [String] = [], books: [Book] = []) {
            self.id = id
            self.title = title
            self.folder = folder
            self.roots = roots
            self.books = books
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decode(String.self, forKey: .title)
            folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? ""
            roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? []
            books = try c.decodeIfPresent([Book].self, forKey: .books) ?? []
        }
    }

    public struct Book: Codable, Sendable {
        public var path: String
        public var label: String
        public var kind: String
        /// 0 for a file that cannot be opened.
        public var pages: Int
        /// The path `/thumb/` and `/image/` take; nil without a cover.
        public var cover: String?
        /// When it arrived in the library, in seconds; nil when the
        /// server cannot tell.
        public var added: Int?
        /// For an `alternate`: the volume that is read in its place.
        public var of: String?
        /// Empty when `path` itself is the folder that lists the pages.
        public var parts: [Part]

        public init(path: String, label: String, kind: String = "volume", pages: Int,
                    cover: String? = nil, added: Int? = nil, of: String? = nil,
                    parts: [Part] = []) {
            self.path = path
            self.label = label
            self.kind = kind
            self.pages = pages
            self.cover = cover
            self.added = Self.known(added)
            self.of = of
            self.parts = parts
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            label = try c.decode(String.self, forKey: .label)
            kind = try c.decode(String.self, forKey: .kind)
            pages = try c.decode(Int.self, forKey: .pages)
            // The server sends "" for a file it cannot open.
            cover = try c.decodeIfPresent(String.self, forKey: .cover).flatMap { $0.isEmpty ? nil : $0 }
            added = Self.known(try c.decodeIfPresent(Int.self, forKey: .added))
            of = try c.decodeIfPresent(String.self, forKey: .of)
            parts = try c.decodeIfPresent([Part].self, forKey: .parts) ?? []
        }

        /// The server sends 0 for a file it cannot look at, as while the
        /// library's drive is away.
        private static func known(_ added: Int?) -> Int? {
            added.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    /// One folder of a volume, usually a chapter. `path` is the leaf the
    /// tree lists and the `folder` reading positions are kept under.
    public struct Part: Codable, Sendable {
        public var path: String
        public var title: String
        public var pages: Int

        public init(path: String, title: String, pages: Int) {
            self.path = path
            self.title = title
            self.pages = pages
        }
    }

    /// Where a leaf lies in its volume.
    public struct Place: Sendable {
        /// `path` of the volume (`/api/v1/book?path=`).
        public var book: String
        /// The volume's page the leaf begins at, counted from 0.
        public var start: Int
        /// How many pages the leaf has.
        public var pages: Int

        public init(book: String, start: Int, pages: Int) {
            self.book = book
            self.start = start
            self.pages = pages
        }
    }

    public var works: [Work]

    public init(works: [Work]) {
        self.works = works
    }

    /// This list, with the times of `old` for the books whose own the
    /// server could not tell.
    public func keepingTimes(of old: WorksListing) -> WorksListing {
        guard works.contains(where: { $0.books.contains { $0.added == nil } }) else { return self }
        var times: ServerPathMap<Int> = [:]
        for book in old.works.lazy.flatMap(\.books) { times[book.path] = book.added }
        var new = self
        for w in new.works.indices {
            for b in new.works[w].books.indices where new.works[w].books[b].added == nil {
                new.works[w].books[b].added = times[new.works[w].books[b].path]
            }
        }
        return new
    }

    /// The volume `leaf` belongs to and the page it begins at, compared by
    /// bytes. A volume with chapters is found by its chapters only: its own
    /// path lists no pages in the tree. nil when no volume has the leaf.
    ///
    /// `start` counts what this listing says. Chapters deleted since the
    /// server's index was built are still in it, so facts are looked up
    /// through `BookFacts` instead, which has the ones that are left.
    public func place(ofLeaf leaf: String) -> Place? {
        for work in works {
            for book in work.books {
                if book.parts.isEmpty {
                    if ServerPath.same(book.path, leaf) {
                        return Place(book: book.path, start: 0, pages: book.pages)
                    }
                    continue
                }
                var start = 0
                for part in book.parts {
                    if ServerPath.same(part.path, leaf) {
                        return Place(book: book.path, start: start, pages: part.pages)
                    }
                    start += part.pages
                }
            }
        }
        return nil
    }
}
