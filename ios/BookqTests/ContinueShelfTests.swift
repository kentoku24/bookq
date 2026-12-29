import XCTest
@testable import Bookq

@MainActor
final class ContinueShelfTests: XCTestCase {
    /// The card of a volume whose file broke stays where it was and says why
    /// it does not open — also the card of a folder inside such an archive,
    /// which the tree no longer has.
    func testABrokenVolumeKeepsItsCardAndSaysWhy() async {
        let entry = ReadingProgressStore.Entry(page: 2, total: 10, ts: 1, title: nil,
                                               lastVisible: nil)
        XCTAssertEqual(ContinueShelf.detail(entry, isBroken: false), "p.3 / 10")
        XCTAssertEqual(ContinueShelf.detail(entry, isBroken: true), "ファイルが壊れていて開けません")

        let host = "shelf-\(UUID().uuidString).test"
        StubURLProtocol.reset()
        defer {
            StubURLProtocol.reset()
            LibraryStore.removeSnapshot(host: host)
        }
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        func shown() -> [String] {
            ContinueShelf.select(["S/v1.zip", "S/v2.zip", "S/v3.zip/ch1", "S/v3.zip/ch2", "S/gone"].map { ($0, entry) },
                                 include: { ContinueShelf.knows($0, in: library) },
                                 workKey: { library.workKey(for: $0) }).map(\.path)
        }
        let volumes = ["S/v1.zip", "S/v2.zip", "S/v3.zip"]
        StubLibrary.shelf(volumes, broken: ["S/v2.zip", "S/v3.zip"]).serve()
        await library.loadAndCheck()
        XCTAssertFalse(library.isBroken("S/v1.zip"))
        XCTAssertTrue(library.isBroken("S/v2.zip"))
        XCTAssertTrue(library.isBroken("S/v3.zip/ch1"))
        XCTAssertEqual(shown(), ["S/v1.zip", "S/v2.zip", "S/v3.zip/ch1", "S/v3.zip/ch2"])

        // Not even a folder that can be read from the device is in the tree.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shelf-\(UUID().uuidString)", isDirectory: true)
        library.offline = OfflineStore(apiProvider: { nil }, root: folder)
        library.offline?.testPut(.init(
            folder: "S/v3.zip/ch1", pageCount: 1, cachedCount: 1, bytes: 1, thumb: nil,
            names: ["p0.jpg"], addedAt: 1, lastReadAt: 1))
        XCTAssertFalse(library.isBroken("S/v3.zip/ch1"))
        XCTAssertTrue(library.isBroken("S/v3.zip/ch2"), "a copy of ch1 does not help it")
        XCTAssertTrue(library.isBroken("S/v3.zip"), "what else it held is not known")
        XCTAssertEqual(shown(), ["S/v1.zip", "S/v2.zip", "S/v3.zip/ch1", "S/v3.zip/ch2"])
    }
}
