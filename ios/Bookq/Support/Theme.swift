import SwiftUI

/// Shared visual constants. The app is dark-only (a reader is used in
/// bed and on trains — a white chrome flash between pages is the worst
/// failure), so colours are fixed values rather than semantic pairs.
enum Theme {
    /// Warm amber — reads as "paper lamp" against black, and stays
    /// distinguishable from the offline-status amber used by the web.
    static let accent = Color(red: 0.95, green: 0.68, blue: 0.33)
    /// App background behind browse screens (not pure black, so cover
    /// art with black borders still separates from the canvas).
    static let canvas = Color(red: 0.055, green: 0.055, blue: 0.065)
    /// Raised surfaces: cards, shelf backgrounds, list rows.
    static let surface = Color(red: 0.11, green: 0.11, blue: 0.125)
    static let surfaceRaised = Color(red: 0.16, green: 0.16, blue: 0.18)
    /// Placeholder fill for covers and page frames before the bitmap lands.
    static let placeholder = Color(white: 0.16)
    static let hairline = Color.white.opacity(0.08)
    static let secondaryText = Color.white.opacity(0.62)
    static let tertiaryText = Color.white.opacity(0.42)
    /// Progress track under covers and in the reader scrubber.
    static let track = Color.white.opacity(0.18)

    static let coverCorner: CGFloat = 10
    static let coverAspect: CGFloat = 2.0 / 3.0
}
