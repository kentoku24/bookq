import Testing
@testable import BookqCore

/// The server forgets what it knows about pages when it could not read all of
/// them, and looks again when it is asked the next time.
@Suite struct FactsTests {
    private func book(_ pages: [Page], parts: [(String, Int)]? = nil, complete: Bool = true) -> Book {
        Book(path: LibraryPath("w"), work: "w", label: "", complete: complete,
             parts: (parts ?? [("w", pages.count)]).map { Part(path: LibraryPath($0.0), title: "", pages: $0.1) }, pages: pages)
    }
    private func known(_ n: String, _ v: String = "v", join: Double = 0) -> Page {
        Page(name: n, version: v, width: 800, height: 1200, lean: 0.5, join: join, cuts: [0.3])
    }
    private func bare(_ n: String, _ v: String = "v") -> Page { Page(name: n, version: v) }

    @Test func whatIsKnownAboutAPageStays() {
        let old = book([known("1"), bare("2"), known("3")])
        let new = book([bare("1"), known("2"), bare("3")])
        #expect(new.keeping(factsOf: old) == book([known("1"), known("2"), known("3")]))
        // Not of one that has changed, and what the server says now counts.
        var other = known("1")
        other.lean = -0.5
        #expect(book([other, bare("2"), bare("3", "w")]).keeping(factsOf: old) == book([other, bare("2"), bare("3", "w")]))
        #expect(book([bare("0"), bare("1")]).keeping(factsOf: old).pages == [bare("0"), known("1")])
    }

    @Test func chaptersMayUseTheSameNames() {
        var second = known("1")
        second.width = 1600
        let old = book([known("1"), second], parts: [("w/a", 1), ("w/b", 1)])
        #expect(book([bare("1"), bare("1")], parts: [("w/a", 1), ("w/b", 1)]).keeping(factsOf: old) == old)
        #expect(book([bare("1")], parts: [("w/b", 1)]).keeping(factsOf: old).pages == [second])
    }

    /// The same file may be listed as a page of the folder it lies in.
    @Test func aPageKeepsTheNameItHasNow() {
        let old = book([known("scan/1"), known("scan/2")])
        let new = book([known("0"), bare("1"), bare("2")], parts: [("w", 1), ("w/scan", 2)])
        #expect(new.keeping(factsOf: old) == book([known("0"), known("1"), known("2")], parts: [("w", 1), ("w/scan", 2)]))
    }

    /// The server cannot say how a page goes on into one that it cannot read.
    @Test func aDrawingOnTwoPagesIsStillOne() {
        let old = book([known("1", join: 2), known("2", join: -1), known("3")])
        #expect(book([known("1"), bare("2"), known("3")]).keeping(factsOf: old) == old)
        #expect(book([bare("1"), known("2", join: -1), known("3")]).keeping(factsOf: old) == old)
        // Another page has come between them.
        let new = book([bare("1"), known("1b"), bare("2"), known("3")])
        #expect(new.keeping(factsOf: old).pages == [known("1"), known("1b"), known("2", join: -1), known("3")])
    }

    @Test func pagesAreTheSameWhateverIsKnownAboutThem() {
        let a = book([known("1"), known("2")])
        #expect(a.hasPages(of: book([bare("1"), bare("2")], complete: false)))
        #expect(!a.hasPages(of: book([bare("1"), bare("2", "w")])))
        #expect(!a.hasPages(of: book([bare("1")])))
        #expect(!a.hasPages(of: book([bare("1"), bare("2")], parts: [("w/a", 1), ("w/b", 1)])))
    }
}
