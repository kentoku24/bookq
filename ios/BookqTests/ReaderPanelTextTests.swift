import SwiftUI
import XCTest
@testable import Bookq

/// `ReaderPanelLayoutTests` lays the panel out for titles of 44 and 72 pt.
/// Those numbers only mean something as long as no title is taller.
@MainActor
final class ReaderPanelTextTests: XCTestCase {
    func testTheTitleIsNoTallerThanTheLayoutWasCheckedFor() {
        let usual = ReaderPanelText(.large).titleHeight(hasChapter: true)
        XCTAssertLessThanOrEqual(usual, 44)
        // The largest size the panel follows (`ReaderChrome`).
        let largest = ReaderPanelText(.accessibility1).titleHeight(hasChapter: true)
        XCTAssertGreaterThan(largest, usual)
        XCTAssertLessThanOrEqual(largest, 72)
    }
}
