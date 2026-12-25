import BookqCore
import Foundation
import Testing
@testable import Bookq

/// The server as far as positions and notes go. It refuses a whole request
/// when one time in it is from the future.
private actor Desk {
    var now = Int(Date().timeIntervalSince1970 * 1000)
    /// Says this to whoever brings something.
    var refusal: Int?
    /// Says this to the next one only. The one after that waits so long for
    /// its answer.
    private var stumble: (status: Int, slow: Double)?
    private var isSlow = 0.0
    private(set) var notes: [LibraryPath: Int] = [:]
    private(set) var positions: [String: Position] = [:]
    /// How many notes came with each request; a position counts as none.
    private(set) var brought: [Int] = []

    struct Position: Codable { var folder: String?; var page, total, ts: Int }
    private struct Item: Codable { var key: String; var ts: Int }

    func wait(_ ms: Int) { now += ms }
    func refuse(_ status: Int?) { refusal = status }
    func trip(_ status: Int, thenSlow slow: Double = 0) { stumble = (status, slow) }
    func write(_ p: Position) { positions[p.folder!] = p }

    func answer(_ q: Parrot.Question) async -> Data {
        let url = q.line.split(separator: " ")[1]
        if q.line.hasPrefix("PUT") {
            if let s = stumble {
                (stumble, isSlow) = (nil, s.slow)
                return Parrot.http(s.status)
            }
            let slow = isSlow
            isSlow = 0
            if slow > 0 { try? await Task.sleep(for: .seconds(slow)) }
        }
        if q.line.hasPrefix("GET") {
            struct All: Encodable { var positions: [Position] }
            return url.contains("reading-positions")
                ? Parrot.http(200, try! JSONEncoder().encode(All(positions: Array(positions.values))))
                : Parrot.http(200, Data(#"{"rev":0,"items":[]}"#.utf8))
        }
        if url.contains("reading-positions") {
            brought.append(0)
            var p = try! JSONDecoder().decode(Position.self, from: q.body)
            if let refusal { return Parrot.http(refusal) }
            if p.ts > now + 300_000 { return Parrot.http(400) }
            p.folder = URLComponents(string: String(url))!.queryItems!.first { $0.name == "folder" }!.value
            if p.ts >= positions[p.folder!]?.ts ?? 0 { positions[p.folder!] = p }
            return Parrot.http(200, Data(#"{"status":"ok"}"#.utf8))
        }
        struct Items: Decodable { var items: [Item] }
        let items = try! JSONDecoder().decode(Items.self, from: q.body).items
        brought.append(items.count)
        if let refusal { return Parrot.http(refusal) }
        if items.contains(where: { $0.ts > now + 300_000 }) { return Parrot.http(400) }
        for i in items { notes[LibraryPath(i.key)] = i.ts }
        return Parrot.http(200, Data(#"{"rev":1,"items":[]}"#.utf8))
    }
}

@MainActor
@Suite struct SyncTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let desk = Desk()
    private let server: Parrot
    private let store: Store
    private let library: Library
    private let sync: Sync

    init() throws {
        server = try Parrot { [desk] in await desk.answer($0) }
        store = Store(directory: home)
        let client = Client(server: server.url, bearer: Bearer()) { nil }
        library = Library(store: store, client: client)
        sync = Sync(store: store, client: client, library: library)
    }

    private static let hour = 3_600_000

    private func note(_ key: String, _ ts: Int) { store.keep(Store.Note(key: key, value: "{}", ts: ts), sent: false) }

    private func reading(_ part: String, _ page: Int, _ ts: Int) -> Reading {
        Reading(part: LibraryPath(part), page: page, total: 40, ts: ts)
    }

    @Test func oneNoteFromTheFutureKeepsNoOtherBack() async {
        let now = await desk.now
        for i in 0..<230 { note("mark/a/\(i)", now - 1000 + i) }
        // Two spellings that Swift takes for one.
        let early = ["mark/\u{30AC}", "mark/\u{30AB}\u{3099}"]
        for (i, k) in early.enumerated() { note(k, now + Self.hour + i) }
        await sync.flush()
        #expect(await desk.notes.count == 230)
        #expect(store.unsentNotes().map(\.ts) == [now + Self.hour, now + Self.hour + 1])

        // Not again while nothing has changed, and nobody else waits for them.
        let asked = await desk.brought.count
        await sync.flush()
        #expect(await desk.brought.count == asked)
        note("mark/later", now)
        await sync.flush()
        #expect(await desk.brought.last == 1 && store.unsentNotes().count == 2)

        await desk.wait(Self.hour)
        sync.comeForward()
        #expect(await until(within: 10) { !store.hasUnsent })
        #expect(await desk.notes.count == 233)
        sync.close()
    }

    /// `trips`: the first request gets lost, so that the same one goes out
    /// again.
    @Test(arguments: [false, true]) func aPlaceFromTheFutureIsNotGivenUp(_ trips: Bool) async {
        let now = await desk.now, part = LibraryPath("a/1")
        store.write(reading("b/1", 9, now))
        await sync.flush()
        store.write(reading("a/1", 7, now + Self.hour))
        store.write(reading("a/2", 3, now + Self.hour + 1))
        if trips {
            await desk.trip(500)
            await sync.flush()
            #expect(await desk.brought.count == 1)
        }
        await sync.flush()
        #expect(await desk.positions.keys.sorted() == ["b/1"])
        #expect(store.unsentReadings().map(\.page) == [7, 3])
        await sync.flush()
        #expect(await desk.brought.count == 3)

        // The server never had it, so what someone reads there now is news.
        await desk.write(.init(folder: "a/1", page: 20, total: 40, ts: now + 5))
        var heard: [Reading] = []
        library.moved.listen(sync) { heard += $0 }
        await sync.pull()
        #expect(heard.filter { $0.part == part }.map(\.page) == [20])
        #expect(await until(within: 10) { store.seen()[part] == now + 5 })

        await desk.wait(Self.hour)
        sync.comeForward()
        #expect(await until(within: 10) { !store.hasUnsent })
        #expect(await desk.positions["a/1"]?.page == 7)
        sync.close()
    }

    @Test func whatIsMarkedDuringAnotherTryIsSentToo() async {
        let now = await desk.now
        note("mark/first", now)
        await desk.trip(500, thenSlow: 2)
        await sync.flush()
        let again = Task { await sync.flush() }
        try? await Task.sleep(for: .seconds(1))
        note("mark/second", now + 1)
        library.notesChanged.send()
        await again.value
        #expect(store.unsentNotes().map(\.key) == ["mark/second"])
        #expect(await until(within: 10) { !store.hasUnsent })
        sync.close()
    }

    /// Neither is about what was sent, so nothing is looked for and nothing
    /// counts as sent.
    @Test(arguments: [401, 403]) func whoMayNotWriteKeepsEverything(_ status: Int) async {
        let now = await desk.now
        for i in 0..<5 { note("mark/a/\(i)", now + i) }
        await desk.refuse(status)
        await sync.flush()
        #expect(await desk.brought == [5])
        #expect(store.unsentNotes().count == 5)
        store.write(reading("a/1", 7, now))
        await sync.flush()
        #expect(await desk.brought == [5, 0])
        #expect(store.unsentReadings().count == 1)
        await desk.refuse(nil)
        await sync.flush()
        #expect(!store.hasUnsent)
        sync.close()
    }

    /// Without that, the same request would go out again and again without a
    /// pause.
    @Test(arguments: ["notes", "readings"]) func aFullDiskIsNoReasonToHurry(_ table: String) async throws {
        let outside = Outside(home), now = await desk.now
        if table == "notes" { note("mark/a", now) } else { store.write(reading("a/1", 7, now)) }
        outside("CREATE TRIGGER full BEFORE UPDATE ON \(table) BEGIN SELECT RAISE(ABORT,'full'); END")
        let first = Task { await sync.flush() }
        #expect(await until(within: 10) { await desk.brought.count == 1 })
        try await Task.sleep(for: .seconds(1))
        #expect(await desk.brought.count == 1)
        outside("DROP TRIGGER full")
        // It comes back to it by itself.
        #expect(await until(within: 10) { !store.hasUnsent })
        #expect(await desk.brought.count == 2)
        sync.close()
        await first.value
    }

    @Test func whatStaysUnsentForAnyReasonIsSentOnce() async throws {
        let outside = Outside(home), now = await desk.now
        note("mark/a", now)
        // Says that it was written when it was not.
        outside("CREATE TRIGGER deaf BEFORE UPDATE ON notes BEGIN SELECT RAISE(IGNORE); END")
        let first = Task { await sync.flush() }
        #expect(await until(within: 10) { await desk.brought == [1] })
        try await Task.sleep(for: .seconds(1))
        #expect(await desk.brought == [1])
        sync.close()
        await first.value
    }
}
