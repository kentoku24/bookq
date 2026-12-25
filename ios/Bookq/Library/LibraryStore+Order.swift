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
        let folders = BrowseModel.filter(
            ordered(levelFolders(path: path), of: path, by: sort, positions: positions),
            query: query.text) { titles.matches($0, query) }
        let selfTiles = query.isEmpty ? selfTiles(path: path) : []
        return folders.map {
            BrowseGridItem(kind: .folder, path: $0.path, node: $0.node, meta: $0.node.metadata,
                           isBroken: isBroken($0.path))
        } + selfTiles.map {
            BrowseGridItem(kind: .selfTile, path: $0.path, node: $0.node)
        }
    }

    private func ordered(_ folders: [(path: String, node: TreeNode)], of path: String,
                         by sort: BrowseSort,
                         positions: ServerPathMap<ReadingProgressStore.Entry>)
        -> [(path: String, node: TreeNode)] {
        // Judged by the whole level: going offline must not turn its
        // volumes around.
        guard BrowseSort.applies(to: node(at: path)) else { return folders }
        var times: [Int?] = []
        switch sort {
        case .title: break
        case .added:
            if let date = arrivals?.lookup() { times = folders.map { date($0.path) } }
        case .read:
            let read = orders.lastRead(positions)
            times = folders.map { read[$0.path] }
        }
        return orders.order(of: folders, at: path, times: times, titles: titles)
            .map { folders[$0] }
    }
}

/// The order each browse level was last put in. A level is drawn far more
/// often than its order changes (every poll, every saved page), and with
/// thousands of works putting it in order takes longer than a frame.
@MainActor
final class LevelOrders {
    private struct Level {
        /// What the order was made from.
        var paths: [String]
        var times: [Int?]
        var titles: Int
        var order: [Int]
    }
    private var levels: ServerPathMap<Level> = [:]
    private var read: (positions: ServerPathMap<ReadingProgressStore.Entry>,
                       latest: ServerPathMap<Int>)?
    /// How many times a level was put in order (tests).
    private(set) var count = 0

    /// `folders`, the level `path`, in order, as offsets into it.
    func order(of folders: [(path: String, node: TreeNode)], at path: String,
               times: [Int?], titles: TitleReadings) -> [Int] {
        if let level = levels[path], level.titles == titles.revision, level.times == times,
           level.paths.elementsEqual(folders, by: { ServerPath.same($0, $1.path) }) {
            return level.order
        }
        let index = titles.index
        let order = BrowseSort.order(of: folders, times: times) { index.place(of: $0) }
        count += 1
        levels[path] = Level(paths: folders.map(\.path), times: times, titles: titles.revision,
                             order: order)
        return order
    }

    /// For every folder, when something in it was last read.
    func lastRead(_ positions: ServerPathMap<ReadingProgressStore.Entry>) -> ServerPathMap<Int> {
        if let read, read.positions == positions { return read.latest }
        let latest = BrowseSort.latest(positions.lazy.map { (path: $0.key, time: $0.value.ts) })
        read = (positions, latest)
        return latest
    }
}
