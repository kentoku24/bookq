import XCTest
@testable import BookqCore

final class ShadeTests: XCTestCase {
    func testDarkness() {
        for (value, usual) in [(0, 0), (0.5, 0.35), (1, 0.7), (-1, 0), (2, 0.7)] as [(Double, Double)] {
            XCTAssertEqual(Shade.darkness(value, isAsleep: false), usual, accuracy: 1e-9, "\(value)")
            XCTAssertEqual(Shade.darkness(value, isAsleep: true), 0.86, accuracy: 1e-9, "\(value)")
        }
    }
}
