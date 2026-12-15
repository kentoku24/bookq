import Foundation

/// Byte-exact dictionary key for server paths. `String` hashing/equality is
/// Unicode-canonical, but the library filesystem can contain both sides of a
/// canonically equivalent pair as distinct entries. Keep the original string
/// for output while hashing only its UTF-8 bytes.
struct BrowsePathKey: Hashable, Sendable {
    let path: String
    private let bytes: [UInt8]

    init(_ path: String) {
        self.path = path
        self.bytes = Array(path.utf8)
    }

    static func == (lhs: BrowsePathKey, rhs: BrowsePathKey) -> Bool {
        lhs.bytes == rhs.bytes
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(bytes)
    }
}

/// One-shot derived index for a browse tree.
///
/// The server tree is hierarchical, but hot browse rendering needs repeated
/// path lookup, direct-child enumeration, and descendant-leaf enumeration.
/// Re-walking the tree for every tile is quadratic on large libraries; this
/// index pays one traversal when the structural input changes and then serves
/// those queries from value snapshots.
///
/// `name` may contain "/" because the scanner flattens single-child chains.
/// Hierarchy is therefore derived only from `children`, never by splitting
/// names.
public struct BrowseIndex: Equatable {
    public let roots: [TreeNode]
    let nodesByPath: [BrowsePathKey: TreeNode]
    let childrenByPath: [BrowsePathKey: [TreeNode]]
    let leafPathsByPath: [BrowsePathKey: [String]]

    public init(roots: [TreeNode]) {
        self.roots = roots

        var nodes: [BrowsePathKey: TreeNode] = [:]
        var childrenMap: [BrowsePathKey: [TreeNode]] = [BrowsePathKey(""): roots]

        func indexNodes(_ level: [TreeNode], parent: String) {
            for node in level where node.isFolder {
                let path = BrowseModel.fullPath(parent, node.name)
                let key = BrowsePathKey(path)
                nodes[key] = node
                let children = node.children ?? []
                childrenMap[key] = children
                indexNodes(children, parent: path)
            }
        }
        indexNodes(roots, parent: "")

        // `descendantLeaves(path)` is the exact preorder produced by the
        // legacy recursive walk, excluding the queried mixed folder itself.
        // Self inclusion is added once per query path below.
        var descendantMemo: [BrowsePathKey: [String]] = [:]
        func descendantLeaves(_ path: String) -> [String] {
            let key = BrowsePathKey(path)
            if let memo = descendantMemo[key] { return memo }
            var out: [String] = []
            for child in childrenMap[key] ?? [] where child.isFolder {
                let childPath = BrowseModel.fullPath(path, child.name)
                if BrowseModel.hasOnlyImages(child) {
                    out.append(childPath)
                }
                out.append(contentsOf: descendantLeaves(childPath))
            }
            descendantMemo[key] = out
            return out
        }

        var leaves: [BrowsePathKey: [String]] = [:]
        var rootOut: [String] = roots.contains(where: { $0.isImage }) ? [""] : []
        rootOut.append(contentsOf: descendantLeaves(""))
        leaves[BrowsePathKey("")] = rootOut

        for (key, node) in nodes {
            var out: [String] = []
            if BrowseModel.hasImages(node) {
                out.append(key.path)
            }
            out.append(contentsOf: descendantLeaves(key.path))
            leaves[key] = out
        }

        nodesByPath = nodes
        childrenByPath = childrenMap
        leafPathsByPath = leaves
    }

    public func node(at path: String) -> TreeNode? {
        nodesByPath[BrowsePathKey(path)]
    }

    public func children(at path: String) -> [TreeNode] {
        childrenByPath[BrowsePathKey(path)] ?? []
    }

    public func folders(at path: String) -> [(path: String, node: TreeNode)] {
        children(at: path).filter(\.isFolder).map {
            (BrowseModel.fullPath(path, $0.name), $0)
        }
    }

    public func leafPaths(under path: String) -> [String] {
        leafPathsByPath[BrowsePathKey(path)] ?? []
    }
}
