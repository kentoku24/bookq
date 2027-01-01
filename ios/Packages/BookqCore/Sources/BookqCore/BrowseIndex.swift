import Foundation

/// Folder lookups over one browse tree, built in a single walk.
///
/// `BrowseModel.node(at:in:)` searches from the roots on every call, and
/// the browse grid, the shelves, the series header and search ask for a
/// node, a level or a leaf list for every tile they draw. `LibraryStore`
/// builds one index per tree (per offline display tree while offline) and
/// asks it instead; the answers are the ones `BrowseModel` gives for the
/// same roots (`BrowseIndexTests` compares the two).
///
/// Folders are keyed by composed path, compared by bytes
/// (`ServerPathMap`): NFC and NFD siblings are two entries. A flattened
/// name ("Series/vol1" as one node) is indexed under its composed path and
/// never split. Images are not indexed — a path the index does not know
/// falls back to `BrowseModel.node(at:in:)`, which finds image nodes too.
public struct BrowseIndex {
    /// The tree the index was built from.
    public let roots: [TreeNode]
    private let folderNodes: ServerPathMap<TreeNode>

    public init(roots: [TreeNode]) {
        self.roots = roots
        var index: ServerPathMap<TreeNode> = [:]
        // Same precedence as `BrowseModel.node(at:in:)`, which only matters
        // if two folders ever share a composed path (a flattened root
        // "a/b" beside a synthesized "a" → "b" while offline): a root whose
        // own name is the path wins, then the first folder of a depth-first
        // walk in tree order.
        for node in roots where node.isFolder && !index.contains(path: node.name) {
            index[node.name] = node
        }
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for node in nodes where node.isFolder {
                let full = BrowseModel.fullPath(parent, node.name)
                if !index.contains(path: full) { index[full] = node }
                walk(node.children ?? [], full)
            }
        }
        for root in roots where root.isFolder {
            walk(root.children ?? [], root.name)
        }
        folderNodes = index
    }

    /// `BrowseModel.node(at:in:)` for these roots.
    public func node(at path: String) -> TreeNode? {
        if path.isEmpty { return nil }
        if let hit = folderNodes[path] { return hit }
        return BrowseModel.node(at: path, in: roots)
    }

    /// `BrowseModel.folders(at:in:)` for these roots.
    public func folders(at path: String) -> [(path: String, node: TreeNode)] {
        BrowseModel.folders(at: path, in: roots, lookup: node(at:))
    }

    /// `BrowseModel.selfTiles(at:in:)` for these roots.
    public func selfTiles(at path: String) -> [(path: String, node: TreeNode)] {
        BrowseModel.selfTiles(at: path, in: roots, lookup: node(at:))
    }

    /// Every leaf folder under `path`, in tree order: `path` itself first
    /// when it holds images ("" when the roots hold loose images), then
    /// each image-only folder below it. A path the tree does not know has
    /// none.
    public func leafPaths(under path: String) -> [String] {
        var out: [String] = []
        let start: [TreeNode]
        if path.isEmpty {
            if roots.contains(where: \.isImage) { out.append("") }
            start = roots
        } else {
            guard let node = node(at: path) else { return [] }
            if BrowseModel.hasImages(node) { out.append(path) }
            start = node.children ?? []
        }
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for node in nodes where node.isFolder {
                let full = BrowseModel.fullPath(parent, node.name)
                if BrowseModel.hasOnlyImages(node) { out.append(full) }
                walk(node.children ?? [], full)
            }
        }
        walk(start, path)
        return out
    }
}
