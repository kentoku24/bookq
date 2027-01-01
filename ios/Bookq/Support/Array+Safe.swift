import Foundation

extension Array {
    /// Bounds-checked element access. Spread and page tables shrink and
    /// regroup at runtime (mode toggles, rotation, reloads), so callers
    /// that index them with a possibly stale position read `nil` instead
    /// of trapping.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
