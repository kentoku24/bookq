import BookqCore
import Foundation
import Testing
import UIKit
@testable import Bookq

/// What the reader does when nobody draws anything: no server, no pictures.
@MainActor
@Suite struct ReadingTests {
    private static let path = LibraryPath("潮風/第1巻")
    private let account = Account(credentials: Credentials(server: URL(string: "http://127.0.0.1:9/\(UUID().uuidString)")!))
    private let phone = CGSize(width: 402, height: 874)

    /// Pages of 800 by the heights given; a very high one is made for scrolling.
    private func book(_ heights: [Int], complete: Bool = true) -> Book {
        Book(path: Self.path, work: "潮風", label: "第1巻", complete: complete,
             parts: [Part(path: Self.path, title: "第1巻", pages: heights.count)],
             pages: heights.enumerated().map { Page(name: "\($0.offset + 1).jpg", version: "v", width: 800, height: $0.element) })
    }

    private func session(_ b: Book, at page: Int) -> ReadingSession {
        account.store.keep(b, etag: "1")
        let summary = BookSummary(path: b.path, label: b.label, pages: b.pages.count, cover: b.path.child("1.jpg"))
        let work = Work(id: "潮風", title: "潮風", books: [summary])
        return ReadingSession(account: account, work: work, spot: Spot(book: b.path, page: page))
    }

    @Test(arguments: [CGSize(width: 1920, height: 1080), CGSize(width: 1024, height: 768)])
    func allOfAStripPassesByOnBothScreens(_ screen: CGSize) {
        let s = session(book([20_000, 1200]), at: 0)
        defer { s.close(); account.close() }
        let hand = FaceView(frame: CGRect(origin: .zero, size: phone))
        hand.other = screen
        hand.show(s.leaf, s, zoom: 1)
        let wall = FaceView(frame: CGRect(origin: .zero, size: screen))
        wall.show(s.leaf, s, zoom: 1)
        for v in [hand, wall] { #expect(v.isStrip && v.depth == 0) }
        /// The part in view, from the top of the strip to its end.
        func seen(_ v: FaceView) -> ClosedRange<Double> {
            let h = v.scroll.contentSize.height
            return v.scroll.contentOffset.y / h...(v.scroll.contentOffset.y + v.bounds.height) / h
        }
        var ends = [seen(hand).upperBound, seen(wall).upperBound]
        while hand.step(1) {
            wall.follow(hand.depth!)
            for (i, v) in [hand, wall].enumerated() {
                #expect(seen(v).lowerBound <= ends[i] + 0.0005)
                ends[i] = max(ends[i], seen(v).upperBound)
            }
        }
        #expect(ends.allSatisfy { $0 > 0.9995 })
    }

    /// The server has looked at every page, and could not read these just then.
    @Test func aPageWithoutASizeHasTheOneOfItsFile() async throws {
        var b = book([1200, 1200, 1200, 1200])
        for i in 1...2 { b.pages[i].width = 0; b.pages[i].height = 0 }
        let refs = LoadedBook(b, trims: false).refs
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        func land(_ page: Int) async throws {
            let size = CGSize(width: 90, height: 60)
            let wide = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { $0.fill(CGRect(origin: .zero, size: size)) }
            try wide.write(to: account.originals.url(refs[page]!))
            account.store.addFile(refs[page]!.name, book: b.path, bytes: wide.count)
            await account.originals.look()
        }
        try await land(1)
        let s = session(b, at: 0)
        defer { s.close(); account.close() }
        #expect(await until(within: 10) { s.current.book.pages[1].isWide })
        #expect(s.current.book.pages[2].width == 0)
        // This one comes while the book is open.
        try await land(2)
        account.originals.arrived.send(refs[2]!)
        #expect(await until(within: 10) { s.current.book.pages[2].isWide })
        s.setPaired(true)
        #expect(s.current.face(with: 1).count == 1 && s.current.face(with: 2).count == 1)
    }

    @Test func comingBackToAStripComesBackToTheSameLines() {
        let s = session(book([1200, 20_000, 1200, 20_000, 1200]), at: 1)
        defer { s.close(); account.close() }
        s.sank(to: 0.4, in: s.leaf)
        // Something is looked up further on, with a turn there.
        s.jump(to: Spot(book: Self.path, page: 4))
        s.turned(to: s.leaf(before: s.leaf)!, forward: false)
        s.sank(to: 0.2, in: s.leaf)
        s.goBack()
        #expect(s.leaf.face.first == 1)
        #expect(s.depth(of: s.leaf) == 0.4)
        // Reading on leaves it behind.
        s.turned(to: s.leaf(after: s.leaf)!, forward: true)
        #expect(s.depth(of: s.leaf(before: s.leaf)!) == nil)
    }

    @Test func aVolumeMayTurnOutShorterThanItSeemed() {
        let s = session(book([1200, 1200, 1200, 1200], complete: false), at: 3)
        defer { s.close(); account.close() }
        s.turned(to: s.leaf(after: s.leaf)!, forward: true)
        #expect(s.leaf.isEnd)
        s.arrived(book([1200, 1200]))
        #expect(s.leaf.isEnd && s.leaf.face.last == 1)
        #expect(!s.wants().isEmpty)
        #expect(s.leaf(before: s.leaf)?.face.last == 1)
    }

    /// The next ten pages may lie in as many volumes. What is near has its small
    /// pictures at hand all the same, on the way there and on the way back.
    @Test(arguments: [1, 3]) func shortVolumesKeepTheirSmallPictures(_ pages: Int) async throws {
        let who = "\(account.server.absoluteString)|"
        let kept = URL.applicationSupportDirectory.appending(path: "accounts/\(Digest.of(who))/previews")
        var books: [BookSummary] = []
        for n in 1...(36 / pages) {
            let path = LibraryPath("短い話/第\(n)話")
            let b = Book(path: path, work: "短い話", label: "第\(n)話", complete: true,
                         parts: [Part(path: path, title: "第\(n)話", pages: pages)],
                         pages: (1...pages).map { Page(name: "\($0).jpg", version: "v", width: 800, height: 1200) })
            account.store.keep(b, etag: "1")
            books.append(BookSummary(path: path, label: b.label, pages: pages, cover: path.child("1.jpg")))
            // As the server packs them: how many, how long each is, one after the other.
            let words = [UInt32(pages)] + Array(repeating: UInt32(1), count: pages)
            let pack = words.reduce(into: Data()) { d, w in withUnsafeBytes(of: w.littleEndian) { d.append(contentsOf: $0) } }
            try (pack + Data(repeating: 7, count: pages)).write(to: kept.appending(path: LoadedBook(b, trims: false).stamp))
        }
        let s = ReadingSession(account: account, work: Work(id: "短い話", title: "短い話", books: books),
                               spot: Spot(book: books[0].path, page: 0))
        defer { s.close(); account.close() }
        func look() async throws {
            _ = s.wants()
            let near = s.nearby()
            try #require(await until(within: 10) { near.allSatisfy { account.previews.jpeg($0.book, $0.page) != nil } },
                         "not all there at \(s.leaf.book) page \(s.leaf.face.first + 1)")
        }
        while let next = s.leaf(after: s.leaf), !next.isEnd {
            try await look()
            s.turned(to: next, forward: true)
        }
        #expect(s.leaf.book == books.last?.path)
        while let last = s.leaf(before: s.leaf) {
            try await look()
            s.turned(to: last, forward: false)
        }
        #expect(s.leaf.book == books[0].path)
    }

    /// The server looks first at what is waited for.
    @Test func onlyTheVolumeOnScreenIsWaitedFor() async throws {
        let paths = (1...3).map { LibraryPath("潮風/第\($0)巻") }
        @Sendable func asked(_ line: String) -> (path: String, wait: String)? {
            guard line.contains("/api/v1/book?"), let q = URLComponents(string: String(line.split(separator: " ")[1]))?.queryItems,
                  let path = q.first(where: { $0.name == "path" })?.value, let wait = q.first(where: { $0.name == "wait" })?.value else { return nil }
            return (path, wait)
        }
        let server = try Parrot { q in
            guard let (path, wait) = asked(q.line) else { return Parrot.http(500) }
            if wait != "0" { try? await Task.sleep(for: .milliseconds(500)) }
            return Parrot.http(200, Data("""
                {"path":"\(path)","work":"潮風","label":"","kind":"volume","complete":false,
                 "parts":[{"path":"\(path)","title":"","pages":1}],"pages":[{"n":"1.jpg","v":"v"}]}
                """.utf8), ["ETag": "\"1\""])
        }
        func waits(_ i: Int) -> [String] { server.heard.compactMap(asked).filter { $0.path == paths[i].raw }.map(\.wait) }
        let account = Account(credentials: Credentials(server: server.url))
        let books = paths.map { BookSummary(path: $0, label: "", pages: 1, cover: $0.child("1.jpg")) }
        let s = ReadingSession(account: account, work: Work(id: "潮風", title: "潮風", books: books), spot: Spot(book: paths[1], page: 0))
        defer { s.close(); account.close() }
        _ = s.wants()
        try #require(await until(within: 20) { waits(2).count >= 3 && waits(1).contains("25000") })
        #expect(Set(waits(0) + waits(2)) == ["0"])
        s.turned(to: try #require(s.leaf(after: s.leaf)), forward: true)
        #expect(await until(within: 10) { waits(2).contains("25000") })
    }

    private final class Listener: PagerDelegate {
        var looks: [(depth: Double, byHand: Bool)] = []
        func pagerTappedMiddle() {}
        func pagerTurned(to leaf: Leaf, forward: Bool) {}
        func pagerHitEnd(forward: Bool) {}
        func pagerPulled(_ y: CGFloat, _ velocity: CGFloat, _ state: UIGestureRecognizer.State) {}
        func pagerZoomed(_ zoom: CGFloat) {}
        func pagerLooked(_ depth: Double, byHand: Bool) { looks.append((depth, byHand)) }
    }

    @Test func whoeverReadsAloudKnowsAtOnceHowFarDownItIs() async throws {
        let s = session(book([20_000, 1200]), at: 0), listener = Listener()
        defer { s.close(); account.close() }
        s.sank(to: 0.3, in: s.leaf)
        let p = PagerView(session: s, pictures: Pictures(originals: account.originals), previews: account.previews, tone: .white)
        p.delegate = listener
        p.frame = CGRect(origin: .zero, size: phone)
        p.layoutIfNeeded()
        #expect(abs(p.current!.depth! - 0.3) < 0.001)
        // Being laid out is not reading: the controls stay.
        try await Task.sleep(for: .milliseconds(100))
        #expect(listener.looks.allSatisfy { !$0.byHand })
        listener.looks = []
        p.advance(true)
        #expect(listener.looks.count == 1 && listener.looks[0].byHand && listener.looks[0].depth > 0.31)
        // Nothing is drawn any more for a book that was closed.
        p.close()
        p.refreshPictures(animated: false)
        #expect(p.current != nil)
    }
}
