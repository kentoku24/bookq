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

    /// Everything finished: read again from the first.
    func testAllFinishedRereadsFromTheFirst() {
        XCTAssertEqual(primary(Dictionary(uniqueKeysWithValues: works.map { ($0, read(9, of: 10)) })),
                       .reread(path: "S/vol1"))
    }

    func testNoWorksHasNoAction() {
        XCTAssertNil(SeriesHeader.primary(works: [], leaves: [], entry: { _ in nil }))
    }
}
