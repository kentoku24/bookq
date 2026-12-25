import BookqCore
import Foundation
import SQLite3

/// What one account keeps on this device: positions, bookmarks, the library
/// as last seen, and which pictures are on disk.
///
/// One lock, one connection. Every write is on disk (or in the kernel's
/// hands) when the call returns, so the app can be killed right after.
final class Store: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var prepared: [String: OpaquePointer] = [:]
    /// False when the file could not be opened: what is written is then gone
    /// with the app.
    let isOnDisk: Bool

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "reader.sqlite3").path(percentEncoded: false)
        isOnDisk = sqlite3_open(path, &db) == SQLITE_OK
        if !isOnDisk {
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
            "CREATE TABLE IF NOT EXISTS previews(book TEXT PRIMARY KEY, name TEXT, bytes INTEGER) WITHOUT ROWID",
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

    /// False when it was not written: the disk may be full.
    @discardableResult
    private func run(_ sql: String, _ args: [Value] = []) -> Bool {
        lock.withLock { execute(sql, args) }
    }

    private func execute(_ sql: String, _ args: [Value]) -> Bool {
        attempt(sql, args) { _ in Never?.none }.done
    }

    private func step<T>(_ sql: String, _ args: [Value], _ row: (Row) -> T?) -> [T] {
        attempt(sql, args, row).rows
    }

    private func attempt<T>(_ sql: String, _ args: [Value], _ row: (Row) -> T?) -> (rows: [T], done: Bool) {
        var s = prepared[sql]
        if s == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else {
                assertionFailure(String(cString: sqlite3_errmsg(db)))
                return ([], false)
            }
            prepared[sql] = s
        }
        guard let s else { return ([], false) }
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
        var out: [T] = [], result = sqlite3_step(s)
        while result == SQLITE_ROW {
            if let v = row(Row(s: s)) { out.append(v) }
            result = sqlite3_step(s)
        }
        return (out, result == SQLITE_DONE)
    }

    /// Writes all of it, or nothing and returns false.
    @discardableResult
    private func transaction(_ body: () -> Bool) -> Bool {
        lock.withLock {
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return false }
            if body(), sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK { return true }
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return false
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

    /// The works and the tag the server gave them. With the tag of another
    /// list, the server would say for ever that nothing has changed.
    func keepWorks(_ works: [Work], tag: String?, closed: ClosedFiles = ClosedFiles()) {
        guard let list = try? JSONEncoder().encode(works), let files = try? JSONEncoder().encode(closed) else { return }
        let tag = tag.flatMap { try? JSONEncoder().encode($0) }
        transaction {
            execute("INSERT OR REPLACE INTO kv VALUES('works',?)", [.blob(list)])
                && execute("INSERT OR REPLACE INTO kv VALUES('worksTag',?)", [tag.map(Value.blob) ?? .null])
                && execute("INSERT OR REPLACE INTO kv VALUES('closedFiles',?)", [.blob(files)])
        }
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

    /// Records written elsewhere, by default at the server. They replace older
    /// ones.
    @discardableResult
    func adopt(_ all: [Reading], sent: Bool = true) -> Bool {
        transaction {
            all.allSatisfy { r in
                execute("""
                    INSERT INTO readings VALUES(?1,?2,?3,?4,?5) ON CONFLICT(part) DO UPDATE
                      SET page=?2,total=?3,ts=?4,sent=?5 WHERE excluded.ts > ts
                    """,
                    [.text(r.part.raw), .int(r.page), .int(r.total), .int(r.ts), .int(sent ? 1 : 0)])
                    && (!sent || see(r))
            }
        }
    }

    private func see(_ r: Reading) -> Bool {
        execute("INSERT INTO seen VALUES(?1,?2) ON CONFLICT(part) DO UPDATE SET ts=MAX(ts,?2)",
                [.text(r.part.raw), .int(r.ts)])
    }

    func markSeen(_ r: Reading) { _ = lock.withLock { see(r) } }

    /// Take back what `markSeen` said.
    func setSeen(_ part: LibraryPath, _ ts: Int) {
        run("UPDATE seen SET ts=? WHERE part=?", [.int(ts), .text(part.raw)])
    }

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

    /// False when that could not be written, and `r` still waits.
    @discardableResult
    func markSent(_ r: Reading) -> Bool {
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

    func unsentNotes() -> [Note] {
        run("SELECT key,value,ts FROM notes WHERE sent=0 ORDER BY ts", [], Self.note)
    }

    /// False when that could not be written, and all of them still wait.
    @discardableResult
    func markSent(_ notes: [Note]) -> Bool {
        transaction {
            notes.allSatisfy { execute("UPDATE notes SET sent=1 WHERE key=? AND ts=?", [.text($0.key), .int($0.ts)]) }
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

    /// The server gave `book`. When it looks at a volume anew, it says at
    /// first nothing about any page, and later nothing about those that it
    /// cannot read just then. What is known here stays. Returns what is on the
    /// device now.
    @discardableResult
    func take(_ book: Book, etag: String?) -> Book {
        guard let old = self.book(book.path)?.book else {
            keep(book, etag: etag)
            return book
        }
        if old.complete, !book.complete, old.hasPages(of: book) { return old }
        let all = book.keeping(factsOf: old)
        keep(all, etag: etag)
        return all
    }

    /// The volume was opened, or is about to be: evict it last.
    func touch(_ book: LibraryPath) {
        run("INSERT INTO books(path,used) VALUES(?1,?2) ON CONFLICT(path) DO UPDATE SET used=?2",
            [.text(book.raw), .int(Clock.seconds)])
    }

    /// Every volume whose pages are known.
    func knownBooks() -> [LibraryPath] {
        run("SELECT path FROM books WHERE json IS NOT NULL") { $0.text(0).map(LibraryPath.init) }
    }

    func setKept(_ book: LibraryPath, _ on: Bool) {
        run("INSERT INTO books(path,used,kept) VALUES(?1,?2,?3) ON CONFLICT(path) DO UPDATE SET kept=?3",
            [.text(book.raw), .int(Clock.seconds), .int(on ? 1 : 0)])
    }

    func keptBooks() -> [LibraryPath] {
        run("SELECT path FROM books WHERE kept=1 ORDER BY used, rowid") { $0.text(0).map(LibraryPath.init) }
    }

    // MARK: Pictures on disk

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

    /// Files and bytes per volume, without its small pictures: every file is
    /// a page that is here.
    func usage() -> [LibraryPath: (files: Int, bytes: Int)] {
        var out: [LibraryPath: (Int, Int)] = [:]
        for (b, n, z) in run("SELECT book,COUNT(*),SUM(bytes) FROM files GROUP BY book", [], { r in
            r.text(0).map { (LibraryPath($0), r.int(1), r.int(2)) }
        }) { out[b] = (n, z) }
        return out
    }

    private static let all = "(SELECT book,bytes FROM files UNION ALL SELECT book,bytes FROM previews)"

    /// Bytes per volume, with its small pictures.
    func sizes() -> [LibraryPath: Int] {
        var out: [LibraryPath: Int] = [:]
        for (b, z) in run("SELECT book,SUM(bytes) FROM \(Self.all) GROUP BY book", [], { r in
            r.text(0).map { (LibraryPath($0), r.int(1)) }
        }) { out[b] = z }
        return out
    }

    /// Volumes that may be evicted, the longest unread first.
    func evictable() -> [(book: LibraryPath, bytes: Int)] {
        run("""
            SELECT f.book, SUM(f.bytes) FROM \(Self.all) f LEFT JOIN books b ON b.path=f.book
              WHERE COALESCE(b.kept,0)=0 GROUP BY f.book ORDER BY COALESCE(b.used,0)
            """) { r in r.text(0).map { (LibraryPath($0), r.int(1)) } }
    }

    func dropFiles(of book: LibraryPath) {
        run("DELETE FROM files WHERE book=?", [.text(book.raw)])
    }

    /// The small pictures of a volume lie in one file, named after the state
    /// the volume was in. Returns the file that this one replaces.
    func addPreview(_ name: String, book: LibraryPath, bytes: Int) -> String? {
        lock.withLock {
            let old = step("SELECT name FROM previews WHERE book=?", [.text(book.raw)]) { $0.text(0) }.first
            _ = step("INSERT OR REPLACE INTO previews VALUES(?,?,?)",
                     [.text(book.raw), .text(name), .int(bytes)]) { _ in Never?.none }
            return old == name ? nil : old
        }
    }

    func previewNames() -> [String] { run("SELECT name FROM previews") { $0.text(0) } }

    /// Volumes nobody asked for of which only the small pictures are here.
    func previewsAlone() -> [LibraryPath] {
        run("""
            SELECT book FROM previews p WHERE NOT EXISTS(SELECT 1 FROM files WHERE book=p.book)
              AND NOT EXISTS(SELECT 1 FROM books WHERE path=p.book AND kept=1)
            """) { $0.text(0).map(LibraryPath.init) }
    }

    /// Returns the file to remove.
    func dropPreview(of book: LibraryPath) -> String? {
        run("DELETE FROM previews WHERE book=? RETURNING name", [.text(book.raw)]) { $0.text(0) }.first
    }

    /// Forget everything this account read or marked on this device.
    func wipe() {
        for t in ["kv", "readings", "seen", "notes", "books", "files", "previews"] { run("DELETE FROM \(t)") }
    }
}
