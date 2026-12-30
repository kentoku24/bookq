import BookqCore
import SwiftUI
import UIKit

/// Canvas colour behind the pages. Raw values are persisted under
/// `bookq.reader.background`, so they must never change.
enum ReaderBackground: String, CaseIterable, Sendable {
    case black
    case gray
    case white

    /// Not pure-black "gray": dark enough that a white page margin still
    /// reads as the page edge, light enough to show where a black-bordered
    /// page ends.
    private static let grayWhite: CGFloat = 0.17

    func color(on tone: Tone) -> Color { Color(uiColor: uiColor(on: tone)) }

    /// White is the paper the pages are on: a white rim around a darker
    /// page would be the brightest thing in the room.
    func uiColor(on tone: Tone) -> UIColor {
        guard self == .white, tone != .white else { return uiColor }
        let paper = tone.paper
        return UIColor(red: CGFloat(paper.red) / 255, green: CGFloat(paper.green) / 255,
                       blue: CGFloat(paper.blue) / 255, alpha: 1)
    }

    /// Around untouched white pages.
    var uiColor: UIColor {
        switch self {
        case .black: return .black
        case .gray: return UIColor(white: Self.grayWhite, alpha: 1)
        case .white: return .white
        }
    }

    /// Picker label in the settings sheet.
    var label: String {
        switch self {
        case .black: return "黒"
        case .gray: return "グレー"
        case .white: return "白"
        }
    }

    /// Colour scheme the reader chrome renders in. Chrome surfaces are
    /// translucent, so they must match the canvas they float over: a dark
    /// panel on a white canvas reads as a hole punched in the page, and
    /// white glyphs on a light material lose contrast. Pages themselves
    /// vary wildly (white or black art), which the materials handle; the
    /// canvas is what decides the overall tone.
    func chromeColorScheme(on tone: Tone) -> ColorScheme {
        self == .white && tone.isLight ? .light : .dark
    }
}

/// Reader settings (spec 2026-12-15 §6.5), one UserDefaults key per value
/// under `bookq.reader.`. Each property writes itself through on change,
/// so the settings sheet, the app settings screen and the reader engine
/// all read the same live object — and `-uitestReset` can wipe every key
/// by prefix without knowing the list.
///
/// Changes that need a relayout or a redraw (direction, landscape
/// spread/peek, background, paper, shade) are made through
/// `ReaderSession`'s setters while a book is open; this type only stores
/// and persists.
@MainActor @Observable
final class ReaderPreferences {
    static let keyPrefix = "bookq.reader."
    static let shared = ReaderPreferences()

    /// Persisted property names. The UserDefaults key is
    /// `keyPrefix + rawValue` — e.g. `bookq.reader.direction`.
    enum Key: String, CaseIterable, Sendable {
        case direction
        case landscapeSpread
        case tapForwardLeft
        case pageTurnAnimation
        case paperPageTurn
        case landscapePeek
        case background
        case paper
        case shade
        case haptics
        case trimsMargins
    }

    static func defaultsKey(_ key: Key) -> String {
        keyPrefix + key.rawValue
    }

    /// Every key this type can write. `-uitestReset` matches by prefix;
    /// this list exists so tests can prove nothing escapes the prefix.
    static var allDefaultsKeys: [String] {
        Key.allCases.map(defaultsKey)
    }

    var direction: ReadingDirection = .rightToLeft {
        didSet { persist(direction.rawValue, .direction) }
    }
    /// Two pages side by side in landscape.
    var landscapeSpread = true {
        didSet { persist(landscapeSpread, .landscapeSpread) }
    }
    /// The left edge zone turns forward (manga). Follows `direction` via
    /// `applyDirection(_:)` but stays independently switchable.
    var tapForwardLeft = true {
        didSet { persist(tapForwardLeft, .tapForwardLeft) }
    }
    /// false → taps and keys land instantly instead of sliding.
    var pageTurnAnimation = true {
        didSet { persist(pageTurnAnimation, .pageTurnAnimation) }
    }
    /// Feature flag: pages turn as paper (`PageCurl`) instead of sliding.
    /// Off until it has proved itself on real devices; the default is all
    /// there is to change then. A launch argument overrides what is stored:
    /// `-bookq.reader.paperPageTurn '<true/>'`.
    var paperPageTurn = false {
        didSet { persist(paperPageTurn, .paperPageTurn) }
    }
    /// Landscape single-page mode shows the neighbouring pages in the
    /// side margins (#496).
    var landscapePeek = true {
        didSet { persist(landscapePeek, .landscapePeek) }
    }
    var background: ReaderBackground = .black {
        didSet { persist(background.rawValue, .background) }
    }
    /// Colour of the pages.
    var paper: ReaderPaper = .auto {
        didSet { persist(paper.rawValue, .paper) }
    }
    /// 「さらに暗く」, 0…1: the black over the whole app (`Shade`).
    var shade: Double = 0 {
        didSet { persist(shade, .shade) }
    }
    /// Chapter changes, book edges and scrubber steps tick.
    var haptics = true {
        didSet { persist(haptics, .haptics) }
    }
    /// The blank margin of a page is cut off, as far as is usual for its
    /// volume (`PageTrim`).
    var trimsMargins = true {
        didSet { persist(trimsMargins, .trimsMargins) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// True while `init` restores stored values. Under `@Observable` the
    /// restoring assignments run through the setters (and so `didSet`);
    /// they must not write back, or the first launch would persist every
    /// default and pin it against a later change of the default itself.
    @ObservationIgnored private var restoring = true

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.defaultsKey(.direction)),
           let value = ReadingDirection(rawValue: raw) {
            direction = value
        }
        if let raw = defaults.string(forKey: Self.defaultsKey(.background)),
           let value = ReaderBackground(rawValue: raw) {
            background = value
        }
        if let raw = defaults.string(forKey: Self.defaultsKey(.paper)),
           let value = ReaderPaper(rawValue: raw) {
            paper = value
        }
        if let v = defaults.object(forKey: Self.defaultsKey(.shade)) as? Double {
            shade = Shade.clamped(v)
        }
        if let v = storedBool(.landscapeSpread) { landscapeSpread = v }
        if let v = storedBool(.tapForwardLeft) { tapForwardLeft = v }
        if let v = storedBool(.pageTurnAnimation) { pageTurnAnimation = v }
        if let v = storedBool(.paperPageTurn) { paperPageTurn = v }
        if let v = storedBool(.landscapePeek) { landscapePeek = v }
        if let v = storedBool(.haptics) { haptics = v }
        if let v = storedBool(.trimsMargins) { trimsMargins = v }
        restoring = false
    }

    /// Switch reading direction and re-derive the tap mapping from it:
    /// manga (rtl) advances on a left tap, ltr on a right tap. The user
    /// can still flip `tapForwardLeft` afterwards; this is the one place
    /// that couples the two, so the session and the settings screen
    /// cannot disagree about it.
    func applyDirection(_ d: ReadingDirection) {
        direction = d
        tapForwardLeft = (d == .rightToLeft)
    }

    // MARK: - Persistence

    /// A stored Bool, or nil when the key was never written (or holds
    /// something else) — the property then keeps its declared default.
    private func storedBool(_ key: Key) -> Bool? {
        defaults.object(forKey: Self.defaultsKey(key)) as? Bool
    }

    private func persist(_ value: Bool, _ key: Key) {
        guard !restoring else { return }
        defaults.set(value, forKey: Self.defaultsKey(key))
    }

    private func persist(_ value: Double, _ key: Key) {
        guard !restoring else { return }
        defaults.set(value, forKey: Self.defaultsKey(key))
    }

    private func persist(_ value: String, _ key: Key) {
        guard !restoring else { return }
        defaults.set(value, forKey: Self.defaultsKey(key))
    }
}
