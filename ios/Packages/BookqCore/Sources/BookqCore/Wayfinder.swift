import Foundation

/// A page of a volume.
public struct Spot: Hashable, Sendable, Codable {
    public var book: LibraryPath
    public var page: Int

    public init(book: LibraryPath, page: Int) {
        self.book = book
        self.page = page
    }
}

/// Where the reader is, and where they would want to continue.
///
/// Those are the same until they jump somewhere to look something up. From
/// then on the old place is kept and offered as the way back; reading on for
/// a few pages makes the new place the real one.
public struct Wayfinder: Hashable, Sendable {
    /// Page turns after a jump that say "I am reading here now".
    public static let settling = 3

    public private(set) var here: Spot
    /// The way back, while the reader is only looking around.
    public private(set) var back: Spot?
    /// The reader has turned a page since this was opened.
    public private(set) var moved = false
    private var steady = 0

    public init(at spot: Spot) { here = spot }

    /// The place to continue at.
    public var kept: Spot { back ?? here }

    /// One turn to `spot`. True when the place to continue has moved.
    public mutating func turn(to spot: Spot, forward: Bool) -> Bool {
        here = spot
        moved = true
        guard let b = back else { return true }
        steady = forward ? steady + 1 : 0
        guard spot == b || steady >= Self.settling else { return false }
        back = nil
        return true
    }

    /// `sure`: they mean to read on there, and only want a way back in case
    /// it was a mistake. The first turn settles it.
    public mutating func jump(to spot: Spot, sure: Bool = false) {
        guard spot != here else { return }
        if spot == back {
            back = nil
        } else if back == nil {
            back = here
        }
        here = spot
        steady = sure ? Self.settling - 1 : 0
    }

    /// The device was laid aside for a while; picking it up is a new start.
    public mutating func rest() { moved = false }

    public mutating func goBack() {
        guard let b = back else { return }
        here = b
        back = nil
        steady = 0
    }

    /// This is the place now, and there is no way back from it.
    public mutating func follow(_ spot: Spot) {
        here = spot
        back = nil
        steady = 0
    }

    /// The pages on screen were regrouped; the reader did not move.
    public mutating func regroup(to page: Int) { here.page = page }

    /// The pages of a volume have other numbers now.
    public mutating func recount(_ book: LibraryPath, _ new: (Int) -> Int) {
        if here.book == book { here.page = new(here.page) }
        if let b = back, b.book == book { back = Spot(book: book, page: new(b.page)) }
        if back == here { back = nil }
    }
}

/// The last page seen of one part of a volume, as kept on every device.
public struct Reading: Hashable, Sendable {
    public var part: LibraryPath
    public var page: Int
    public var total: Int
    /// Milliseconds; the newer record wins.
    public var ts: Int

    public init(part: LibraryPath, page: Int, total: Int, ts: Int) {
        self.part = part
        self.page = page
        self.total = total
        self.ts = ts
    }
}

/// How far a reader is in one work.
public struct Ongoing: Hashable, Sendable {
    public var work: Work
    /// The volume and page to continue at.
    public var spot: Spot
    public var bookIndex: Int
    /// When it was last read, or when the next volume arrived after that.
    public var at: Int
    /// `spot` is a volume that has not been opened: the one before is done.
    public var isFresh: Bool

    public var book: BookSummary { work.books[bookIndex] }
}

public struct Shelf: Sendable {
    /// Works with something left to read, the most recent first.
    public let reading: [Ongoing]
    public let works: [Work]
    private let last: [String: Int]
    private let done: Set<LibraryPath>
    private let records: [LibraryPath: Reading]

    /// `resting`: works put aside, by the time that was done.
    public init(works: [Work], readings: [LibraryPath: Reading], resting: [String: Int] = [:]) {
        var reading: [Ongoing] = []
        var last: [String: Int] = [:]
        var done: Set<LibraryPath> = []
        for work in works {
            for b in work.books where Self.isDone(b, readings) {
                done.insert(b.path)
                if let of = b.of { done.insert(of) }
            }
            guard let p = Self.resume(work, readings) else { continue }
            last[work.id] = p.read
            guard let next = p.next, (resting[work.id] ?? 0) < next.at else { continue }
            reading.append(next)
        }
        self.reading = reading.sorted { $0.at > $1.at }
        self.works = works
        self.last = last
        self.done = done
        records = readings
    }

    /// When the reader last had this work open, in milliseconds.
    public func lastRead(_ work: Work) -> Int? { last[work.id] }
    public func isDone(_ book: BookSummary) -> Bool { done.contains(book.path) }

    /// Where opening the work leads: on from the last page read, or its start.
    public func start(_ work: Work) -> Spot? {
        if let next = Self.resume(work, records)?.next { return next.spot }
        return work.firstBook.map { Spot(book: $0.path, page: 0) }
    }

    /// Where reading stands: on from the last page read. When nothing is left
    /// to read, that last page if `orLast`.
    public func progress(in work: Work, orLast: Bool) -> Spot? {
        guard let r = Self.resume(work, records) else { return nil }
        if let next = r.next { return next.spot }
        guard orLast, let b = work.books.max(by: {
            (Self.newest($0, records)?.ts ?? .min) < (Self.newest($1, records)?.ts ?? .min)
        }), let n = Self.newest(b, records) else { return nil }
        return Spot(book: b.path, page: n.page)
    }

    /// The page reached in one volume, if it has been opened.
    public func page(in book: BookSummary) -> Int? { Self.newest(book, records)?.page }

    private static func newest(_ b: BookSummary, _ readings: [LibraryPath: Reading])
        -> (page: Int, ts: Int)? {
        b.parts.compactMap { readings[$0.path] }.max { $0.ts < $1.ts }
            .flatMap { r in b.page(of: r.part, r.page).map { ($0, r.ts) } }
    }

    /// The newest record decides: the last chapter keeps its own while the
    /// volume is read again from the first.
    private static func isDone(_ b: BookSummary, _ readings: [LibraryPath: Reading]) -> Bool {
        newest(b, readings).map { isEnd($0.page, of: b) } ?? false
    }

    private static func isEnd(_ page: Int, of b: BookSummary) -> Bool { page >= b.pages - 1 }

    private static func resume(_ work: Work, _ readings: [LibraryPath: Reading])
        -> (read: Int, next: Ongoing?)? {
        let found = work.books.enumerated().compactMap { i, b in
            newest(b, readings).map { (index: i, page: $0.page, ts: $0.ts) }
        }.sorted { $0.ts > $1.ts }
        guard let read = found.first?.ts else { return nil }
        for f in found {
            let book = work.books[f.index]
            guard isEnd(f.page, of: book) else {
                return (read, Ongoing(work: work, spot: Spot(book: book.path, page: f.page),
                                      bookIndex: f.index, at: read, isFresh: false))
            }
            // A file with a place of its own nowhere, read to its end, does not
            // say what comes next. What was read before it does.
            if !work.isPlaced(book.path) { continue }
            guard let next = work.book(after: book.path), let index = work.index(of: next.path) else { break }
            // It was begun before this one was read, perhaps not for the first
            // time, and goes on where it was left.
            if let n = newest(next, readings), !isEnd(n.page, of: next) {
                return (read, Ongoing(work: work, spot: Spot(book: next.path, page: n.page),
                                      bookIndex: index, at: read, isFresh: false))
            }
            return (read, Ongoing(work: work, spot: Spot(book: next.path, page: 0),
                                  bookIndex: index, at: max(read, next.added * 1000),
                                  isFresh: true))
        }
        return (read, nil)
    }
}
