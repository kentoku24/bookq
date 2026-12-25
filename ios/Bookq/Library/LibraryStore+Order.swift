import BookqCore
import Foundation

/// What a browse level shows, and in which order.
extension LibraryStore {
    /// The tiles of the level `path`: its folders in the order of `sort`,
    /// then the "read self" tiles. With a `query` only the folders whose
    /// name it finds, by the rules of the library search, or whose path
    /// contains it.
    ///
    /// Only what `levelFolders` lets through is put in order, so neither
    /// the readings nor the times of hidden folders show in a level.
    func levelItems(path: String, query: String = "", sort: BrowseSort,
                    positions: ServerPathMap<ReadingProgressStore.Entry> = [:]) -> [BrowseGridItem] {
        let query = TitleIndex.Query(query)
        let titles = titles.index
        let folders = BrowseModel.filter(levelFolders(path: path), query: query.text) {
            titles.matches($0, query)
        }
        let selfTiles = query.isEmpty ? selfTiles(path: path) : []
        return ordered(folders, of: path, by: sort, positions: positions).map {
            BrowseGridItem(kind: .folder, path: $0.path, node: $0.node, meta: $0.node.metadata)
        } + selfTiles.map {
            BrowseGridItem(kind: .selfTile, path: $0.path, node: $0.node)
        }
    }

    private func ordered(_ folders: [(path: String, node: TreeNode)], of path: String,
                         by sort: BrowseSort,
                         positions: ServerPathMap<ReadingProgressStore.Entry>)
        -> [(path: String, node: TreeNode)] {
        // Judged by the whole level: filtering a level or going offline
        // must not turn its volumes around.
        guard BrowseSort.applies(to: node(at: path)) else { return folders }
        let titles = titles.index
        switch sort {
        case .title:
            return BrowseSort.sorted(folders, titles: titles.compare)
        case .added:
            return BrowseSort.sorted(folders, time: arrivals?.lookup() ?? { _ in nil },
                                     titles: titles.compare)
        case .read:
            let read = BrowseSort.latest(positions.lazy.map { (path: $0.key, time: $0.value.ts) })
            return BrowseSort.sorted(folders, time: { read[$0] }, titles: titles.compare)
        }
    }
}
