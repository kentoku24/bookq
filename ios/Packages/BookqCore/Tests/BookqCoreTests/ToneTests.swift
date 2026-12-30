import XCTest
@testable import BookqCore

final class ToneTests: XCTestCase {
    func testLevelFollowsThePaperAndTheBrightness() {
        let automatic: [(brightness: Double, level: Int)] = [
            (1.0, 1), (0.55, 1), (0.54, 2), (0.47, 3), (0.39, 4), (0.31, 5),
            (0.23, 6), (0.15, 7), (0.09, 7), (0.08, 8), (0, 8),
        ]
        for (brightness, level) in automatic {
            XCTAssertEqual(Tone(.auto, brightness: brightness).level, level, "at \(brightness)")
        }
        for brightness in [0.0, 1.0] {
            XCTAssertEqual(Tone(.white, brightness: brightness).level, 0)
            XCTAssertEqual(Tone(.cream, brightness: brightness).level, 2)
            XCTAssertEqual(Tone(.night, brightness: brightness).level, 7)
        }
    }

    func testEveryValueLiesBetweenInkAndPaper() {
        let papers: [[UInt8]] = [
            [255, 255, 255], [253, 250, 243], [248, 240, 222], [226, 213, 190], [202, 186, 160],
            [178, 160, 133], [154, 136, 110], [130, 113, 89], [106, 91, 70],
        ]
        let inks: [[UInt8]] = [
            [0, 0, 0], [6, 5, 4], [16, 13, 10], [15, 12, 9], [14, 11, 8],
            [12, 10, 7], [10, 8, 6], [9, 7, 5], [8, 6, 4],
        ]
        XCTAssertEqual(Array(Tone.levels), Array(papers.indices))
        for level in Tone.levels {
            let tone = Tone(level: level)
            let tables = tone.tables
            func pixel(_ value: Int) -> [UInt8] {
                [tables.red[value], tables.green[value], tables.blue[value]]
            }
            XCTAssertEqual(pixel(255), papers[level], "paper of \(level)")
            XCTAssertEqual(pixel(0), inks[level], "ink of \(level)")
            XCTAssertEqual([tone.paper.red, tone.paper.green, tone.paper.blue], papers[level])
            XCTAssertEqual([tone.ink.red, tone.ink.green, tone.ink.blue], inks[level])
            for table in [tables.red, tables.green, tables.blue] {
                XCTAssertEqual(table.count, 256)
                XCTAssertEqual(table, table.sorted(), "level \(level) swaps light and dark")
            }
        }
        let cream = Tone(level: 2).tables
        XCTAssertEqual([cream.red[128], cream.green[128], cream.blue[128]], [132, 127, 116])
        let white = Tone(level: 0).tables
        for table in [white.red, white.green, white.blue] {
            XCTAssertEqual(table, Array(0...255))
        }
    }
}
