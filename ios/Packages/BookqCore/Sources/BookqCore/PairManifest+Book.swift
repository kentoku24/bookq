import Foundation

extension PairManifest {
    /// The folders its pages are in, each once.
    public var folders: [String] {
        var seen: ServerPathSet = []
        return spreadTable.map(\.chapterFolder).filter { seen.insert($0) }
    }

    /// The same pages as in `other`, paired up another way: the book on
    /// screen was shifted by a page, not opened.
    public func isShift(of other: PairManifest) -> Bool {
        let (mine, theirs) = (pages, other.pages)
        return spreadTable.map { $0.left == nil } != other.spreadTable.map { $0.left == nil }
            && mine.count == theirs.count
            && zip(mine, theirs).allSatisfy {
                ServerPath.same($0.folder, $1.folder) && ServerPath.same($0.name, $1.name)
            }
    }

    /// In reading order.
    private var pages: [PairPageRef] {
        spreadTable.flatMap { [$0.right, $0.left].compactMap { $0 } }
    }
}
