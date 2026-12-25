import XCTest
@testable import Bookq

/// Names by their reading: what finds them, and how they are ordered.
final class TitleIndexTests: XCTestCase {
    private func found(_ typed: String, in names: Set<String>) -> [String] {
        let index = TitleIndex(names), query = TitleIndex.Query(typed)
        return names.filter { index.matches($0, query) }.sorted()
    }

    func testReadingFindsTheTitleHoweverItIsTyped() {
        let names: Set = ["潮風の町", "灯台"]
        for typed in ["潮風", "しおかぜ", "シオカゼ", "ｼｵｶｾﾞ", "shiokaze", "SHIOKAZE",
                      "ｓｈｉｏｋａｚｅ", "しおかぜ の まち"] {
            XCTAssertEqual(found(typed, in: names), ["潮風の町"], typed)
        }
        for typed in ["とうだい", "toudai"] {
            XCTAssertEqual(found(typed, in: names), ["灯台"], typed)
        }
    }

    func testVoicingSpacesAndMarksDoNotMatter() {
        XCTAssertEqual(found("しおかせ", in: ["潮風の町"]), ["潮風の町"])
        XCTAssertEqual(found("星空 上", in: ["星・空（上）"]), ["星・空（上）"])
        XCTAssertEqual(found("しおかた", in: ["潮風の町"]), [])
        for mark in "・ー-–—:：!！?？「」『』()（）、。\u{3099}\u{309A} \u{3000}".unicodeScalars {
            XCTAssertEqual(found("しお\(mark)かぜ", in: ["潮風の町"]), ["潮風の町"], "typed \(mark)")
            XCTAssertEqual(found("潮風", in: ["潮\(mark)風の町"]).count, 1, "\(mark) in the name")
        }
        // A long vowel within a reading.
        for typed in ["とうきょうりべんじゃーず", "とうきょうりべんじゃず", "東京リベンジャーズ", "toukyou ribenja-zu"] {
            XCTAssertEqual(found(typed, in: ["東京リベンジャーズ"]).count, 1, typed)
        }
    }

    func testEveryPlainMatchStays() {
        XCTAssertEqual(found("！？", in: ["なぜ！？"]), ["なぜ！？"])
        XCTAssertEqual(found("ERI", in: ["Series"]), ["Series"])
        XCTAssertEqual(found("1", in: ["vol1"]), ["vol1"])
        // Folded, nothing is left of it; that is not contained in everything.
        XCTAssertEqual(found("！？", in: ["Series"]), [])
        XCTAssertEqual(found("  ", in: ["Series"]), [])
        // One letter is no syllable.
        XCTAssertEqual(found("o", in: ["大阪", "Other"]), ["Other"])
        // Without a reading a name is still found as it is written.
        XCTAssertTrue(TitleIndex([]).matches("か\u{3099}っこう", .init("がっこう")))
        XCTAssertFalse(TitleIndex([]).matches("潮風の町", .init("しおかぜ")))
    }

    func testTitlesSortByReadingAndNumber() {
        let names = ["わに", "第10巻", "灯台", "かさ", "潮風の町", "第2巻", "あめ", "なつ", "さくら"]
        let index = TitleIndex(Set(names))
        XCTAssertEqual(names.sorted { index.compare($0, $1) == .orderedAscending },
                       ["あめ", "かさ", "さくら", "潮風の町", "第2巻", "第10巻", "灯台", "なつ", "わに"])

        // Latin titles stand where they are read, スーツ as すうつ, and か
        // comes before が.
        let mixed = ["Series", "か", "Other", "そら", "スズメ", "が", "うみ", "かい", "スーツ"]
        let other = TitleIndex(Set(mixed))
        XCTAssertEqual(mixed.sorted { other.compare($0, $1) == .orderedAscending },
                       ["うみ", "Other", "か", "が", "かい", "スーツ", "スズメ", "Series", "そら"])
        XCTAssertEqual(index.compare("さくら", "さくら"), .orderedSame)
        // A name that came in after the index was built still has a place.
        XCTAssertEqual(index.compare("きた", "かさ"), .orderedDescending)
        XCTAssertEqual(index.compare("きた", "さくら"), .orderedAscending)
    }
}
