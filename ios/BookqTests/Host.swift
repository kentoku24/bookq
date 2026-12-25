import BookqCore
import Foundation
@testable import Bookq

/// What a server has in its library: works, lists of pages, and the pages.
final class Host: @unchecked Sendable {
    private let lock = NSLock()
    private var works: [Work] = []
    private var books: [LibraryPath: Book] = [:]
    /// Lies in the folders, and is not on the list yet.
    private var added: [Work]?
    private var isSlow = false
    private var isDown = false
    private var hasPages = false
    private var closed: Set<LibraryPath> = []
    private var hidden: Set<LibraryPath> = []

    func set(_ new: [Work], _ b: [Book]) {
        lock.withLock { works = new; books = Dictionary(b.map { ($0.path, $0) }) { $1 } }
    }
    func add(_ new: [Work]) { lock.withLock { added = new } }
    /// The shelf cannot be had.
    func fail(_ on: Bool) { lock.withLock { isDown = on } }
    /// Lists of pages are held back. They are what they were when somebody
    /// asked for them.
    func hold(_ on: Bool) { lock.withLock { isSlow = on } }
    /// The server cannot read these files just now.
    func close(_ files: LibraryPath...) { lock.withLock { closed = Set(files) } }
    /// Someone takes these folders off everybody's shelf.
    func hide(_ roots: LibraryPath...) { lock.withLock { hidden = Set(roots) } }
    var hiddenRoots: Set<LibraryPath> { lock.withLock { hidden } }
    /// Every page can be had. Otherwise there is only an error.
    func bringPages() { lock.withLock { hasPages = true } }

    private struct Works: Encodable { var works: [Work] }
    private struct Visibility: Encodable { var owner = "o", revision = 1, hiddenRoots: [LibraryPath] }
    private struct Change: Decodable { var root: LibraryPath, hidden: Bool }

    /// Works with those of their volumes that are hidden, or that are not.
    private func works(hidden isWanted: Bool) -> [Work] {
        works.compactMap { w in
            var w = w
            let isBare = w.books.isEmpty && !isWanted
            w.books.removeAll { $0.path.lies(in: hidden) != isWanted }
            w.roots.removeAll { hidden.contains($0) != isWanted }
            return w.books.isEmpty && !isBare ? nil : w
        }
    }

    private static func data(_ body: some Encodable) -> Data {
        let coder = JSONEncoder()
        coder.outputFormatting = .sortedKeys
        return try! coder.encode(body)
    }
    static func tag(_ body: some Encodable) -> String { "\"\(Digest.of(String(decoding: data(body), as: UTF8.self)))\"" }

    func answer(_ q: Parrot.Question) async -> Data {
        let url = URLComponents(string: String(q.line.split(separator: " ")[1]))!
        func tagged(_ body: some Encodable) -> Data {
            let tag = Self.tag(body)
            return q.headers["if-none-match"] == tag ? Parrot.http(304) : Parrot.http(200, Self.data(body), ["ETag": tag])
        }
        if url.path.hasSuffix("/api/v1/works") {
            if lock.withLock({ isDown }) { return Parrot.http(500) }
            let onlyHidden = url.queryItems?.contains { $0.name == "hidden" && $0.value == "only" } == true
            return tagged(Works(works: lock.withLock { works(hidden: onlyHidden) }))
        }
        if url.path.hasSuffix("/api/v1/folder-visibility") {
            if q.line.hasPrefix("PUT") {
                guard q.headers["x-bookq-visibility-owner"] == "o", let c = try? JSONDecoder().decode(Change.self, from: q.body) else { return Parrot.http(409) }
                lock.withLock { if c.hidden { hidden.insert(c.root) } else { hidden.remove(c.root) } }
            }
            return Parrot.http(200, Self.data(Visibility(hiddenRoots: lock.withLock { hidden.sorted() })))
        }
        if q.line.hasPrefix("POST"), url.path.hasSuffix("/api/v1/index/refresh") {
            return lock.withLock {
                guard let new = added else { return Parrot.http(500) }
                works = new
                return Parrot.http(200, Data(#"{"status":"ok","folders":1}"#.utf8))
            }
        }
        if url.path.contains("/image/"), lock.withLock({ hasPages }) { return Parrot.http(200, Data([1, 2, 3])) }
        guard url.path.hasSuffix("/api/v1/book"), let path = url.queryItems?.first(where: { $0.name == "path" })?.value else { return Parrot.http(500) }
        let book = lock.withLock { books[LibraryPath(path)] }
        while lock.withLock({ isSlow }) { try? await Task.sleep(for: .milliseconds(10)) }
        if lock.withLock({ closed.contains(LibraryPath(path)) }) { return Parrot.http(503, Data(), ["Retry-After": "2"]) }
        guard let b = book else { return Parrot.http(404) }
        return tagged(b)
    }
}

extension LibraryPath {
    /// The folder at the top.
    var root: LibraryPath { LibraryPath(String(raw.prefix { $0 != "/" })) }
}
