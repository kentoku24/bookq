import XCTest
@testable import Bookq

/// The series header's one button, by how far the series is read.
@MainActor
final class SeriesHeaderTests: XCTestCase {
    private typealias Entry = ReadingProgressStore.Entry
    private let works = ["S/vol1", "S/vol2", "S/vol3"]

    private func primary(_ entries: [String: Entry]) -> SeriesHeader.Primary? {
        SeriesHeader.primary(works: works, leaves: works, entry: { entries[$0] })
    }

    private func read(_ page: Int, of total: Int, ts: Int = 1) -> Entry {
        Entry(page: page, total: total, ts: ts, title: nil, lastVisible: nil)
    }

    /// Nothing read: start the first volume (not "from the beginning").
    func testNothingReadStartsTheFirstVolume() {
        XCTAssertEqual(primary([:]), .start(path: "S/vol1"))
    }

    /// A volume in progress, the newest of several: resume it.
    func testAVolumeInProgressIsResumed() {
        XCTAssertEqual(primary(["S/vol1": read(4, of: 10, ts: 1),
                                "S/vol2": read(2, of: 10, ts: 5)]),
                       .resume(path: "S/vol2", page: 2))
    }

    /// Some finished, none in progress: the first unread volume — before,
    /// the button reopened volume 1.
    func testFinishedVolumesLeadToTheNextUnreadOne() {
        XCTAssertEqual(primary(["S/vol1": read(9, of: 10)]), .next(path: "S/vol2"))
        XCTAssertEqual(primary(["S/vol1": read(9, of: 10), "S/vol3": read(9, of: 10)]),
                       .next(path: "S/vol2"))
    }

    /// The next volume follows the one finished last: earlier volumes can
    /// be read without a position on this device (read elsewhere, or past
    /// the 50 it keeps), and the button went back to volume 1.
    func testNextFollowsTheVolumeFinishedLast() {
        let works = (1...5).map { "S/vol\($0)" }
        func primary(_ entries: [String: Entry]) -> SeriesHeader.Primary? {
            SeriesHeader.primary(works: works, leaves: works, entry: { entries[$0] })
        }
        XCTAssertEqual(primary(["S/vol3": read(9, of: 10)]), .next(path: "S/vol4"))
        XCTAssertEqual(primary(["S/vol4": read(9, of: 10, ts: 1), "S/vol2": read(9, of: 10, ts: 2)]),
                       .next(path: "S/vol3"), "the one finished last, not the furthest")
        XCTAssertEqual(primary(["S/vol2": read(9, of: 10, ts: 2), "S/vol3": read(9, of: 10, ts: 1)]),
                       .next(path: "S/vol4"), "a finished one in between is skipped")
        XCTAssertEqual(primary(["S/vol5": read(9, of: 10)]), .next(path: "S/vol1"),
                       "nothing after it: the first unread one")
    }

    /// 読む on a series tile and a tap on a Downloads row open what the
    /// button would: a volume in progress where it was left, any other from
    /// its first page. They reopened volume 1 at its last page.
    func testOpeningASeriesFollowsTheButton() {
        func opening(_ entries: [String: Entry]) -> [String] {
            SeriesHeader.opening(leaves: works, entry: { entries[$0] })
                .map { [$0.path, $0.fromStart ? "start" : "resume"] } ?? []
        }
        XCTAssertEqual(opening(["S/vol1": read(9, of: 10)]), ["S/vol2", "start"])
        XCTAssertEqual(opening(["S/vol1": read(9, of: 10), "S/vol2": read(2, of: 10)]),
                       ["S/vol2", "resume"])
        XCTAssertEqual(opening(Dictionary(uniqueKeysWithValues: works.map { ($0, read(9, of: 10)) })),
                       ["S/vol1", "start"])
        XCTAssertNil(SeriesHeader.opening(leaves: [], entry: { _ in nil }))
        // A folder of extras sorts before the volumes; the header lists
        // the volumes only, and starts with the first of them.
        XCTAssertEqual(SeriesHeader.opening(works: works, leaves: ["S/extra/ex1"] + works,
                                            entry: { _ in nil })?.path, "S/vol1")
    }

    /// One book on its own opens as its tile does: at its saved page, also
    /// when it is finished.
    func testOpeningASingleBookKeepsItsSavedPage() {
        let entry = read(9, of: 10)
        let opening = SeriesHeader.opening(leaves: ["Book"], entry: { _ in entry })
        XCTAssertEqual(opening?.path, "Book")
        XCTAssertEqual(opening?.fromStart, false)
    }

    /// Everything finished: read again from the first.
    func testAllFinishedRereadsFromTheFirst() {
        XCTAssertEqual(primary(Dictionary(uniqueKeysWithValues: works.map { ($0, read(9, of: 10)) })),
                       .reread(path: "S/vol1"))
    }

    func testNoWorksHasNoAction() {
        XCTAssertNil(SeriesHeader.primary(works: [], leaves: [], entry: { _ in nil }))
    }
}
