import BookqCore
import Foundation

/// Another book, asked for from the open reader: what another device reads
/// now, or the way back from it. `AppModel` holds it until the reader that
/// opens takes it.
struct ReaderHop: Equatable {
    /// The leaf to open.
    var path: String
    /// Page to open at (from 0); nil = the saved position.
    var page: Int?
    /// Where the opened book leads back to.
    var back: ReadingPlace?
}

/// The two ways off the page being read: on to where another device went
/// (`elsewhere`), and back to before the last such move (`back`). Both only
/// offer; `ReaderSession` moves.
@MainActor
@Observable
final class ReaderOffers {
    struct Offer: Equatable {
        var place: ReadingPlace
        var text: String
        /// Leads to another book, and names it.
        var isOtherWork = false
    }

    /// Turning on past an offer this often is an answer, too.
    nonisolated static let ignoredTurns = 9

    /// Stays unseen while it names another book and none may be named
    /// (`nameOthers`). Turning on ends it all the same.
    var elsewhere: Offer? {
        offered.flatMap { $0.isOtherWork && !namesOthers ? nil : $0 }
    }
    private(set) var back: Offer?
    private var offered: Offer?
    private var namesOthers = true
    /// News of another book that came while none may be named.
    @ObservationIgnored private(set) var withheld: [ProgressSync.Record] = []
    @ObservationIgnored private var turnsSinceOffered = 0
    @ObservationIgnored private var hasReadOn = false
    @ObservationIgnored private var hasFollowed = false

    /// The reader may move by itself: nobody has read on here yet, and it
    /// keeps to one way back.
    var mayFollow: Bool { !hasReadOn && !hasFollowed && back == nil }

    func offer(_ place: ReadingPlace, name: String, isOtherWork: Bool = false) {
        offered = Offer(place: place, text: "別の端末の続き: \(name) \(place.page + 1)ページへ",
                        isOtherWork: isOtherWork)
        turnsSinceOffered = 0
        withheld = []
    }

    /// Keeps `news` to be judged again. An offer that is out of sight by now
    /// is older than it, and does not come back in its place.
    func withhold(_ news: [ProgressSync.Record]) {
        withheld = news
        if offered?.isOtherWork == true { offered = nil }
    }

    /// Whether other books may be named by now.
    func nameOthers(_ may: Bool) {
        if namesOthers != may { namesOthers = may }
    }

    /// The reader went on from `place`, by itself or from the offer.
    func left(_ place: ReadingPlace, name: String) {
        hasFollowed = true
        offered = nil
        withheld = []
        setBack(place, name: name)
    }

    func setBack(_ place: ReadingPlace, name: String) {
        back = Offer(place: place, text: "\(name) \(place.page + 1)ページへ戻る")
    }

    func dropElsewhere() { offered = nil }
    func dropBack() { back = nil }
    func dropAll() {
        offered = nil
        back = nil
        withheld = []
    }

    /// The user goes on reading here: turned a page, or went further down (or
    /// up) a long one, which is no turn and ends no offer.
    func readOn() { hasReadOn = true }

    /// The user turned to another spread.
    func turned(forward: Bool) {
        readOn()
        // The open book is read later now than the one nobody has heard of.
        withheld = []
        // Reading on from here settles the new place.
        if forward, back != nil { back = nil }
        guard offered != nil else { return }
        turnsSinceOffered += 1
        if turnsSinceOffered >= Self.ignoredTurns { offered = nil }
    }

    func recheck(canOffer: (String) -> Bool) {
        if let offer = offered, !canOffer(offer.place.path) { offered = nil }
        if let offer = back, !canOffer(offer.place.path) { back = nil }
    }

    // MARK: - What a sync brought

    enum Verdict: Equatable {
        case nothing
        /// A page of the open work, at this global index.
        case thisWork(ReadingPlace, index: Int)
        case otherWork(ReadingPlace)
    }

    /// What `news` means for a reader that shows the pages `shown` of
    /// `work`. `entries` already has them. When both the open work and
    /// another one are among them, only the open work counts.
    static func verdict(on news: [ProgressSync.Record], in work: ReaderWork, shown: [Int],
                        entries: ServerPathMap<ReadingProgressStore.Entry>) -> Verdict {
        /// `rec` is later than every other record of `paths`.
        func isNewest(_ rec: ProgressSync.Record, among paths: [String]) -> Bool {
            paths.allSatisfy { path in
                guard let ts = entries[path]?.ts else { return true }
                return ServerPath.same(path, rec.folder) ? ts <= rec.ts : ts < rec.ts
            }
        }
        let here = news.filter { work.chapterIndex(ofLeaf: $0.folder) != nil }
        guard let rec = (here.isEmpty ? news : here).max(by: { $0.ts < $1.ts }) else { return .nothing }
        let place = ReadingPlace(path: rec.folder, page: rec.page)
        if here.isEmpty {
            return isNewest(rec, among: entries.keys) ? .otherWork(place) : .nothing
        }
        guard isNewest(rec, among: work.chapters.map(\.fullPath)),
              let index = work.index(of: place), !shown.contains(index) else { return .nothing }
        return .thisWork(place, index: index)
    }

    /// The saved positions are past the page at `index` of `work`: the one of
    /// its chapter is, or one of a later chapter that is no older than that.
    static func isReadPast(_ index: Int, in work: ReaderWork,
                           entries: ServerPathMap<ReadingProgressStore.Entry>) -> Bool {
        guard let savedAt = work.place(at: index).flatMap({ entries[$0.path]?.ts })
        else { return false }
        return work.chapters.contains { chapter in
            guard let entry = entries[chapter.fullPath], entry.ts >= savedAt,
                  let page = work.index(of: .init(path: chapter.fullPath, page: entry.page))
            else { return false }
            return page > index
        }
    }
}
