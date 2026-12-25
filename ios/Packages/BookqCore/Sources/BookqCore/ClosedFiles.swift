import Foundation

/// What the server said about files before it could not read them any more.
/// It lists such a file without pages, the same as a damaged one, and whoever
/// is in the middle of that volume would seem to be done with it. What is
/// inside a file is not known then either, so that the volumes of one that
/// holds several are gone from the list.
public struct ClosedFiles: Hashable, Sendable, Codable {
    /// A work as it was when the first of its files closed.
    fileprivate struct Past: Hashable, Sendable, Codable {
        struct Place: Hashable, Sendable, Codable {
            var path: LibraryPath
            var label: String
            var kind: String
            var of: LibraryPath?
            var isDamaged: Bool
        }
        var order: [Place]
        /// For each file the volume that it is, or those that are in it.
        var files: [LibraryPath: [BookSummary]]
    }
    private var works: [Past] = []

    public init() {}

    public var isEmpty: Bool { works.isEmpty }
    public var books: [LibraryPath] { works.flatMap { $0.files.values.joined().map(\.path) } }

    /// The file is damaged, and what was in it is lost.
    public mutating func giveUp(_ file: LibraryPath) {
        for i in works.indices { works[i].files[file] = nil }
        works.removeAll(where: \.files.isEmpty)
    }

    /// The server can read a volume whose pages `list` lacks, and `book` is
    /// what it finds. The next list may have them. Chapters that are not in
    /// `book` are damaged.
    public mutating func opened(_ book: Book, in list: [Work]) {
        guard let old = works.lazy.compactMap({ $0.files[book.path] }).first?.first(where: { $0.path == book.path }),
              let now = list.lazy.flatMap(\.books).first(where: { $0.path == book.path }) else { return }
        let found = Set(book.parts.lazy.filter { $0.pages > 0 }.map(\.path))
        if now.holes(old).contains(where: { !found.contains($0) }) { giveUp(book.path) }
    }

    /// `fresh` takes the place of `old`; both are lists as the server gave
    /// them. A file of which nothing is on it may be hidden, and come back.
    public mutating func learn(from old: [Work], to fresh: [Work]) {
        var holes: [LibraryPath: BookSummary] = [:]
        for b in fresh.lazy.flatMap(\.books) where b.hasHoles { holes[b.path] = b }
        guard !holes.isEmpty || !works.isEmpty else { return }
        var listed: Set<LibraryPath> = [], open: Set<LibraryPath> = []
        for b in fresh.lazy.flatMap(\.books) {
            listed.insert(b.path)
            if !works.isEmpty, b.pages > 0 { open.formUnion(b.path.ancestors) }
        }
        for i in works.indices {
            for (path, books) in works[i].files where listed.contains(path) || open.contains(path) {
                let left = holes[path].map { b in
                    books.filter { $0.path == path ? !b.holes($0).isEmpty : b.pages == 0 && !listed.contains($0.path) }
                } ?? []
                works[i].files[path] = left.isEmpty ? nil : left
            }
        }
        works.removeAll(where: \.files.isEmpty)
        guard !holes.isEmpty else { return }

        var past: [LibraryPath: Int] = [:]
        for (i, w) in works.enumerated() { for p in w.order { past[p.path] = i } }
        let had = Set(works.lazy.flatMap(\.files.keys))
        for w in old {
            var files: [LibraryPath: [BookSummary]] = [:]
            for b in w.books where b.pages > 0 {
                if let hole = holes[b.path] {
                    if !had.contains(b.path), !hole.holes(b).isEmpty { files[b.path] = [b] }
                } else if !listed.contains(b.path), let path = b.path.ancestors.first(where: { holes[$0]?.pages == 0 }), !had.contains(path) {
                    files[path, default: []].append(b)
                }
            }
            guard !files.isEmpty else { continue }
            // The server arranged it without the ones that closed earlier.
            if let i = w.books.lazy.compactMap({ past[$0.path] }).first {
                works[i].files.merge(files) { $1 }
            } else {
                works.append(Past(order: w.books.map {
                    .init(path: $0.path, label: $0.label, kind: $0.kind, of: $0.of, isDamaged: $0.isDamaged)
                }, files: files))
            }
        }
    }

    /// `list`, which was learned from, with what is known of volumes that the
    /// server cannot read just now. `has`: whether the reader has something of
    /// this volume. One of which there is nothing is better passed over than
    /// waited for.
    public func fill(_ list: [Work], where has: (BookSummary) -> Bool) -> [Work] {
        var known: [LibraryPath: Int] = [:]
        for (i, w) in works.enumerated() {
            // Which of several files of a volume is read depends on all of them.
            let isAll = w.hasCopies && w.files.values.joined().contains(where: has)
            for (path, books) in w.files where isAll || books.contains(where: has) { known[path] = i }
        }
        guard !known.isEmpty else { return list }
        return list.map { w in
            let closed = w.books.compactMap { b in known[b.path].map { (b.path, works[$0]) } }
            guard let past = closed.first?.1 else { return w }
            var w = w
            for (path, past) in closed { past.put(path, into: &w.books) }
            past.arrange(&w.books)
            return w
        }
    }
}

extension ClosedFiles.Past {
    fileprivate var hasCopies: Bool { order.contains(where: \.isCopy) }

    fileprivate func put(_ path: LibraryPath, into list: inout [BookSummary]) {
        guard let books = files[path], var end = list.firstIndex(where: { $0.path == path }) else { return }
        if let own = books.first(where: { $0.path == path }) {
            list[end] = list[end].with(contentsOf: own)
            return
        }
        // Nobody could tell where the file belongs without looking into it.
        // Each stands before the one that came after it.
        list.remove(at: end)
        for var b in books.reversed() {
            b.closed = path
            var at = end
            for p in order.drop(while: { $0.path != b.path }).dropFirst() where !p.isCopy {
                guard let i = list.firstIndex(where: { $0.path == p.path }) else { continue }
                // A better file of that volume may have come.
                if let i = list[i].isCopy ? list.firstIndex(where: { $0.path == list[i].of }) : i { at = i; break }
            }
            list.insert(b, at: at)
            if at < end { end += 1 }
        }
    }

    /// Without the pages of these files the server has others read in their
    /// place. As long as the work has the same files as before, and those that
    /// could be read then are there, it is read as it was before.
    fileprivate func arrange(_ list: inout [BookSummary]) {
        guard list.count == order.count else { return }
        let now = Dictionary(list.map { ($0.path, $0) }) { a, _ in a }, hasCopies = hasCopies
        var new: [BookSummary] = []
        for p in order {
            guard var b = now[p.path], p.isDamaged ? b.isDamaged : !b.isDamaged || !hasCopies else { return }
            b.label = p.label
            b.kind = p.kind
            b.of = p.of
            new.append(b)
        }
        list = new
    }
}

extension ClosedFiles.Past.Place {
    fileprivate var isCopy: Bool { kind == "alternate" }
}

extension BookSummary {
    /// Files without pages here in which `old` knows some. Chapters inside of
    /// one are not known, either.
    fileprivate func holes(_ old: BookSummary) -> [LibraryPath] {
        guard hasHoles, old.pages > 0 else { return [] }
        if pages == 0, parts.map(\.path) == [path] { return [path] }
        let here = Set(parts.lazy.filter { $0.pages > 0 }.map(\.path))
        return parts.lazy.filter { $0.pages == 0 }.map(\.path).filter { hole in
            old.parts.contains { $0.pages > 0 && !here.contains($0.path) && $0.path.isIn(hole) }
        }
    }
}

extension LibraryPath {
    /// It is `file`, or lies in it.
    fileprivate func isIn(_ file: LibraryPath) -> Bool { self == file || ancestors.contains(file) }
}
