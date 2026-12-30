import XCTest
@testable import BookqCore

/// What goes with a folder that is hidden, and comes back with it.
final class VisibilityImpactTests: XCTestCase {
    private func work(_ title: String, in roots: [String], books: [String] = []) -> WorksListing.Work {
        .init(id: title, title: title, roots: roots,
              books: books.map { .init(path: $0, label: "1", pages: 1) })
    }

    private var four: [WorksListing.Work] {
        [work("a", in: ["F"]), work("b", in: ["F"]), work("c", in: ["F", "G"]), work("d", in: ["G"])]
    }

    func testHidingSplitsWorksIntoGoneAndThinned() {
        let impact = VisibilityImpact.hiding("F", named: "F", among: four)
        XCTAssertEqual(impact.gone.map(\.title), ["a", "b"])
        XCTAssertEqual(impact.thinned.map(\.title), ["c"])
    }

    func testTheFolderItselfIsNotNamed() {
        func gone(_ works: [WorksListing.Work], hiding folder: String = "F",
                  named name: String = "F") -> [String] {
            VisibilityImpact.hiding(folder, named: name, among: works).gone.map(\.title)
        }
        func back(_ works: [WorksListing.Work], showing folder: String = "F",
                  named name: String = "F") -> [String] {
            VisibilityImpact.showing(folder, named: name, among: works).map(\.title)
        }
        let others = [work("a", in: ["F"]), work("b", in: ["F"])]
        let itself = [work("F", in: ["F"], books: ["F/1"]),
                      work("as a volume", in: ["F"], books: ["F"]),
                      work("nowhere", in: [])]
        XCTAssertEqual(gone(itself + others), ["a", "b"])
        XCTAssertEqual(back(itself + others), ["a", "b"])
        XCTAssertTrue(VisibilityImpact.hiding("F", named: "F", among: itself).thinned.isEmpty)

        let folder = "[作者] 作品"
        let only = [work("作品", in: [folder], books: [folder + "/1"])]
        XCTAssertEqual(gone(only, hiding: folder, named: folder), [])
        XCTAssertEqual(back(only, showing: folder, named: folder), [])
        let both = only + [work("番外編", in: [folder], books: [folder + "/番外編"])]
        XCTAssertEqual(gone(both, hiding: folder, named: folder), ["作品", "番外編"])
        XCTAssertEqual(back(both, showing: folder, named: folder), ["作品", "番外編"])
    }

    func testShowingBringsBackWhateverTouchesTheFolder() {
        XCTAssertEqual(VisibilityImpact.showing("F", named: "F", among: four).map(\.title),
                       ["a", "b", "c"])
    }

    /// The only work inside is the folder itself; one that lies in another
    /// folder as well is not.
    func testAWorkInTwoFoldersIsNamedBesideTheOnlyOneInside() {
        let works = [work("a", in: ["F"]), work("c", in: ["F", "G"])]
        XCTAssertEqual(VisibilityImpact.showing("F", named: "F", among: works).map(\.title), ["c"])
    }

    func testNamesStopAtThree() {
        func names(_ titles: String) -> String {
            VisibilityImpact.names(titles.map { work(String($0), in: ["F"]) })
        }
        XCTAssertEqual(names("ABC"), "「A」「B」「C」")
        XCTAssertEqual(names("ABCDE"), "「A」「B」「C」ほか 2 作品")
    }

    /// Hiding covers a folder's other spellings too.
    func testFoldersAreComparedAsHidingDoes() {
        let nfc = "\u{304C}", nfd = "\u{304B}\u{3099}"
        let works = [work("a", in: [nfd]), work("b", in: [nfc]), work("c", in: ["Hide_Me"])]
        XCTAssertEqual(VisibilityImpact.hiding(nfc, named: nfc, among: works).gone.map(\.title), ["a", "b"])
        XCTAssertEqual(VisibilityImpact.hiding("hide_me", named: "x", among: works + [work("d", in: ["HIDE_ME"])])
            .gone.map(\.title), ["c", "d"])
    }
}
