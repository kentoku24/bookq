/// A page the way reading positions name it: the leaf folder (or archive)
/// it lies in, and its number there, counted from 0.
public struct ReadingPlace: Equatable, Sendable {
    public var path: String
    public var page: Int

    public init(path: String, page: Int) {
        self.path = path
        self.page = page
    }

    /// By bytes, like every server path.
    public static func == (lhs: ReadingPlace, rhs: ReadingPlace) -> Bool {
        ServerPath.same(lhs.path, rhs.path) && lhs.page == rhs.page
    }
}

extension ReaderWork {
    /// The chapter that is the leaf `path`; nil when the work has none.
    public func chapterIndex(ofLeaf path: String) -> Int? {
        chapters.firstIndex { ServerPath.same($0.fullPath, path) }
    }

    /// Global index of `place`; nil when it is not in this work, or its
    /// chapter has no page of that number.
    public func index(of place: ReadingPlace) -> Int? {
        guard let chapter = chapterIndex(ofLeaf: place.path),
              boundaries.indices.contains(chapter),
              chapters[chapter].images.indices.contains(place.page) else { return nil }
        return boundaries[chapter] + place.page
    }

    /// The place of the page at `globalIdx`.
    public func place(at globalIdx: Int) -> ReadingPlace? {
        let info = chapterInfo(at: globalIdx)
        guard chapters.indices.contains(info.chapterIdx) else { return nil }
        return ReadingPlace(path: chapters[info.chapterIdx].fullPath, page: info.localIdx)
    }
}
