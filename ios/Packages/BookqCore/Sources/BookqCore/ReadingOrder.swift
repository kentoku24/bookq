/// What the solo reader reads on through from an opened volume, and what it
/// says on the way.
///
/// The volumes are the shelf's: the folders of pages, archives and PDFs
/// listed under the same node of the tree, however deep it lies, in the
/// shelf's order. `ReaderWork.chapters` joins folders only from a certain
/// depth on; that rule is shared with the web, Android and paired reading
/// and stays as it is.
public struct ReadingOrder {
    /// What the face after the last volume says, a line each.
    public struct Ending: Equatable, Sendable {
        public var title: String
        /// Why there is nothing more to read, when there is a reason.
        public var note: String?
        public var hint = "もう一度めくると棚に戻ります"

        public var lines: [String] { [title, note, hint].compactMap { $0 } }
    }

    /// The opened volume and those read before and after it.
    public private(set) var chapters: [ReaderChapter]
    private let path: String
    /// Names of the volumes that cannot be opened: at i those right before
    /// `chapters[i]`, and one entry more for those after the last.
    private var broken: [[String]]

    /// The order around the volume `path`, which is part of it whatever the
    /// two judgments say. A volume that is not to be seen leaves no trace,
    /// and one without pages that is not known to be broken is passed over
    /// in silence.
    public init(for path: String, in roots: [TreeNode],
                isBroken: (String) -> Bool = { _ in false },
                isVisible: (String) -> Bool = { _ in true }) {
        self.path = path
        let opened = BrowseModel.node(at: path, in: roots)
        chapters = [Self.chapter(path, opened, name: path)]
        broken = [[], []]
        // Pages beside folders are a book of their own, and so is whatever
        // the tree lists without pages.
        guard let opened, BrowseModel.hasOnlyImages(opened),
              let level = Self.level(of: path, in: roots) else { return }
        chapters = []
        broken = [[]]
        for (volume, node) in level {
            let isOpened = ServerPath.same(volume, path)
            guard isOpened || isVisible(volume) else { continue }
            if !isOpened, isBroken(volume) {
                broken[chapters.count].append(Self.name(node.name))
            } else if BrowseModel.hasOnlyImages(node) {
                chapters.append(Self.chapter(volume, node, name: node.name))
                broken.append([])
            }
        }
    }

    /// The volumes read after `volume`. None when it is not in the order.
    public func chapters(after volume: String) -> [ReaderChapter] {
        index(of: volume).map { Array(chapters[($0 + 1)...]) } ?? []
    }

    // MARK: - Words

    /// Names of the broken volumes between two of the order, whichever comes
    /// first. None when one of the two is not in it.
    public func skipped(between a: String, and b: String) -> [String] {
        guard let a = index(of: a), let b = index(of: b), a != b else { return [] }
        return broken[(min(a, b) + 1)...max(a, b)].flatMap { $0 }
    }

    /// Said on turning into the volume `name`, past those in `skipped`.
    public static func arrival(at name: String, past skipped: [String]) -> String {
        skipped.isEmpty ? name : "\(name)（\(list(skipped))は開けません）"
    }

    /// Said after `last`, the last volume there was to read.
    public func ending(after last: String) -> Ending {
        let lost = index(of: last).map { broken[$0 + 1] } ?? []
        if lost.isEmpty, chapters.count < 2 {
            // The pictures at the root of the library belong to no folder.
            return Ending(title: path.isEmpty ? "読み終えました" : "\(workName)を読み終えました")
        }
        return Ending(title: "\(Self.name(last))まで読みました",
                      note: lost.isEmpty ? "続きが届いたら、棚のこの作品に並びます"
                          : "\(Self.list(lost))は\(BrokenVolumes.notice)")
    }

    /// The folder that holds the opened volume; at the top of the library
    /// the volume itself.
    private var workName: String {
        ServerPath.components(ServerPath.parent(of: path), omittingEmpty: true).last ?? path
    }

    private static func list(_ names: [String]) -> String {
        names.count > 2 ? "\(names[0])ほか\(names.count - 1)冊" : names.joined(separator: "と")
    }

    // MARK: - Lookup

    private func index(of volume: String) -> Int? {
        chapters.firstIndex { ServerPath.same($0.fullPath, volume) }
    }

    /// As the volume's tile is titled.
    private static func name(_ name: String) -> String {
        BrowseModel.splitDisplayName(name).leaf
    }

    private static func chapter(_ path: String, _ node: TreeNode?, name: String) -> ReaderChapter {
        ReaderChapter(name: Self.name(name), fullPath: path,
                      images: (node?.children ?? []).filter(\.isImage)
                          .map { PageRef(name: $0.name, folder: path) })
    }

    /// The folders listed beside `path`, itself included; nil at the top of
    /// the library, where every node is a work of its own.
    private static func level(of path: String,
                              in roots: [TreeNode]) -> [(path: String, node: TreeNode)]? {
        func search(_ nodes: [TreeNode], _ parent: String) -> [(path: String, node: TreeNode)]? {
            for node in nodes where node.isFolder {
                let full = BrowseModel.fullPath(parent, node.name)
                guard ServerPath.isDescendant(path, of: full) else { continue }
                let folders = (node.children ?? []).filter(\.isFolder)
                    .map { (path: BrowseModel.fullPath(full, $0.name), node: $0) }
                if folders.contains(where: { ServerPath.same($0.path, path) }) { return folders }
                if let found = search(folders.map(\.node), full) { return found }
            }
            return nil
        }
        guard !roots.contains(where: { ServerPath.same($0.name, path) }) else { return nil }
        return search(roots, "")
    }
}
