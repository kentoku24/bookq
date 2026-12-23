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

    @Test func comingBackToAStripComesBackToTheSameLines() {
        let s = session(book([1200, 20_000, 1200, 20_000, 1200]), at: 1)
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
        s.turned(to: s.leaf(after: s.leaf)!, forward: true)
        #expect(s.leaf.isEnd)
        s.arrived(book([1200, 1200]))
        #expect(s.leaf.isEnd && s.leaf.face.last == 1)
        #expect(!s.wants().isEmpty)
        #expect(s.leaf(before: s.leaf)?.face.last == 1)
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
