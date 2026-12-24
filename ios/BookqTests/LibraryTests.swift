import BookqCore
import Foundation
import Testing
@testable import Bookq

private let messy = ProcessInfo.processInfo.environment["BOOKQ_MESSY_SERVER_URL"].flatMap(URL.init(string:))

/// Long enough for a busy machine: the server alone may take 25 seconds to
/// answer, and the one the tests talk to is not built for speed.
@MainActor
func until(within seconds: Double = 90, _ isSo: () -> Bool) async -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !isSo() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// Every book of a library as untidy as real ones are, read to its end with
/// everything the reader is made of, except that nobody looks at a screen.
///
/// The library is `tests/fixtures/messy_library.py`. `ios-ui-test.sh` hands
/// over the address of the server that has it.
@MainActor
@Suite(.serialized, .enabled(if: messy != nil, "no server with the untidy library"))
struct LibraryTests {
    /// A device that has just been signed in.
    private func device() throws -> Account {
        let server = try #require(messy)
        // Nothing here may ever write to a real library.
        try #require(server.host() == "127.0.0.1")
        let who = Data(#"{"sub":"\#(UUID().uuidString)@bookq.local","exp":4102444800}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let c = Credentials(server: server)
        c.bearer.token = "e30.\(who).x"
        return Account(credentials: c)
    }

    /// How bright the middle of a page is: the fixture draws every page in
    /// another grey.
    private func shade(_ p: Picture) -> Int {
        p.surface.lock(options: .readOnly, seed: nil)
        defer { p.surface.unlock(options: .readOnly, seed: nil) }
        let at = p.height / 2 * p.surface.bytesPerRow + p.width / 2 * 4 + 1
        return Int(p.surface.baseAddress.load(fromByteOffset: at, as: UInt8.self))
    }

    private var drawn = Counted()
    private final class Counted { var pages = 0 }

    /// Turns every page from `book` to the end of the work. Returns the volumes
    /// in the order they came.
    private func read(_ work: Work, from book: LibraryPath, _ a: Account) async -> [LibraryPath] {
        let pictures = Pictures(originals: a.originals)
        let s = ReadingSession(account: a, work: work, spot: Spot(book: book, page: 0))
        defer { s.close() }
        var volumes: [LibraryPath] = []
        while !s.leaf.isEnd {
            if volumes.last != s.leaf.book {
                volumes.append(s.leaf.book)
                guard await until({ !s.current.isGuess && s.current.book.complete }) else {
                    Issue.record("\(s.leaf.book) was never looked at in full")
                    return volumes
                }
                #expect(s.leaf.face.first == 0, "\(s.leaf.book) does not begin at its beginning")
                #expect(a.store.book(s.leaf.book)?.book == s.current.book)
            }
            a.originals.want(s.wants())
            let b = s.current
            #expect(await until { s.leaf.face.pages.allSatisfy { b.book.pages[$0].width == 0 || a.previews.jpeg(b, $0) != nil } },
                    "no small picture at \(b.book.path) page \(s.leaf.face.first + 1)")
            for i in s.leaf.face.pages {
                let page = s.current.book.pages[i], name = "\(s.leaf.book) page \(i + 1), \(page.name)"
                guard let ref = s.current.refs[i] else { Issue.record("\(name) lies nowhere"); continue }
                let key = Pictures.Key(ref: ref, crop: CGRect(x: 0, y: 0, width: 1, height: 1), width: 120,
                                       height: min(2000, Int(120 / page.aspect)), tone: .white)
                pictures.want([key])
                #expect(await until { pictures[key] != nil || pictures.isLost(ref) || a.originals.isMissing(ref) }, "\(name) never came")
                // What the server cannot measure is no picture here, either.
                #expect((pictures[key] != nil) == (page.width > 0), "\(name)")
                if let picture = pictures[key] {
                    drawn.pages += 1
                    // One page of every format there is, in order. Printing inks
                    // do not come out quite the same.
                    if work.title.hasPrefix("見本帳") {
                        #expect(abs(shade(picture) - ((i % 10 + 1) % 10 * 20 + 20)) < 16, "\(name) shows something else")
                    }
                    #expect(Renderer.size(of: a.originals.url(ref)) == CGSize(width: page.width, height: page.height), "\(name)")
                }
            }
            guard let next = s.leaf(after: s.leaf) else {
                Issue.record("nothing comes after \(s.leaf.book) page \(s.leaf.face.last + 1)")
                return volumes
            }
            s.turned(to: next, forward: true)
        }
        return volumes
    }

    @Test func everyWorkIsReadFromCoverToCoverAndRemembered() async throws {
        let a = try device()
        defer { a.close() }
        await a.library.refresh()
        let works = a.library.works
        #expect(works.count > 45)
        var marked: [(book: Book, page: Int)] = []
        for w in works {
            let volumes = w.volumes.filter { !$0.isDamaged }.map(\.path)
            let first = try #require(volumes.first, "\(w.title) cannot be opened")
            #expect(await read(w, from: first, a) == volumes, "\(w.title)")
            for b in w.books where b.isCopy && !b.isDamaged {
                #expect(await read(w, from: b.path, a).first == b.path)
            }
            // Of an archive with a password, nothing can be shown.
            for b in w.books where a.store.book(b.path)?.book.pages[0].width ?? 0 > 0 {
                #expect(await a.covers.image(of: b) != nil, "\(b.path) has no cover")
            }
            let last = try #require(a.store.book(volumes.last!)?.book)
            a.library.setMark(true, last.pages.count - 1, in: last)
            marked.append((last, last.pages.count - 1))
        }
        #expect(drawn.pages > 250)
        await a.sync.flush()

        let other = try device()
        defer { other.close() }
        await other.sync.pull()
        for (book, page) in marked {
            let at = try #require(book.locate(page))
            #expect(other.library.readings[at.part.path]?.page == at.index, "\(book.path)")
            #expect(other.library.marks(in: book) == [page], "\(book.path)")
        }
    }
}
