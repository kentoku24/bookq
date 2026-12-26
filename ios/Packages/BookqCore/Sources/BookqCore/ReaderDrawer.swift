import Foundation

/// What a button of the reader's panel opens inside the panel itself. One
/// at a time: opening another closes the one before.
@frozen public enum ReaderDrawer: Sendable {
    /// 見開きの組み: the ways the pages on screen could pair up, as pictures.
    case pairs

    /// - Parameters:
    ///   - low: the screen is as low as `ReaderPanelLayout.isLow` says.
    ///   - canUndo: there are corrections to take back, which takes a row of
    ///     its own.
    public func height(low: Bool, canUndo: Bool = false) -> CGFloat {
        switch self {
        case .pairs: return Self.pairsHeight(low: low) + (canUndo ? ReaderPanelLayout.target : 0)
        }
    }

    /// The pictures alone.
    public static func pairsHeight(low: Bool) -> CGFloat { low ? 84 : 104 }
}
