import BookqCore
import Foundation
import Testing
@testable import Bookq

/// The shelf as the server has it. The first answer can be held back.
private actor Shelves {
    private var works: [Work]
    private(set) var asked = 0
    private var held: CheckedContinuation<Void, Never>?
    private var holds: Bool

    init(_ works: [Work], holds: Bool) { self.works = works; self.holds = holds }

    private struct List: Encodable { var works: [Work] }

    func set(_ new: [Work]) { works = new }
    func release() { holds = false; held?.resume(); held = nil }

    func answer(_ q: Parrot.Question) async -> Data {
        asked += 1
        // What it says was true when it was asked.
        let now = works, tag = "\"\(now.map(\.id).joined(separator: ","))\""
        if holds { await withCheckedContinuation { held = $0 } }
        if q.headers["if-none-match"] == tag { return Parrot.http(304) }
        return Parrot.http(200, try! JSONEncoder().encode(List(works: now)), ["ETag": tag])
    }
}

@MainActor
@Suite struct RefreshTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let one = Work(id: "a", title: "a", books: []), other = Work(id: "b", title: "b", books: [])

    private func library(_ s: Shelves) throws -> (Library, Store, Parrot) {
        let server = try Parrot { await s.answer($0) }, store = Store(directory: home)
        return (Library(store: store, client: Client(server: server.url, bearer: Bearer()) { nil }), store, server)
    }

    @Test func whatWasJustHiddenLeavesTheShelf() async throws {
        let shelves = Shelves([one, other], holds: true), (l, _, server) = try library(shelves)
        let early = Task { await l.refresh() }
        #expect(await until(within: 10) { server.heard.count == 1 })
        // Hidden after the list was made that is on its way.
        await shelves.set([one])
        let changers = (0..<3).map { _ in Task { await l.refreshAfterChange() } }
        let ordinary = Task { await l.refresh() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await shelves.asked == 1)
        await shelves.release()
        await early.value
        await ordinary.value
        for c in changers {
            await c.value
            #expect(l.works.map(\.id) == ["a"])
        }
        // One more for all of them together.
        #expect(await shelves.asked == 2)

        // Nothing under way: one is enough.
        await shelves.set([one, other])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a", "b"])
        #expect(await shelves.asked == 3)
        l.close()
    }

    /// Hidden and at once brought back. The list on disk is written later than
    /// the one on the screen, or not at all.
    @Test func theShelfOnDiskDoesNotSpeakForTheOneOnTheScreen() async throws {
        let shelves = Shelves([one, other], holds: false), (l, store, server) = try library(shelves)
        defer { withExtendedLifetime(server) {} }
        await l.refresh()
        #expect(await until(within: 10) { store.value("worksTag") == "\"a,b\"" })
        Outside(home)("CREATE TRIGGER full BEFORE INSERT ON kv BEGIN SELECT RAISE(ABORT,'full'); END")
        await shelves.set([one])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a"])
        await shelves.set([one, other])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a", "b"])
        l.close()
    }

    @Test func aLongListOfWorksIsCutShort() {
        let works = ["潮風", "夜汽車", "灯台", "岬", "港"].map { Work(id: $0, title: $0, books: []) }
        #expect(Array(works.prefix(1)).names == "「潮風」")
        #expect(Array(works.prefix(3)).names == "「潮風」「夜汽車」「灯台」")
        #expect(works.names == "「潮風」「夜汽車」「灯台」ほか 2 作品")
    }
}
