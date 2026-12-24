import BookqCore
import Foundation
import Testing
@testable import Bookq

/// Signing out ends everything at once, and nothing that was under way comes
/// back to a server that nobody is signed in to any more.
@MainActor
@Suite struct ClosingTests {
    private func client(_ server: URL = URL(string: "http://127.0.0.1:9")!) -> Client {
        Client(server: server, bearer: Bearer()) { nil }
    }

    private func isCancelled(_ e: any Error) -> Bool { (e as? URLError)?.code == .cancelled }

    private func book(_ path: String) -> LoadedBook {
        LoadedBook(Book(path: LibraryPath(path), work: "a", label: "", parts: [Part(path: LibraryPath(path), title: "", pages: 1)],
                        pages: [Page(name: "1.jpg", version: "v", width: 800, height: 1200)]), trims: false)
    }

    /// An invalidated `URLSession` would end the app here, not throw.
    @Test func everyRequestToAClosedServerFails() async {
        let c = client(), path = LibraryPath("a/1")
        c.cancelAll()
        let all: [(String, () async throws -> Void)] = [
            ("data", { _ = try await c.data(c.request("/")) }),
            ("download", { _ = try await c.download(c.original(path, version: "v")) { _ in } }),
            ("works", { _ = try await c.works(etag: nil) }),
            ("hiddenWorks", { _ = try await c.hiddenWorks() }),
            ("book", { _ = try await c.book(path, etag: nil, wait: 0) }),
            ("previews", { _ = try await c.previews(path) }),
            ("thumb", { _ = try await c.thumb(path, width: 400, version: "v") }),
            ("readings", { _ = try await c.readings() }),
            ("put reading", { try await c.put(Reading(part: path, page: 0, total: 1, ts: 1)) }),
            ("notes", { _ = try await c.notes(since: 0) }),
            ("put notes", { _ = try await c.put([Store.Note(key: "k", value: nil, ts: 1)]) }),
            ("setHidden", { try await c.setHidden([path], true) }),
        ]
        for (name, ask) in all {
            await #expect("\(name)") { try await ask() } throws: { isCancelled($0) }
        }
        // Once more changes nothing.
        c.cancelAll()
    }

    @Test func whatIsUnderWayEndsAtOnce() async throws {
        let server = try Parrot(answer: nil), c = client(server.url)
        let data = Task { try await c.data(c.request("/")).0 }
        let file = Task { try await c.download(c.request("/")) { _ in } }
        try #require(await until(within: 10) { server.heard.count == 2 })
        c.cancelAll()
        await #expect { try await data.value } throws: { isCancelled($0) }
        await #expect { try await file.value } throws: { isCancelled($0) }
    }

    /// The moment between finding the door open and making the request is
    /// short; it takes many tries to close it right then.
    @Test func closingWhileOthersAskIsSafe() async {
        for i in 0..<800 {
            let c = client(), r = c.request("/")
            await withTaskGroup(of: Void.self) { g in
                for n in 0..<12 {
                    g.addTask { if n % 2 == 0 { _ = try? await c.data(r) } else { _ = try? await c.download(r) { _ in } } }
                    if n == i % 12 { g.addTask { c.cancelAll() } }
                }
            }
        }
    }

    /// The same moment, at a server that never answers.
    @Test func nobodyIsLeftWaiting() async throws {
        let server = try Parrot(answer: nil)
        for i in 0..<60 {
            let c = client(server.url), r = c.request("/")
            let all = (0..<6).map { _ in Task.detached { _ = try? await c.data(r) } }
            try await Task.sleep(for: .microseconds(i * 10))
            c.cancelAll()
            let closed = ContinuousClock.now
            for t in all { await t.value }
            try #require(ContinuousClock.now - closed < .seconds(5))
        }
    }

    @Test func picturesAreNotAskedForAgainAfterClosing() async throws {
        let server = try Parrot(status: 500)
        var account: Account? = Account(credentials: Credentials(server: server.url))
        weak let previews = account?.previews
        weak let covers = account?.covers
        previews?.load(book("a/1"))
        previews?.fetch(book("a/2"))
        let cover = Task { [covers] in await covers?.image(LibraryPath("a/1/1.jpg"), version: "v") }
        // All three have failed once and are about to try again.
        try #require(await until(within: 10) { server.heard.count >= 3 })
        try await Task.sleep(for: .milliseconds(300))
        let heard = server.heard.count
        account?.close()
        let closed = ContinuousClock.now
        #expect(await cover.value == nil)
        #expect(ContinuousClock.now - closed < .seconds(2))
        previews?.load(book("a/3"))
        previews?.fetch(book("a/4"))
        #expect(await account?.covers.image(LibraryPath("a/3/1.jpg"), version: "v") == nil)
        account = nil
        // Whoever goes on trying would hold on to them.
        #expect(await until(within: 5) { previews == nil && covers == nil })
        #expect(server.heard.count == heard)
    }

    @Test func aClosedAccountLooksForNothingMore() async throws {
        let server = try Parrot(answer: nil)
        var account: Account? = Account(credentials: Credentials(server: server.url))
        weak let released = account
        let library = try #require(account?.library)
        let refresh = Task { await library.refresh() }
        try #require(await until(within: 10) { server.heard.count == 1 })
        account?.close()
        await refresh.value
        // That was not the server being out of reach.
        #expect(!library.isStale)
        await library.refresh()
        #expect(!library.isStale)
        // Something the reader had asked for just before.
        await account?.keep([LibraryPath("a/1")], true)
        account = nil
        #expect(await until(within: 5) { released == nil })
        #expect(server.heard.count == 1)
    }
}
