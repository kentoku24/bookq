import BookqCore

/// Bookmarks belong to pages, but the reader puts and removes them by what is
/// on screen: one page, or two side by side.
extension ReaderSession {
    /// Pages of every bookmark the reader has, by `PageRef.path`. Most are of
    /// other works, hidden ones too: show only what is in `work`
    /// (`BookmarkFilter`).
    var bookmarkedPages: ServerPathSet {
        notes?.pages(with: .bookmark) ?? []
    }

    /// One of the pages on screen has a bookmark.
    var isSpreadBookmarked: Bool {
        pagesOnScreen.contains(where: isBookmarked)
    }

    /// Bookmarks the first page on screen, or removes every bookmark there.
    /// Leaves the reading position alone.
    func toggleBookmark() {
        let pages = pagesOnScreen
        let marked = pages.filter(isBookmarked)
        notes?.set(marked.isEmpty
            ? pages.prefix(1).map { (PageNote.bookmark.key(for: $0), .object([:])) }
            : marked.map { (PageNote.bookmark.key(for: $0), nil) })
    }

    private func isBookmarked(_ page: PageRef) -> Bool {
        notes?.value(.bookmark, of: page) != nil
    }

    private var pagesOnScreen: [PageRef] {
        // The end face covers them.
        guard loadState == .ready, !endReached, let work else { return [] }
        return (work.spreads[safe: currentSpread] ?? []).compactMap { work.images[safe: $0] }
    }
}
