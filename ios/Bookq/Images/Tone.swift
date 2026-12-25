import UIKit

/// The colour of the paper. White paper on a black screen is hard on the eyes
/// at night, so the whole range from white to black is laid between a warmer
/// paper and a softer ink.
struct Tone: Hashable, Sendable {
    /// 0 is untouched white, 2 cream, 8 the darkest.
    let level: Int

    static let white = Tone(level: 0)
    static let cream = Tone(level: 2)
    static let night = Tone(level: 7)
    static let levels = 0...8

    private static let papers: [(Double, Double, Double)] = [
        (255, 255, 255), (253, 250, 243), (248, 240, 222), (226, 213, 190), (202, 186, 160),
        (178, 160, 133), (154, 136, 110), (130, 113, 89), (106, 91, 70),
    ]
    private static let inks: [(Double, Double, Double)] = [
        (0, 0, 0), (6, 5, 4), (16, 13, 10), (15, 12, 9), (14, 11, 8), (12, 10, 7), (10, 8, 6), (9, 7, 5), (8, 6, 4),
    ]

    var paper: UIColor {
        let p = Self.papers[level]
        return UIColor(red: p.0 / 255, green: p.1 / 255, blue: p.2 / 255, alpha: 1)
    }

    /// Text on the paper.
    var ink: UIColor { UIColor(white: 0, alpha: 0.45) }

    /// Blue, green and red tables for the renderer.
    var tables: (b: [UInt8], g: [UInt8], r: [UInt8])? {
        guard level > 0 else { return nil }
        let p = Self.papers[level], i = Self.inks[level]
        func table(_ paper: Double, _ ink: Double) -> [UInt8] {
            (0..<256).map { UInt8((ink + (paper - ink) * Double($0) / 255).rounded()) }
        }
        return (table(p.2, i.2), table(p.1, i.1), table(p.0, i.0))
    }

    @MainActor
    static func now(_ paper: Preferences.Paper, brightness: CGFloat) -> Tone {
        switch paper {
        case .white: return .white
        case .cream: return .cream
        case .night: return .night
        case .auto:
            // The screen follows the room; the paper follows the screen.
            if brightness >= 0.55 { return Tone(level: 1) }
            if brightness <= 0.08 { return Tone(level: 8) }
            return Tone(level: 2 + Int(((0.55 - brightness) / 0.47 * 6).rounded(.down)))
        }
    }
}
