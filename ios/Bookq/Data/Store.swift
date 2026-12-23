import BookqCore
import Foundation
import SQLite3

/// What one account keeps on this device: positions, bookmarks, the library
/// as last seen, and which originals are on disk.
///
/// One lock, one connection. Every write is on disk (or in the kernel's
/// hands) when the call returns, so the app can be killed right after.
final class Store: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var prepared: [String: OpaquePointer] = [:]

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "reader.sqlite3").path(percentEncoded: false)
        if sqlite3_open(path, &db) != SQLITE_OK {
            // Nothing here is worth refusing to open a book for.
            sqlite3_close(db)
            db = nil
            sqlite3_open(":memory:", &db)
        }
        sqlite3_busy_timeout(db, 2000)
        for sql in [
            "PRAGMA journal_mode=WAL", "PRAGMA synchronous=NORMAL",
            "CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID",
            """
            CREATE TABLE IF NOT EXISTS readings(part TEXT PRIMARY KEY, page INTEGER, total INTEGER,
              ts INTEGER, sent INTEGER) WITHOUT ROWID
            """,
            // The newest record of each part known to be on the server.
            "CREATE TABLE IF NOT EXISTS seen(part TEXT PRIMARY KEY, ts INTEGER) WITHOUT ROWID",
            """
            CREATE TABLE IF NOT EXISTS notes(key TEXT PRIMARY KEY, value TEXT, ts INTEGER,
              sent INTEGER) WITHOUT ROWID
            """,
            """
            CREATE TABLE IF NOT EXISTS books(path TEXT PRIMARY KEY, json BLOB, etag TEXT, used INTEGER,
              kept INTEGER DEFAULT 0)
            """,
            """
            CREATE TABLE IF NOT EXISTS files(name TEXT PRIMARY KEY, book TEXT, bytes INTEGER)
              WITHOUT ROWID
            """,
            "CREATE INDEX IF NOT EXISTS files_book ON files(book)",
        ] { sqlite3_exec(db, sql, nil, nil, nil) }
    }

    deinit {
        for s in prepared.values { sqlite3_finalize(s) }
        sqlite3_close(db)
    }

    // MARK: Statements

    enum Value {
        case int(Int), text(String), blob(Data), null
    }

    struct Row {
        fileprivate let s: OpaquePointer
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(s, i)) }
        func text(_ i: Int32) -> String? {
            guard let p = sqlite3_column_text(s, i) else { return nil }
            let n = Int(sqlite3_column_bytes(s, i))
            return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
        }
        func data(_ i: Int32) -> Data? {
            guard let p = sqlite3_column_blob(s, i) else { return nil }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(s, i)))
        }
    }

    private static let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    private func run<T>(_ sql: String, _ args: [Value] = [], _ row: (Row) -> T?) -> [T] {
        lock.withLock { step(sql, args, row) }
    }

    private func run(_ sql: String, _ args: [Value] = []) {
        _ = lock.withLock { step(sql, args) { _ in Never?.none } }
    }

    private func step<T>(_ sql: String, _ args: [Value], _ row: (Row) -> T?) -> [T] {
        var s = prepared[sql]
        if s == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else {
                assertionFailure(String(cString: sqlite3_errmsg(db)))
                return []
            }
            prepared[sql] = s
        }
        guard let s else { return [] }
        defer { sqlite3_reset(s); sqlite3_clear_bindings(s) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case .int(let v): sqlite3_bind_int64(s, n, Int64(v))
            case .text(let v): sqlite3_bind_text(s, n, v, Int32(v.utf8.count), Self.copy)
            case .blob(let v): v.withUnsafeBytes { _ = sqlite3_bind_blob(s, n, $0.baseAddress, Int32(v.count), Self.copy) }
            case .null: sqlite3_bind_null(s, n)
            }
        }
        var out: [T] = []
        while sqlite3_step(s) == SQLITE_ROW { if let v = row(Row(s: s)) { out.append(v) } }
        return out
    }

    private func transaction(_ body: () -> Void) {
        lock.withLock {
            sqlite3_exec(db, "BEGIN", nil, nil, nil)
            body()
            sqlite3_exec(db, "COMMIT", nil, nil, nil)
        }
    }

    // MARK: Small things

    func value<T: Decodable>(_ key: String, as type: T.Type = T.self) -> T? {
        run("SELECT value FROM kv WHERE key=?", [.text(key)]) { $0.data(0) }.first
            .flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    func set(_ key: String, _ value: (some Encodable)?) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            run("DELETE FROM kv WHERE key=?", [.text(key)])
            return
        }
        run("INSERT OR REPLACE INTO kv VALUES(?,?)", [.text(key), .blob(data)])
    }

    // MARK: Where the reader is

    func readings() -> [LibraryPath: Reading] {
        var out: [LibraryPath: Reading] = [:]
        for r in run("SELECT part,page,total,ts FROM readings", [], Self.reading) { out[r.part] = r }
        return out
    }

    private static func reading(_ r: Row) -> Reading? {
        r.text(0).map { Reading(part: LibraryPath($0), page: r.int(1), total: r.int(2), ts: r.int(3)) }
    }

    /// The reader is here now, whatever was known before.
    func write(_ r: Reading) {
        run("INSERT OR REPLACE INTO readings VALUES(?,?,?,?,0)",
            [.text(r.part.raw), .int(r.page), .int(r.total), .int(r.ts)])
    }

    /// Records from the server. They replace older ones.
    func adopt(_ all: [Reading]) {
        transaction {
            for r in all {
                _ = step("""
                    INSERT INTO readings VALUES(?1,?2,?3,?4,1) ON CONFLICT(part) DO UPDATE
                      SET page=?2,total=?3,ts=?4,sent=1 WHERE excluded.ts > ts
                    """,
                    [.text(r.part.raw), .int(r.page), .int(r.total), .int(r.ts)]) { _ in Never?.none }
                see(r)
            }
        }
    }

    private func see(_ r: Reading) {
        _ = step("INSERT INTO seen VALUES(?1,?2) ON CONFLICT(part) DO UPDATE SET ts=MAX(ts,?2)",
                 [.text(r.part.raw), .int(r.ts)]) { _ in Never?.none }
    }

    func markSeen(_ r: Reading) { lock.withLock { see(r) } }

    func seen() -> [LibraryPath: Int] {
        var out: [LibraryPath: Int] = [:]
        for (p, t) in run("SELECT part,ts FROM seen", [], { r in r.text(0).map { (LibraryPath($0), r.int(1)) } }) { out[p] = t }
        return out
    }

    var hasUnsent: Bool {
        run("SELECT 1 FROM readings WHERE sent=0 UNION ALL SELECT 1 FROM notes WHERE sent=0 LIMIT 1") { _ in true }.first ?? false
    }

    func unsentReadings() -> [Reading] {
        run("SELECT part,page,total,ts FROM readings WHERE sent=0 ORDER BY ts", [], Self.reading)
    }

    func markSent(_ r: Reading) {
        run("UPDATE readings SET sent=1 WHERE part=? AND ts=?", [.text(r.part.raw), .int(r.ts)])
    }

    // MARK: Bookmarks and corrected pairs

    struct Note: Sendable {
        var key: String
        /// JSON, or nil once removed.
        var value: String?
        var ts: Int
    }

    private static func note(_ r: Row) -> Note? {
        r.text(0).map { Note(key: $0, value: r.text(1), ts: r.int(2)) }
    }

    func notes(prefix: String) -> [Note] {
        run("SELECT key,value,ts FROM notes WHERE key >= ?1 AND key < ?1 || char(1114111) AND value IS NOT NULL",
            [.text(prefix)], Self.note)
    }

    @discardableResult
    func keep(_ n: Note, sent: Bool) -> Bool {
        run("""
            INSERT INTO notes VALUES(?1,?2,?3,?4) ON CONFLICT(key) DO UPDATE
              SET value=?2,ts=?3,sent=?4 WHERE excluded.ts > ts RETURNING 1
            """,
            [.text(n.key), n.value.map(Value.text) ?? .null, .int(n.ts), .int(sent ? 1 : 0)]) { _ in true }
            .first ?? false
    }

    /// The reader changed this here and now.
    func write(_ key: String, _ value: String?) {
        run("""
            INSERT INTO notes VALUES(?1,?2,?3,0) ON CONFLICT(key) DO UPDATE SET value=?2,sent=0,
              ts=CASE WHEN ts>=?3 AND ts-?3<?4 THEN ts+1 ELSE ?3 END
            """,
            [.text(key), value.map(Value.text) ?? .null, .int(Clock.stamp()), .int(Clock.future)])
    }

    func unsentNotes(limit: Int) -> [Note] {
        run("SELECT key,value,ts FROM notes WHERE sent=0 ORDER BY ts LIMIT ?", [.int(limit)], Self.note)
    }

    func markSent(_ notes: [Note]) {
        transaction {
            for n in notes {
                _ = step("UPDATE notes SET sent=1 WHERE key=? AND ts=?", [.text(n.key), .int(n.ts)]) { _ in Never?.none }
            }
        }
    }

    // MARK: Volumes

    func book(_ path: LibraryPath) -> (book: Book, etag: String?)? {
        run("SELECT json,etag FROM books WHERE path=? AND json IS NOT NULL", [.text(path.raw)]) { r in
            r.data(0).flatMap { try? JSONDecoder().decode(Book.self, from: $0) }.map { ($0, r.text(1)) }
        }.first
    }

    func keep(_ book: Book, etag: String?) {
        guard let json = try? JSONEncoder().encode(book) else { return }
        run("""
            INSERT INTO books(path,json,etag,used) VALUES(?1,?2,?3,?4) ON CONFLICT(path) DO UPDATE
              SET json=?2,etag=?3
            """, [.text(book.path.raw), .blob(json), etag.map(Value.text) ?? .null, .int(Clock.seconds)])
    }

    /// The volume was opened, or is about to be: evict it last.
    func touch(_ book: LibraryPath) {
        run("INSERT INTO books(path,used) VALUES(?1,?2) ON CONFLICT(path) DO UPDATE SET used=?2",
            [.text(book.raw), .int(Clock.seconds)])
    }

    func setKept(_ book: LibraryPath, _ on: Bool) {
        run("INSERT INTO books(path,used,kept) VALUES(?1,?2,?3) ON CONFLICT(path) DO UPDATE SET kept=?3",
            [.text(book.raw), .int(Clock.seconds), .int(on ? 1 : 0)])
    }

    func keptBooks() -> [LibraryPath] {
        run("SELECT path FROM books WHERE kept=1 ORDER BY used, rowid") { $0.text(0).map(LibraryPath.init) }
    }

    // MARK: Originals on disk

    func addFile(_ name: String, book: LibraryPath, bytes: Int) {
        run("INSERT OR REPLACE INTO files VALUES(?,?,?)", [.text(name), .text(book.raw), .int(bytes)])
    }

    func dropFile(_ name: String) {
        run("DELETE FROM files WHERE name=?", [.text(name)])
    }

    func fileNames(of book: LibraryPath? = nil) -> [String] {
        if let book { return run("SELECT name FROM files WHERE book=?", [.text(book.raw)]) { $0.text(0) } }
        return run("SELECT name FROM files") { $0.text(0) }
    }

    /// Bytes and files per volume.
    func usage() -> [LibraryPath: (files: Int, bytes: Int)] {
        var out: [LibraryPath: (Int, Int)] = [:]
        for (b, n, z) in run("SELECT book,COUNT(*),SUM(bytes) FROM files GROUP BY book", [], { r in
            r.text(0).map { (LibraryPath($0), r.int(1), r.int(2)) }
        }) { out[b] = (n, z) }
        return out
    }

    /// Volumes that may be evicted, the longest unread first.
    func evictable() -> [(book: LibraryPath, bytes: Int)] {
        run("""
            SELECT f.book, SUM(f.bytes) FROM files f LEFT JOIN books b ON b.path=f.book
              WHERE COALESCE(b.kept,0)=0 GROUP BY f.book ORDER BY COALESCE(b.used,0)
            """) { r in r.text(0).map { (LibraryPath($0), r.int(1)) } }
    }

    func dropFiles(of book: LibraryPath) {
        run("DELETE FROM files WHERE book=?", [.text(book.raw)])
    }

    /// Forget everything this account read or marked on this device.
    func wipe() {
        for t in ["kv", "readings", "seen", "notes", "books", "files"] { run("DELETE FROM \(t)") }
    }
}
