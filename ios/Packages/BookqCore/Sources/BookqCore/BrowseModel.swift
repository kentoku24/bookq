import Foundation

/// Pure browse/lookup rules mirroring `web/static/browse/render.js`.
/// All functions are free of UI state and unit-tested.
public enum BrowseModel {

    /// Composed absolute path for a node (`parent + "/" + name`, JS `_fullPath`).
    public static func fullPath(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : parent + "/" + name
    }

    /// Whether a folder passes the search's artist/tag chips, judged on
    /// its `subtree_facets` — web `nodeMatchesFilters`: within a key any
    /// chip may match (OR), across keys all must (AND), each a case-
    /// insensitive substring of a value. A folder with no facets passes
    /// only while no chip is set.
    public static func matchesFacets(_ facets: [String: [String]]?,
                                     artists: Set<String>, tags: Set<String>) -> Bool {
        guard !artists.isEmpty || !tags.isEmpty else { return true }
        guard let facets else { return false }
        func group(_ values: [String]?, _ chips: Set<String>) -> Bool {
            guard !chips.isEmpty else { return true }
            let values = (values ?? []).map { $0.lowercased() }
            return chips.contains { chip in values.contains { $0.contains(chip.lowercased()) } }
        }
        return group(facets["artists"], artists) && group(facets["tags"], tags)
    }

    /// `folderHasOnlyImages`: children exist and every child is type "image".
    public static func hasOnlyImages(_ node: TreeNode) -> Bool {
        guard let children = node.children, !children.isEmpty else { return false }
        return children.allSatisfy { $0.isImage }
    }

    /// `folderHasImages`: at least one direct image child.
    public static func hasImages(_ node: TreeNode) -> Bool {
        node.children?.contains(where: { $0.isImage }) ?? false
    }

    /// Mixed folder = drills to subfolders but also has its own images
    /// (those get a "read self" tile).
    public static func isMixed(_ node: TreeNode) -> Bool {
        hasImages(node) && !hasOnlyImages(node)
    }

    /// Look up a node by composed path — mirrors `_find_tree_node` semantics:
    /// walk the tree comparing composed `full + "/" + name` against target.
    /// Node names may contain "/" and are NEVER split. Compared by bytes
    /// (`ServerPath`): NFC and NFD siblings are two nodes.
    public static func node(at path: String, in roots: [TreeNode]) -> TreeNode? {
        if path.isEmpty { return nil }
        for node in roots where ServerPath.same(node.name, path) {
            return node
        }
        for node in roots {
            let full = node.name
            if ServerPath.isDescendant(path, of: full) {
                if let found = find(path, in: node.children ?? [], parent: full) {
                    return found
                }
            }
        }
        return nil
    }

    private static func find(_ path: String, in nodes: [TreeNode], parent: String) -> TreeNode? {
        for node in nodes {
            let full = parent + "/" + node.name
            if ServerPath.same(full, path) { return node }
            if ServerPath.isDescendant(path, of: full),
               let found = find(path, in: node.children ?? [], parent: full) {
                return found
            }
        }
        return nil
    }

    /// Folder children of a level (drill targets, in tree order).
    public static func folders(at path: String, in roots: [TreeNode]) -> [(path: String, node: TreeNode)] {
        folders(at: path, in: roots) { node(at: $0, in: roots) }
    }

    /// Tiles shown at a level: each mixed child gets a "read self" tile,
    /// plus at root one tile covering loose root images.
    public static func selfTiles(at path: String, in roots: [TreeNode]) -> [(path: String, node: TreeNode)] {
        selfTiles(at: path, in: roots) { node(at: $0, in: roots) }
    }

    /// The two level rules above with the path lookup supplied, so
    /// `BrowseIndex` answers them from its index under the same rules.
    static func folders(at path: String, in roots: [TreeNode],
                        lookup: (String) -> TreeNode?) -> [(path: String, node: TreeNode)] {
        let children = path.isEmpty ? roots : (lookup(path)?.children ?? [])
        return children.filter(\.isFolder).map { (fullPath(path, $0.name), $0) }
    }

    static func selfTiles(at path: String, in roots: [TreeNode],
                          lookup: (String) -> TreeNode?) -> [(path: String, node: TreeNode)] {
        if path.isEmpty {
            let hasLoose = roots.contains { $0.isImage }
            return hasLoose ? [("", TreeNode(name: "", type: "folder"))] : []
        }
        return folders(at: path, in: roots, lookup: lookup).filter { isMixed($0.node) }
    }

    /// Whether tapping this folder drills down vs opens the reader.
    public static func drillsDown(_ node: TreeNode) -> Bool {
        !hasOnlyImages(node)
    }

    // MARK: - Multi-thumb layout (`render.js multiThumbSpec`)

    public struct ThumbSpec: Equatable {
        public var rows: [Int]
        public var cols: Int

        public init(rows: [Int], cols: Int) {
            self.rows = rows
            self.cols = cols
        }
    }

    /// Row layout for a multi-thumb tile — same table the server sprite uses.
    public static func multiThumbSpec(_ count: Int) -> ThumbSpec? {
        let table: [Int: ThumbSpec] = [
            2: ThumbSpec(rows: [2], cols: 2),
            3: ThumbSpec(rows: [1, 2], cols: 2),
            4: ThumbSpec(rows: [2, 2], cols: 2),
            5: ThumbSpec(rows: [2, 3], cols: 6),
            6: ThumbSpec(rows: [2, 2, 2], cols: 2),
            7: ThumbSpec(rows: [2, 3, 2], cols: 6),
            8: ThumbSpec(rows: [3, 2, 3], cols: 6),
            9: ThumbSpec(rows: [3, 3, 3], cols: 3),
        ]
        return table[min(count, 9)]
    }

    /// Split "parent/leaf" display names (flattened folders show parent dimmed).
    public static func splitDisplayName(_ name: String) -> (leaf: String, parent: String?) {
        guard let idx = name.lastIndex(of: "/") else { return (name, nil) }
        return (String(name[name.index(after: idx)...]),
                String(name[..<idx]))
    }

    /// Filter a level's folder entries by lowercase substring (search-in-level).
    /// `named` finds names in further ways (by their reading).
    public static func filter(_ entries: [(path: String, node: TreeNode)], query: String,
                              named: (String) -> Bool = { _ in false }) -> [(path: String, node: TreeNode)] {
        let q = query.lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.node.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
                || named($0.node.name)
        }
    }

    // MARK: - Grid columns

    /// Column count for the browse grid's row-chunked layout — mirrors
    /// LazyVGrid `.adaptive(minimum:spacing:)`: the largest n where
    /// `n*minimum + (n-1)*spacing <= availableWidth`. Row layouts
    /// (list/card) are always single-column.
    public static func gridColumns(isTileLayout: Bool, minimum: CGFloat,
                            availableWidth: CGFloat,
                            spacing: CGFloat = 8) -> Int {
        guard isTileLayout, availableWidth > 0 else { return 1 }
        return max(1, Int((availableWidth + spacing) / (minimum + spacing)))
    }
}
