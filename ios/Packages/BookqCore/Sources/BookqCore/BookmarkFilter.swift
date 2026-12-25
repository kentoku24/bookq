/// The open work reduced to its bookmarked pages, for the page overview.
public enum BookmarkFilter {
    /// The bookmarked pages of one chapter.
    public struct Group: Equatable, Sendable {
        /// Index into `ReaderWork.chapters`.
        public let chapter: Int
        /// Global page indices, in reading order.
        public internal(set) var pages: [Int]
    }

    /// In reading order, without the chapters that have none. `marked` holds
    /// every bookmarked page the device knows (`PageRef.path`); those of
    /// other works count for nothing here, not even as a number.
    public static func groups(in work: ReaderWork, marked: ServerPathSet) -> [Group] {
        var groups: [Group] = []
        for (index, page) in work.images.enumerated()
        where !page.isSpacer && marked.contains(page.path) {
            let chapter = work.chapterInfo(at: index).chapterIdx
            if groups.last?.chapter == chapter {
                groups[groups.count - 1].pages.append(index)
            } else {
                groups.append(Group(chapter: chapter, pages: [index]))
            }
        }
        return groups
    }
}
