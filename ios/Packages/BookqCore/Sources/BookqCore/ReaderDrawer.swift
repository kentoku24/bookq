import Foundation

/// What a button of the reader's panel opens inside the panel itself. One
/// at a time: opening another closes the one before.
@frozen public enum ReaderDrawer: Sendable {
    /// 明るさ: the paper, and how much darker than the screen goes by itself.
    case light

    /// - Parameter low: the screen is lower than `ReaderPanelLayout.isLow`
    ///   allows for two rows; they stand side by side there.
    public func height(low: Bool) -> CGFloat {
        switch self {
        case .light: return low ? ReaderPanelLayout.target : 2 * ReaderPanelLayout.target
        }
    }
}
