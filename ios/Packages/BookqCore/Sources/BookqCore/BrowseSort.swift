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

    /// `folders` in order, as offsets into it.
    ///
    /// The latest of `times` (one per folder, or empty) comes first, and
    /// folders without one come last. Equal times go by `title`, which is
    /// asked once per folder for its node name, equal titles by the path's
    /// bytes. Folders whose title gives nil, because nobody knows yet how
    /// it is read, follow the others in the order they were given.
    public static func order<Title: Comparable>(
        of folders: [(path: String, node: TreeNode)], times: [Int?] = [],
        title: (String) -> Title?) -> [Int] {
        let titles = folders.map { title($0.node.name) }
        return folders.indices.sorted { a, b in
            if !times.isEmpty, times[a] != times[b] {
                guard let x = times[a] else { return false }
                guard let y = times[b] else { return true }
                return x > y
            }
            guard let x = titles[a] else { return titles[b] == nil && a < b }
            guard let y = titles[b] else { return true }
            return x == y ? folders[a].path.utf8.lexicographicallyPrecedes(folders[b].path.utf8)
                : x < y
        }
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
