import Foundation

/// The order of a browse level's folders. The raw values are what the app
/// keeps as the reader's choice.
@frozen public enum BrowseSort: String, CaseIterable, Sendable {
    /// By how the title is read.
    case title
    /// What came into the library last comes first.
    case added
    /// What was read last comes first.
    case read

    /// Whether the folders in `level` are put in order at all; nil is the
    /// top of the library, where they always are. Volumes are listed in the
    /// order they are read, which only the server knows (第二話 is read
    /// before 第十話 but sorts after it), so any other level that lists one
    /// keeps the server's order.
    public static func applies(to level: TreeNode?) -> Bool {
        !(level?.children ?? []).contains(where: BrowseModel.hasOnlyImages)
    }

    /// For every folder, the latest of the times at the folder itself or
    /// anywhere below it.
    public static func latest<S: Sequence>(_ times: S) -> ServerPathMap<Int>
        where S.Element == (path: String, time: Int) {
        var latest: ServerPathMap<Int> = [:]
        for (path, time) in times {
            for folder in ServerPath.ancestors(of: path) + [path] {
                latest[folder] = max(latest[folder] ?? time, time)
            }
        }
        return latest
    }

    /// Latest `time` first; folders without one come last. Equal times go
    /// by title (`titles` compares two node names), equal titles by the
    /// path's bytes, so that the order never depends on the one before.
    public static func sorted(_ folders: [(path: String, node: TreeNode)],
                              time: (String) -> Int? = { _ in nil },
                              titles: (String, String) -> ComparisonResult)
        -> [(path: String, node: TreeNode)] {
        folders.map { (folder: $0, time: time($0.path)) }.sorted { a, b in
            if a.time != b.time {
                guard let x = a.time else { return false }
                guard let y = b.time else { return true }
                return x > y
            }
            switch titles(a.folder.node.name, b.folder.node.name) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame:
                return a.folder.path.utf8.lexicographicallyPrecedes(b.folder.path.utf8)
            }
        }.map(\.folder)
    }
}

extension WorksListing {
    /// For every folder, when the newest book in it came into the library.
    /// A volume counts where its file or folder is and where its chapters
    /// are.
    public var arrivals: ServerPathMap<Int> {
        BrowseSort.latest(works.lazy.flatMap(\.books).flatMap { book in
            book.added.map { added in
                ([book.path] + book.parts.map(\.path)).map { (path: $0, time: added) }
            } ?? []
        })
    }
}
