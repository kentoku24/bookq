import BookqCore
import Observation
import os
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// ReaderPreferences (spec 2026-12-15 §6.5): defaults, write-through
/// persistence under `bookq.reader.*`, and the direction → tap coupling.
/// Every test runs against its own UserDefaults suite, removed afterwards,
/// so nothing leaks into `.standard` or between tests.
@MainActor
final class ReaderPreferencesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "ReaderPreferencesTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    private var storedKeys: Set<String> {
        Set((defaults.persistentDomain(forName: suiteName) ?? [:]).keys)
    }

    /// Flips every setting away from its default.
    private func changeEverything(_ p: ReaderPreferences) {
        p.direction = .leftToRight
        p.landscapeSpread = false
        p.tapForwardLeft = false
        p.pageTurnAnimation = false
        p.paperPageTurn = true
        p.landscapePeek = false
        p.background = .white
        p.paper = .night
        p.shade = 0.4
        p.haptics = false
        p.trimsMargins = false
    }

    // MARK: - Defaults

    func testDefaults() {
        let p = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(p.direction, .rightToLeft)
        XCTAssertTrue(p.landscapeSpread)
        XCTAssertTrue(p.tapForwardLeft)
        XCTAssertTrue(p.pageTurnAnimation)
        XCTAssertFalse(p.paperPageTurn, "a feature flag: off until it is switched on")
        XCTAssertTrue(p.landscapePeek)
        XCTAssertEqual(p.background, .black)
        XCTAssertEqual(p.paper, .auto)
        XCTAssertEqual(p.shade, 0)
        XCTAssertTrue(p.haptics)
    }

    /// Loading must not write the defaults back: a persisted default would
    /// pin the old value if the default ever changes.
    func testLoadingWritesNothing() {
        _ = ReaderPreferences(defaults: defaults)
        XCTAssertTrue(storedKeys.isEmpty, "unexpected keys: \(storedKeys)")
    }

    // MARK: - Persistence

    func testRoundTripThroughUserDefaults() {
        changeEverything(ReaderPreferences(defaults: defaults))

        let reloaded = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.direction, .leftToRight)
        XCTAssertFalse(reloaded.landscapeSpread)
        XCTAssertFalse(reloaded.tapForwardLeft)
        XCTAssertFalse(reloaded.pageTurnAnimation)
        XCTAssertTrue(reloaded.paperPageTurn)
        XCTAssertFalse(reloaded.landscapePeek)
        XCTAssertEqual(reloaded.background, .white)
        XCTAssertEqual(reloaded.paper, .night)
        XCTAssertEqual(reloaded.shade, 0.4)
        XCTAssertFalse(reloaded.haptics)
    }

    func testPaperAndShadePersist() {
        let fresh = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(fresh.paper, .auto)
        XCTAssertEqual(fresh.shade, 0)

        fresh.paper = .night
        fresh.shade = 0.4
        XCTAssertEqual(defaults.string(forKey: "bookq.reader.paper"), "night")
        let reloaded = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.paper, .night)
        XCTAssertEqual(reloaded.shade, 0.4)

        defaults.set("parchment", forKey: "bookq.reader.paper")
        defaults.set(3, forKey: "bookq.reader.shade")
        let mended = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(mended.paper, .auto)
        XCTAssertEqual(mended.shade, 1)
    }

    func testEveryBackgroundRoundTrips() {
        for bg in ReaderBackground.allCases {
            ReaderPreferences(defaults: defaults).background = bg
            XCTAssertEqual(ReaderPreferences(defaults: defaults).background, bg)
        }
    }

    /// The stored strings are the enums' raw values — the persisted format
    /// other code (and older builds) read, so they must not drift.
    func testStoredRepresentation() {
        let p = ReaderPreferences(defaults: defaults)
        p.direction = .leftToRight
        p.background = .gray
        p.haptics = false
        XCTAssertEqual(defaults.string(forKey: "bookq.reader.direction"), "ltr")
        XCTAssertEqual(defaults.string(forKey: "bookq.reader.background"), "gray")
        XCTAssertEqual(defaults.object(forKey: "bookq.reader.haptics") as? Bool, false)
    }

    /// Garbage under a key (a removed enum case, a wrong type) falls back
    /// to the default instead of trapping or adopting nonsense.
    func testUnreadableValuesFallBackToDefaults() {
        defaults.set("sideways", forKey: "bookq.reader.direction")
        defaults.set("purple", forKey: "bookq.reader.background")
        defaults.set("no", forKey: "bookq.reader.haptics")
        let p = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(p.direction, .rightToLeft)
        XCTAssertEqual(p.background, .black)
        XCTAssertTrue(p.haptics)
    }

    func testTrimsMarginsIsOnUntilTurnedOff() {
        XCTAssertTrue(ReaderPreferences(defaults: defaults).trimsMargins)

        ReaderPreferences(defaults: defaults).trimsMargins = false
        XCTAssertEqual(defaults.object(forKey: "bookq.reader.trimsMargins") as? Bool, false)
        XCTAssertFalse(ReaderPreferences(defaults: defaults).trimsMargins)

        defaults.set("no", forKey: "bookq.reader.trimsMargins")
        XCTAssertTrue(ReaderPreferences(defaults: defaults).trimsMargins)
    }

    // MARK: - Direction

    func testApplyDirectionCouplesTapSide() {
        let p = ReaderPreferences(defaults: defaults)
        p.applyDirection(.leftToRight)
        XCTAssertEqual(p.direction, .leftToRight)
        XCTAssertFalse(p.tapForwardLeft)

        p.applyDirection(.rightToLeft)
        XCTAssertEqual(p.direction, .rightToLeft)
        XCTAssertTrue(p.tapForwardLeft)
    }

    /// The tap side stays independently switchable after a direction
    /// change, and both values persist.
    func testTapSideOverrideSurvivesReload() {
        let p = ReaderPreferences(defaults: defaults)
        p.applyDirection(.leftToRight)
        p.tapForwardLeft = true

        let reloaded = ReaderPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.direction, .leftToRight)
        XCTAssertTrue(reloaded.tapForwardLeft)
    }

    // MARK: - Keys

    /// `-uitestReset` wipes reader settings by prefix, so every key this
    /// type can write must carry it.
    func testEveryKeyStartsWithPrefix() {
        XCTAssertEqual(ReaderPreferences.keyPrefix, "bookq.reader.")
        XCTAssertEqual(ReaderPreferences.defaultsKey(.direction), "bookq.reader.direction")
        XCTAssertEqual(ReaderPreferences.allDefaultsKeys.count, ReaderPreferences.Key.allCases.count)
        for key in ReaderPreferences.allDefaultsKeys {
            XCTAssertTrue(key.hasPrefix(ReaderPreferences.keyPrefix), key)
        }

        changeEverything(ReaderPreferences(defaults: defaults))
        XCTAssertEqual(storedKeys, Set(ReaderPreferences.allDefaultsKeys))
        for key in storedKeys {
            XCTAssertTrue(key.hasPrefix(ReaderPreferences.keyPrefix), key)
        }
    }

    // MARK: - Observation

    /// The chrome and the engine re-render from Observation; a change must
    /// notify readers of that property.
    func testChangesAreObservable() {
        let p = ReaderPreferences(defaults: defaults)
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = p.background
        } onChange: {
            fired.withLock { $0 = true }
        }
        p.background = .gray
        XCTAssertTrue(fired.withLock { $0 })
    }

    // MARK: - ReaderBackground

    func testBackgroundPresentation() {
        XCTAssertEqual(ReaderBackground.allCases.map(\.rawValue), ["black", "gray", "white"])
        XCTAssertEqual(ReaderBackground.allCases.map(\.label), ["黒", "グレー", "白"])
        XCTAssertEqual(ReaderBackground.white.chromeColorScheme(on: .white), .light)
        XCTAssertEqual(ReaderBackground.black.chromeColorScheme(on: .white), .dark)
        XCTAssertEqual(ReaderBackground.gray.chromeColorScheme(on: .white), .dark)

        var white: CGFloat = 0
        XCTAssertTrue(ReaderBackground.white.uiColor(on: .white).getWhite(&white, alpha: nil))
        XCTAssertEqual(white, 1, accuracy: 0.001)
        var black: CGFloat = 1
        XCTAssertTrue(ReaderBackground.black.uiColor(on: .white).getWhite(&black, alpha: nil))
        XCTAssertEqual(black, 0, accuracy: 0.001)
    }
}
