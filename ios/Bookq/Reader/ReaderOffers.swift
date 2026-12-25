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
    }

    /// Turning on past an offer this often is an answer, too.
    nonisolated static let ignoredTurns = 9

    private(set) var elsewhere: Offer?
    private(set) var back: Offer?
    @ObservationIgnored private var turnsSinceOffered = 0
    @ObservationIgnored private var hasTurned = false
    @ObservationIgnored private var hasFollowed = false

    /// The reader may move by itself: nobody has turned a page yet, and it
    /// keeps to one way back.
    var mayFollow: Bool { !hasTurned && !hasFollowed && back == nil }

    func offer(_ place: ReadingPlace, name: String) {
        elsewhere = Offer(place: place, text: "別の端末の続き: \(name) \(place.page + 1)ページへ")
        turnsSinceOffered = 0
    }

    /// The reader went on from `place`, by itself or from the offer.
    func left(_ place: ReadingPlace, name: String) {
        hasFollowed = true
        elsewhere = nil
        setBack(place, name: name)
    }

    func setBack(_ place: ReadingPlace, name: String) {
        back = Offer(place: place, text: "\(name) \(place.page + 1)ページへ戻る")
    }

    func dropElsewhere() { elsewhere = nil }
    func dropBack() { back = nil }

    /// The user turned to another spread.
    func turned(forward: Bool) {
        hasTurned = true
        // Reading on from here settles the new place.
        if forward, back != nil { back = nil }
        guard elsewhere != nil else { return }
        turnsSinceOffered += 1
        if turnsSinceOffered >= Self.ignoredTurns { elsewhere = nil }
    }

    func recheck(canOffer: (String) -> Bool) {
        if let offer = elsewhere, !canOffer(offer.place.path) { elsewhere = nil }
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
}
