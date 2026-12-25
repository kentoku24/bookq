import BookqCore
import Foundation
import SQLite3
import Testing
@testable import Bookq

/// Someone else at the same file, to make it behave like a full disk.
final class Outside {
    private var db: OpaquePointer?
    init(_ home: URL) {
        sqlite3_open(home.appending(path: "reader.sqlite3").path(percentEncoded: false), &db)
        sqlite3_busy_timeout(db, 2000)
    }
    deinit { sqlite3_close(db) }

    func callAsFunction(_ sql: String) {
        var why: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &why) != SQLITE_OK { Issue.record("\(why.map { String(cString: $0) } ?? "?")") }
    }
}

/// What is on this device survives whatever happens to the app.
@Suite struct StoreTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func reading(_ part: String, _ page: Int, _ ts: Int) -> Reading {
        Reading(part: LibraryPath(part), page: page, total: 40, ts: ts)
    }

    @Test func aPlaceIsOnDiskAsSoonAsItIsWritten() {
        let app = Store(directory: home)
        app.write(reading("a/1", 7, 100))
        // Another process, while the first one never got to close anything.
        let next = Store(directory: home)
        #expect(next.readings()[LibraryPath("a/1")]?.page == 7)
        #expect(next.unsentReadings().count == 1)
        withExtendedLifetime(app) {}
    }

    @Test func theNewerRecordWinsWhicheverWayItCame() {
        let s = Store(directory: home)
        s.write(reading("a/1", 7, 100))
        s.adopt([reading("a/1", 3, 90)])
        #expect(s.readings()[LibraryPath("a/1")]?.page == 7)
        #expect(s.hasUnsent)
        s.adopt([reading("a/1", 12, 110)])
        #expect(s.readings()[LibraryPath("a/1")]?.page == 12)
        #expect(!s.hasUnsent)
    }

    @Test func turningOnWhileARecordIsBeingSentKeepsTheNewOneWaiting() {
        let s = Store(directory: home)
        let first = reading("a/1", 7, 100)
        s.write(first)
        s.write(reading("a/1", 8, 101))
        s.markSent(first)
        #expect(s.unsentReadings().map(\.page) == [8])
    }

    /// The server tells names apart by their bytes, Swift does not.
    @Test func namesThatLookAlikeAreKeptApart() {
        let s = Store(directory: home)
        let composed = "ガ/1", decomposed = "カ\u{3099}/1"
        s.write(reading(composed, 1, 100))
        s.write(reading(decomposed, 2, 100))
        #expect(s.readings().count == 2)
        #expect(s.readings()[LibraryPath(decomposed)]?.page == 2)
    }

    @Test func aRemovedBookmarkDoesNotComeBackFromTheServer() {
        let s = Store(directory: home)
        s.write("mark/a/1/003.jpg", "{}")
        let old = s.notes(prefix: "mark/")[0]
        s.write("mark/a/1/003.jpg", nil)
        #expect(s.notes(prefix: "mark/").isEmpty)
        s.keep(old, sent: true)
        #expect(s.notes(prefix: "mark/").isEmpty)
    }

    @Test func volumesAskedForAreNeverMadeRoomWith() {
        let s = Store(directory: home)
        for b in ["a/1", "a/2"] {
            s.touch(LibraryPath(b))
            s.addFile(b + ".jpg", book: LibraryPath(b), bytes: 10)
        }
        s.setKept(LibraryPath("a/1"), true)
        #expect(s.evictable().map(\.book) == [LibraryPath("a/2")])
    }

    @Test func smallPicturesTakeRoomButAreNoPages() {
        let s = Store(directory: home)
        let pages = LibraryPath("a/1"), alone = LibraryPath("a/2")
        s.addFile("1.jpg", book: pages, bytes: 10)
        _ = s.addPreview("one", book: pages, bytes: 5)
        _ = s.addPreview("two", book: alone, bytes: 7)
        #expect(s.usage().mapValues(\.files) == [pages: 1])
        #expect(s.sizes() == [pages: 15, alone: 7])
        // Not a single page of the second one is here, and yet it can go.
        #expect(Dictionary(uniqueKeysWithValues: s.evictable().map { ($0.book, $0.bytes) }) == [pages: 15, alone: 7])
        s.setKept(alone, true)
        #expect(s.evictable().map(\.book) == [pages])
        #expect(s.dropPreview(of: alone) == "two")
        #expect(s.sizes() == [pages: 15])
    }

    /// Whoever asks hears of it, half a change is not made, and once there is
    /// room everything goes on.
    @Test func aFullDiskIsNoticed() {
        let s = Store(directory: home), outside = Outside(home)
        s.write(reading("a/1", 7, 100))
        for k in ["mark/1", "mark/2"] { s.write(k, "{}") }
        let waiting = s.unsentNotes()
        outside("CREATE TRIGGER full BEFORE UPDATE ON notes WHEN NEW.key='mark/2' BEGIN SELECT RAISE(ABORT,'full'); END")
        outside("CREATE TRIGGER full2 BEFORE UPDATE ON readings BEGIN SELECT RAISE(ABORT,'full'); END")
        #expect(!s.markSent(waiting) && !s.markSent(reading("a/1", 7, 100)))
        #expect(s.unsentNotes().count == 2 && s.unsentReadings().count == 1)
        outside("DROP TRIGGER full; DROP TRIGGER full2")
        #expect(s.markSent(waiting) && s.markSent(reading("a/1", 7, 100)))
        #expect(!s.hasUnsent)
    }

    @Test func aListIsNeverKeptWithTheTagOfAnother() {
        let s = Store(directory: home), outside = Outside(home)
        s.keepWorks([Work(id: "a", title: "a", books: [])], tag: "1")
        outside("CREATE TRIGGER full BEFORE INSERT ON kv WHEN NEW.key='worksTag' BEGIN SELECT RAISE(ABORT,'full'); END")
        s.keepWorks([Work(id: "b", title: "b", books: [])], tag: "2")
        #expect(s.value("works", as: [Work].self)?.map(\.id) == ["a"] && s.value("worksTag") == "1")
        outside("DROP TRIGGER full")
        s.keepWorks([Work(id: "b", title: "b", books: [])], tag: nil)
        #expect(s.value("works", as: [Work].self)?.map(\.id) == ["b"] && s.value("worksTag", as: String.self) == nil)
    }

    @Test func aVolumeHasSmallPicturesOfOneStateOnly() {
        let s = Store(directory: home)
        #expect(s.addPreview("before", book: LibraryPath("a/1"), bytes: 5) == nil)
        #expect(s.addPreview("before", book: LibraryPath("a/1"), bytes: 5) == nil)
        #expect(s.addPreview("after", book: LibraryPath("a/1"), bytes: 6) == "before")
        #expect(s.previewNames() == ["after"])
    }
}
