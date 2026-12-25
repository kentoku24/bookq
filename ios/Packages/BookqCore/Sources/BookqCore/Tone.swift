import Foundation

/// The reader's paper setting. Raw values are persisted under
/// `bookq.reader.paper`, so they must never change; the order is the order
/// on screen.
@frozen public enum ReaderPaper: String, CaseIterable, Sendable {
    /// Follows the brightness of the screen.
    case auto
    case white
    case cream
    case night

    public var label: String {
        switch self {
        case .auto: return "自動"
        case .white: return "白"
        case .cream: return "生成り"
        case .night: return "夜"
        }
    }
}

/// The colour of the paper a page is shown on. White paper is hard on the
/// eyes at night, so everything between black and white is laid between a
/// softer ink and a warmer paper.
public struct Tone: Hashable, Sendable {
    /// 8-bit sRGB.
    public struct Colour: Hashable, Sendable {
        public let red: UInt8
        public let green: UInt8
        public let blue: UInt8

        init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    /// Where every value (0…255) of a channel goes.
    public struct Tables: Sendable {
        public let red: [UInt8]
        public let green: [UInt8]
        public let blue: [UInt8]
    }

    public static let levels = 0...8
    /// The picture as it came.
    public static let white = Tone(level: 0)
    public static let cream = Tone(level: 2)
    public static let night = Tone(level: 7)

    /// 0 is untouched white, 8 the darkest.
    public let level: Int

    public init(level: Int) {
        self.level = min(max(level, Self.levels.lowerBound), Self.levels.upperBound)
    }

    /// - Parameter brightness: of the screen, 0…1. The screen follows the
    ///   room, and the automatic paper follows the screen.
    public init(_ paper: ReaderPaper, brightness: Double) {
        switch paper {
        case .white: self = .white
        case .cream: self = .cream
        case .night: self = .night
        case .auto:
            if brightness >= 0.55 {
                self.init(level: 1)
            } else if brightness <= 0.08 {
                self.init(level: 8)
            } else {
                self.init(level: 2 + Int(((0.55 - brightness) / 0.47 * 6).rounded(.down)))
            }
        }
    }

    private static let papers = [
        Colour(255, 255, 255), Colour(253, 250, 243), Colour(248, 240, 222),
        Colour(226, 213, 190), Colour(202, 186, 160), Colour(178, 160, 133),
        Colour(154, 136, 110), Colour(130, 113, 89), Colour(106, 91, 70),
    ]
    private static let inks = [
        Colour(0, 0, 0), Colour(6, 5, 4), Colour(16, 13, 10),
        Colour(15, 12, 9), Colour(14, 11, 8), Colour(12, 10, 7),
        Colour(10, 8, 6), Colour(9, 7, 5), Colour(8, 6, 4),
    ]

    /// What white becomes.
    public var paper: Colour { Self.papers[level] }
    /// What black becomes.
    public var ink: Colour { Self.inks[level] }

    /// Still bright enough that dark text is the one to read on it.
    public var isLight: Bool { level <= 4 }

    public var tables: Tables {
        func table(_ channel: KeyPath<Colour, UInt8>) -> [UInt8] {
            let paper = Double(self.paper[keyPath: channel]), ink = Double(self.ink[keyPath: channel])
            return (0...255).map { UInt8((ink + (paper - ink) * Double($0) / 255).rounded()) }
        }
        return Tables(red: table(\.red), green: table(\.green), blue: table(\.blue))
    }
}
