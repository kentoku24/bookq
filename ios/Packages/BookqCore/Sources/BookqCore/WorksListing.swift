import Foundation

/// `/api/v1/works` — the library resolved into works, volumes and their parts.
///
/// Every field the server may leave out is optional or defaults to empty:
/// an older server, or a volume that is still being measured, must not stop
/// the shelf from opening.
public struct WorksListing: Codable, Equatable, Sendable {
    public struct Part: Codable, Equatable, Sendable {
        public var path: String
        public var title: String
        public var pages: Int

        public init(path: String, title: String = "", pages: Int = 0) {
            self.path = path
            self.title = title
            self.pages = pages
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            pages = try c.decodeIfPresent(Int.self, forKey: .pages) ?? 0
        }
    }

    public struct Book: Codable, Equatable, Sendable {
        public var path: String
        public var label: String
        public var kind: String
        public var pages: Int
        public var cover: String
        public var added: Int
        public var of: String?
        public var parts: [Part]?

        public init(path: String, label: String = "", kind: String = "", pages: Int = 0,
                    cover: String = "", added: Int = 0, of: String? = nil,
                    parts: [Part]? = nil) {
            self.path = path
            self.label = label
            self.kind = kind
            self.pages = pages
            self.cover = cover
            self.added = added
            self.of = of
            self.parts = parts
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
            pages = try c.decodeIfPresent(Int.self, forKey: .pages) ?? 0
            cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
            added = try c.decodeIfPresent(Int.self, forKey: .added) ?? 0
            of = try c.decodeIfPresent(String.self, forKey: .of)
            parts = try c.decodeIfPresent([Part].self, forKey: .parts)
        }
    }

    public struct Work: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var folder: String
        public var roots: [String]
        public var books: [Book]

        public init(id: String, title: String = "", folder: String = "",
                    roots: [String] = [], books: [Book] = []) {
            self.id = id
            self.title = title
            self.folder = folder
            self.roots = roots
            self.books = books
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            folder = try c.decodeIfPresent(String.self, forKey: .folder) ?? ""
            roots = try c.decodeIfPresent([String].self, forKey: .roots) ?? []
            books = try c.decodeIfPresent([Book].self, forKey: .books) ?? []
        }
    }

    /// Where a leaf (a chapter folder or the volume's own folder) lies in the
    /// volume the server answers `/api/v1/book` for.
    public struct Place: Equatable, Sendable {
        public var volume: Book
        public var start: Int
        public var pages: Int

        public init(volume: Book, start: Int, pages: Int) {
            self.volume = volume
            self.start = start
            self.pages = pages
        }
    }

    public var works: [Work]

    public init(works: [Work] = []) {
        self.works = works
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        works = try c.decodeIfPresent([Work].self, forKey: .works) ?? []
    }

    /// `place(ofLeaf:)` — resolve an opened leaf path to its volume and the
    /// position of that leaf inside it.
    ///
    /// A book with `parts` is looked up by part path (byte-equal); a book
    /// without parts is matched by its own `path`, starting at 0. The path
    /// of a volume with parts is not a leaf of any part, so it answers nil.
    public func place(ofLeaf leaf: String) -> Place? {
        for work in works {
            for book in work.books {
                if let parts = book.parts, !parts.isEmpty {
                    var start = 0
                    for part in parts {
                        if ServerPath.same(part.path, leaf) {
                            return Place(volume: book, start: start, pages: part.pages)
                        }
                        start += part.pages
                    }
                } else if ServerPath.same(book.path, leaf) {
                    return Place(volume: book, start: 0, pages: book.pages)
                }
            }
        }
        return nil
    }
}
