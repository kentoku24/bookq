import Foundation

/// Volumes whose file cannot be opened.
public enum BrokenVolumes {
    /// What the shelf, the lists and a refused open say about one.
    public static let notice = "ファイルが壊れていて開けません"

    /// The archives and PDFs the tree lists without a single page, in tree
    /// order. The tree looks the same for a damaged file, one that holds no
    /// pictures and one that cannot be read just now, so these are only the
    /// ones worth asking the server about.
    public static func candidates(in roots: [TreeNode]) -> [String] {
        var out: [String] = []
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for node in nodes where node.isFolder {
                let path = BrowseModel.fullPath(parent, node.name)
                if isCandidate(node) { out.append(path) }
                walk(node.children ?? [], path)
            }
        }
        walk(roots, "")
        return out
    }

    /// `node` is an archive or a PDF the tree lists without a single page.
    public static func isCandidate(_ node: TreeNode) -> Bool {
        (node.children ?? []).isEmpty && (node.archive == true || node.pdf == true)
    }

    /// Gives the candidate at `path` its pages back, by their names: from
    /// here on it is a volume like any other.
    public static func fill(_ path: String, with names: [String], in nodes: inout [TreeNode],
                            under parent: String = "") {
        for i in nodes.indices where nodes[i].isFolder {
            let folder = BrowseModel.fullPath(parent, nodes[i].name)
            if ServerPath.same(folder, path), isCandidate(nodes[i]) {
                nodes[i].children = names.map { TreeNode(name: $0, type: "image") }
                nodes[i].thumb = names.first
            } else if ServerPath.isDescendant(path, of: folder), nodes[i].children != nil {
                fill(path, with: names, in: &nodes[i].children!, under: folder)
            }
        }
    }
}
