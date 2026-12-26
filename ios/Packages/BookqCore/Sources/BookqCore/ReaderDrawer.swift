import Foundation

/// What a button of the reader's panel opens inside the panel itself. One
/// at a time: opening another closes the one before.
@frozen public enum ReaderDrawer: Sendable {
    /// 見開きの組み: the ways the pages on screen could pair up, as pictures.
    case pairs
    /// 明るさ: the paper, and how much darker than the screen goes by itself.
    case light

    /// - Parameters:
    ///   - low: the screen is as low as `ReaderPanelLayout.isLow` says. The
    ///     rows of 明るさ stand side by side there.
    ///   - canUndo: there are corrections of the pairs to take back, which
    ///     takes a row of its own.
    public func height(low: Bool, canUndo: Bool = false) -> CGFloat {
        switch self {
        case .pairs: return Self.pairsHeight(low: low) + (canUndo ? ReaderPanelLayout.target : 0)
        case .light: return low ? ReaderPanelLayout.target : 2 * ReaderPanelLayout.target
        }
    }

    /// The pictures alone.
    public static func pairsHeight(low: Bool) -> CGFloat { low ? 84 : 104 }
}
