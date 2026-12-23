import BookqCore
import Foundation
import Testing
@testable import Bookq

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
}
