import BookqCore
import Foundation
import Testing
@testable import Bookq

/// Someone comes from the app before this one.
@MainActor
@Suite struct LeftoversTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let suite = "leftovers-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let store: Store
    private let server = URL(string: "https://books.example.ts.net")!
    private let me = "me@example.com"

    init() {
        defaults = UserDefaults(suiteName: suite)!
        store = Store(directory: home)
    }

    /// As the earlier version wrote them.
    private struct Entry: Codable { var page, total, ts: Int; var title: String? }

    private func leave(_ key: String, _ all: [String: Entry], in d: UserDefaults? = nil) throws {
        (d ?? defaults).set(try JSONEncoder().encode(all), forKey: key)
    }

    private func take(_ email: String?, _ s: Store? = nil) {
        Leftovers.takePositions(from: defaults, server: server, email: email, into: s ?? store)
    }

    private func page(_ part: String) -> Int? { store.readings()[LibraryPath(part)]?.page }

    @Test func myPlacesComeAlongAndNobodyElses() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let mine = "bookq_progress_v1:Books.example.ts.net|Me@Example.com"
        let others = ["bookq_progress_v1:books.example.ts.net|you@example.com", "bookq_progress_v1:other.ts.net|me@example.com",
                      "bookq_progress_v1:books.example.ts.net|anon"]
        try leave(mine, ["a/1": Entry(page: 7, total: 40, ts: 100, title: "a"), "a/2": Entry(page: 8, total: 40, ts: 100),
                         "a/3": Entry(page: 9, total: 40, ts: 100), "bad": Entry(page: -1, total: 0, ts: 100)])
        for k in others { try leave(k, ["b/1": Entry(page: 1, total: 40, ts: 100)]) }
        // Read here since, on this device and on another one.
        store.write(Reading(part: LibraryPath("a/2"), page: 20, total: 40, ts: 200))
        store.adopt([Reading(part: LibraryPath("a/3"), page: 3, total: 40, ts: 50)])
        take(me)
        #expect(page("a/1") == 7 && page("a/2") == 20 && page("a/3") == 9 && store.readings().count == 3)
        #expect(Set(store.unsentReadings().map(\.part.raw)) == ["a/1", "a/2", "a/3"])
        // The server has not heard of these: whatever it says is news.
        #expect(store.seen()[LibraryPath("a/1")] == nil)
        #expect(defaults.object(forKey: mine) == nil)
        for k in others { #expect(defaults.object(forKey: k) != nil, "\(k)") }
        // Whoever has no name takes what was read without one.
        let nobody = Store(directory: home.appending(path: "nobody"))
        take(nil, nobody)
        #expect(nobody.readings().count == 1 && defaults.object(forKey: others[2]) == nil)
    }

    @Test func placesWithoutANameGoToTheFirstWhoSignsInWithoutAnyOther() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = "bookq_progress_v1"
        try leave(old, ["a/1": Entry(page: 7, total: 40, ts: 100)])
        try leave("\(old):books.example.ts.net|you@example.com", ["b/1": Entry(page: 1, total: 40, ts: 100)])
        take(nil)
        let yours = Store(directory: home.appending(path: "yours"))
        // Not the second time either, when their own are no longer there.
        for _ in 0..<2 { take("you@example.com", yours) }
        #expect(store.readings().isEmpty && yours.readings().keys.map(\.raw) == ["b/1"])
        #expect(defaults.object(forKey: old) != nil)
        take(me)
        #expect(page("a/1") == 7 && defaults.object(forKey: old) == nil)
    }

    @Test func whatCannotBeReadIsNotTriedForEver() {
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "bookq_progress_v1:books.example.ts.net|\(me)"
        for broken in [Data("{".utf8), "text"] as [Any] {
            defaults.set(broken, forKey: key)
            take(me)
            #expect(defaults.object(forKey: key) == nil && store.readings().isEmpty)
        }
    }

    @Test func placesThatCouldNotBeWrittenStayWhereTheyAre() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "bookq_progress_v1:books.example.ts.net|\(me)", outside = Outside(home)
        try leave(key, ["a/1": Entry(page: 7, total: 40, ts: 100)])
        outside("CREATE TRIGGER full BEFORE INSERT ON readings BEGIN SELECT RAISE(ABORT,'full'); END")
        take(me)
        #expect(defaults.object(forKey: key) != nil)
        // A store that ends with the app is no place for them.
        let file = home.appending(path: "file")
        try Data().write(to: file)
        take(me, Store(directory: file))
        #expect(defaults.object(forKey: key) != nil)
        outside("DROP TRIGGER full")
        take(me)
        #expect(page("a/1") == 7 && defaults.object(forKey: key) == nil)
    }

    /// From the moment the account is open, before the server has answered,
    /// and then on the server too.
    @Test func anAccountOpensWithThem() async throws {
        let server = try Parrot { q in
            Parrot.http(200, Data(q.line.contains("reader-state") ? #"{"rev":0,"items":[]}"#.utf8 : #"{"positions":[]}"#.utf8))
        }
        let who = "\(UUID().uuidString.lowercased())@bookq.local", key = "bookq_progress_v1:127.0.0.1|\(who)"
        try leave(key, ["a/1": Entry(page: 7, total: 40, ts: 100)], in: .standard)
        let c = Credentials(server: server.url)
        c.bearer.token = "e30.\(Data(#"{"sub":"\#(who)"}"#.utf8).base64EncodedString()).x"
        let a = Account(credentials: c)
        defer { a.close() }
        #expect(a.library.readings[LibraryPath("a/1")]?.page == 7)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
        await a.sync.flush()
        #expect(server.heard.contains { $0.hasPrefix("PUT") && $0.contains("reading-positions") })
        #expect(!a.store.hasUnsent)
    }

    @Test func everythingElseGoes() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default, documents = home.appending(path: "documents"), support = home.appending(path: "support")
        // One is half gone: the app was ended while it was at it.
        for d in ["documents/BookqOffline/a%7Cb/work", "documents/Mine", "support/visibility", "support/accounts/x"] {
            try files.createDirectory(at: home.appending(path: d), withIntermediateDirectories: true)
        }
        for f in ["documents/BookqOffline/a%7Cb/work/1.jpg", "support/tree-books.json", "support/tree.txt", "support/visibility/last-owner.txt"] {
            try Data([1]).write(to: home.appending(path: f))
        }
        for k in ["bookq.pairSync.v1", "bookq.pairSync.v1.books.example.ts.net", "originalImages", "browseLayout", "serverURL"] {
            defaults.set("x", forKey: k)
        }
        for k in ["server", "roomGB", "bookq_progress_v1:books.example.ts.net|you@example.com"] { defaults.set("x", forKey: k) }
        try KeychainStore.save(token: "old", account: "native-token-pair")
        try KeychainStore.save(token: "new", account: "leftovers-test")
        defer { KeychainStore.delete(account: "leftovers-test") }

        // Once more changes nothing.
        for _ in 0..<2 { Leftovers.clear(defaults, documents: documents, support: support) }
        #expect(try files.contentsOfDirectory(atPath: documents.path(percentEncoded: false)) == ["Mine"])
        #expect(try Set(files.contentsOfDirectory(atPath: support.path(percentEncoded: false))) == ["accounts", "tree.txt"])
        #expect(Set(defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? [])
                == ["server", "roomGB", "bookq_progress_v1:books.example.ts.net|you@example.com"])
        #expect(KeychainStore.load(account: "native-token-pair") == nil)
        #expect(KeychainStore.load(account: "leftovers-test") == "new")
    }

    @Test func theAddressNeedNotBeTypedAgain() {
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(Leftovers.address(in: defaults) == nil)
        defaults.set(" Books.example.ts.net/ ", forKey: "serverURL")
        #expect(Leftovers.address(in: defaults) == server)
        defaults.set("http://books.example.ts.net", forKey: "serverURL")
        #expect(Leftovers.address(in: defaults) == nil)
    }
}
