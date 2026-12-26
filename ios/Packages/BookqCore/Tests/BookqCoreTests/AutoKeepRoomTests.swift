import XCTest
@testable import BookqCore

/// What automatic volumes take, and which of them go for room.
final class AutoKeepRoomTests: XCTestCase {
    /// Volumes the device keeps by itself, read `days` ago.
    private func automatic(_ leaf: String, _ bytes: Int64, days: Int64 = 0,
                           book: String? = nil) -> AutoKeepRoom.Volume {
        .init(leaf: leaf, book: book, bytes: bytes, isAutomatic: true, lastReadAt: -days)
    }

    private func manual(_ leaf: String, _ bytes: Int64, days: Int64 = 0,
                        book: String? = nil) -> AutoKeepRoom.Volume {
        .init(leaf: leaf, book: book, bytes: bytes, isAutomatic: false, lastReadAt: -days)
    }

    func testOnlyAutomaticVolumesTakeRoom() {
        var room = AutoKeepRoom(limit: 100,
                                volumes: [automatic("a", 50, book: "a"), manual("m", 500, book: "m")],
                                previews: ["a": 10, "m": 7])
        XCTAssertEqual(room.total, 60)
        XCTAssertFalse(room.isFull)
        room.previews["a"] = 50
        XCTAssertEqual(room.total, 100)
        XCTAssertTrue(room.isFull)

        // Two chapters of one book share its previews.
        func total(_ volumes: [AutoKeepRoom.Volume]) -> Int64 {
            AutoKeepRoom(limit: 100, volumes: volumes, previews: ["b": 10]).total
        }
        let one = automatic("b/1", 20, book: "b"), two = automatic("b/2", 20, book: "b")
        XCTAssertEqual(total([one, two]), 50)
        XCTAssertEqual(total([one]), 30)
        XCTAssertEqual(total([one, manual("b/2", 20, book: "b")]), 20)
        XCTAssertEqual(total([automatic("b/1", 20)]), 20, "a volume of an unknown book")
    }

    func testTheLongestUnreadGoesFirst() {
        let room = AutoKeepRoom(limit: 100, volumes: [
            automatic("x", 40, days: 3), automatic("y", 30, days: 9), automatic("z", 40, days: 5),
            manual("m", 90, days: 30),
        ])
        XCTAssertEqual(room.evictions(targets: []), ["y"])
        XCTAssertEqual(room.evictions(targets: ["y"]), ["z"])
        XCTAssertEqual(room.evictions(targets: [], reading: ["y"]), ["z"])
        var enough = room
        enough.limit = 111
        XCTAssertEqual(enough.evictions(targets: []), [], "there is room")
        enough.limit = 110
        XCTAssertEqual(enough.evictions(targets: []), ["y"], "the limit is reached")
    }

    func testWhatMayGiveWayIsSpare() {
        var room = AutoKeepRoom(limit: 100, volumes: [
            automatic("old", 60, days: 9), automatic("open", 10, days: 5), automatic("wanted", 20),
            manual("m", 500),
        ])
        XCTAssertEqual(room.spare(targets: ["wanted"]), 80)
        XCTAssertEqual(room.spare(targets: ["wanted"], reading: ["open"]), 70)
        XCTAssertEqual(room.spare(targets: ["wanted", "open", "old"]), 10)
        room.limit = 70
        XCTAssertEqual(room.spare(targets: ["wanted", "old"]), 0, "never less than nothing")
        // The previews of a book go with its last volume.
        room = AutoKeepRoom(limit: 100, volumes: [automatic("b/1", 20, book: "b")],
                            previews: ["b": 10])
        XCTAssertEqual(room.spare(targets: []), 100)
        XCTAssertEqual(room.spare(targets: ["b/1"]), 70)
    }

    func testTargetsGoFromTheEndOnlyWhenFarOver() {
        let targets = ["first", "second", "third"]
        var room = AutoKeepRoom(limit: 100, volumes: [
            automatic("third", 15), automatic("first", 50), automatic("second", 40),
        ])
        XCTAssertEqual(room.evictions(targets: targets), [])
        room.limit = 90
        XCTAssertEqual(room.evictions(targets: targets), ["third", "second"])
        XCTAssertEqual(room.evictions(targets: targets, reading: ["third"]), ["second"])
        // What nobody wants goes before them.
        room = AutoKeepRoom(limit: 90, volumes: room.volumes + [automatic("old", 30)])
        XCTAssertEqual(room.evictions(targets: targets), ["old", "third", "second"])
        room.limit = 110
        XCTAssertEqual(room.evictions(targets: targets), ["old"])
    }

    func testAVolumeThatDoesNotFitByItself() {
        var room = AutoKeepRoom(limit: 25, volumes: [automatic("v", 20), manual("m", 90)])
        XCTAssertFalse(room.isTooLarge("v", isWhole: false))
        room.setBytes(30, of: "v")
        XCTAssertEqual(room.total, 30)
        XCTAssertTrue(room.isTooLarge("v", isWhole: false))
        XCTAssertTrue(room.isTooLarge("v", isWhole: true))
        // Exactly full: only if there is more to come.
        room.setBytes(25, of: "v")
        XCTAssertTrue(room.isTooLarge("v", isWhole: false))
        XCTAssertFalse(room.isTooLarge("v", isWhole: true))
        XCTAssertFalse(room.isTooLarge("m", isWhole: true))
    }
}
