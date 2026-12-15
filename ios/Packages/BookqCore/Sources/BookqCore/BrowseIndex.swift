import Foundation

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
    public let nodesByPath: [String: TreeNode]
    public let childrenByPath: [String: [TreeNode]]
    public let leafPathsByPath: [String: [String]]

    public init(roots: [TreeNode]) {
        self.roots = roots

        var nodes: [String: TreeNode] = [:]
        var childrenMap: [String: [TreeNode]] = ["": roots]

        func indexNodes(_ level: [TreeNode], parent: String) {
            for node in level where node.isFolder {
                let path = BrowseModel.fullPath(parent, node.name)
                nodes[path] = node
                let children = node.children ?? []
                childrenMap[path] = children
                indexNodes(children, parent: path)
            }
        }
        indexNodes(roots, parent: "")

        // `descendantLeaves(path)` is the exact preorder produced by the
        // legacy recursive walk, excluding the queried mixed folder itself.
        // Self inclusion is added once per query path below.
        var descendantMemo: [String: [String]] = [:]
        func descendantLeaves(_ path: String) -> [String] {
            if let memo = descendantMemo[path] { return memo }
            var out: [String] = []
            for child in childrenMap[path] ?? [] where child.isFolder {
                let childPath = BrowseModel.fullPath(path, child.name)
                if BrowseModel.hasOnlyImages(child) {
                    out.append(childPath)
                }
                out.append(contentsOf: descendantLeaves(childPath))
            }
            descendantMemo[path] = out
            return out
        }

        var leaves: [String: [String]] = [:]
        var rootOut: [String] = roots.contains(where: { $0.isImage }) ? [""] : []
        rootOut.append(contentsOf: descendantLeaves(""))
        leaves[""] = rootOut

        for (path, node) in nodes {
            var out: [String] = []
            if BrowseModel.hasImages(node) {
                out.append(path)
            }
            out.append(contentsOf: descendantLeaves(path))
            leaves[path] = out
        }

        nodesByPath = nodes
        childrenByPath = childrenMap
        leafPathsByPath = leaves
    }

    public func node(at path: String) -> TreeNode? {
        nodesByPath[path]
    }

    public func children(at path: String) -> [TreeNode] {
        childrenByPath[path] ?? []
    }

    public func folders(at path: String) -> [(path: String, node: TreeNode)] {
        children(at: path).filter(\.isFolder).map {
            (BrowseModel.fullPath(path, $0.name), $0)
        }
    }

    public func leafPaths(under path: String) -> [String] {
        leafPathsByPath[path] ?? []
    }
}
