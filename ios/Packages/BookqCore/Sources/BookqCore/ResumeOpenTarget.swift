/// Which book the app opens by itself at launch: the one read last among
/// the books not read to the end. Whether to ask at all (signed in, hidden
/// list known, first boot) is the caller's decision.
public enum ResumeOpenTarget {
    /// One saved reading position.
    public struct Record: Sendable {
        public var path: String
        public var page: Int
        public var total: Int
        public var lastVisible: Int?
        /// When it was saved (ms).
        public var ts: Int

        public init(path: String, page: Int, total: Int, lastVisible: Int? = nil, ts: Int) {
            self.path = path
            self.page = page
            self.total = total
            self.lastVisible = lastVisible
            self.ts = ts
        }
    }

    /// The path to open, or nil for the shelf. A record whose book cannot
    /// be opened is passed over, not a reason to stop.
    public static func resolve(records: [Record], tree: [TreeNode],
                               isHidden: (String) -> Bool) -> String? {
        records
            .filter { record in
                record.total > 0
                    && !ReadingProgressMath.isFinished(page: record.page, total: record.total,
                                                       lastVisible: record.lastVisible)
            }
            // The same time is settled by the bytes of the path: records
            // come out of a dictionary, in no order.
            .sorted { a, b in
                a.ts != b.ts ? a.ts > b.ts : a.path.utf8.lexicographicallyPrecedes(b.path.utf8)
            }
            .first { opens($0.path, tree: tree, isHidden: isHidden) }?
            .path
    }

    /// The reader could show `path` from the tree alone. A folder without
    /// pages of its own can come back as only its siblings, so the book
    /// must be among the chapters. They are read in one strip: a hidden one
    /// rules the book out too.
    private static func opens(_ path: String, tree: [TreeNode],
                              isHidden: (String) -> Bool) -> Bool {
        // Looked up first: `chapters` walks the whole tree for a path that
        // is not in it, and this runs before the first screen.
        guard !isHidden(path), BrowseModel.node(at: path, in: tree) != nil else { return false }
        let chapters = ReaderWork.chapters(for: path, in: tree).list
        return chapters.contains { ServerPath.same($0.fullPath, path) }
            && chapters.allSatisfy { !$0.images.isEmpty && !isHidden($0.fullPath) }
    }
}
