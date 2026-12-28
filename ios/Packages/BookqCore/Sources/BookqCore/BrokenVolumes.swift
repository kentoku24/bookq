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
}
