/// One rule for "how far has this book been read", shared by every place
/// that shows it (continue shelf, series header, tiles, downloads).
///
/// A saved position is a chapter-local page index plus the chapter's page
/// count. In spread mode the reader saves a spread's *first* page — the
/// page to resume on — so the final two-page spread is stored one page
/// short of the end. The reader therefore also records `lastVisible`, the
/// last page of the spread on screen, and every judgement below uses it
/// when present. Positions that came from elsewhere (the server's single
/// slot, older app versions) have no `lastVisible` and fall back to the
/// saved page itself: strict, so a book is never called finished while a
/// page is left.
public enum ReadingProgressMath {
    /// Furthest page seen, clamped into `0..<total`.
    public static func furthestPage(page: Int, total: Int, lastVisible: Int?) -> Int {
        let seen = max(page, lastVisible ?? page)
        return min(max(seen, 0), max(total - 1, 0))
    }

    /// The last page has been on screen.
    public static func isFinished(page: Int, total: Int, lastVisible: Int?) -> Bool {
        guard total > 0 else { return false }
        return max(page, lastVisible ?? page) + 1 >= total
    }

    /// Fraction read, 0...1 — the progress bars.
    public static func fraction(page: Int, total: Int, lastVisible: Int?) -> Double {
        guard total > 0 else { return 0 }
        let seen = furthestPage(page: page, total: total, lastVisible: lastVisible) + 1
        return min(Double(seen) / Double(total), 1)
    }

    /// How far ahead of its own clock the server takes a record (ms). One
    /// further ahead is refused.
    public static let clockTolerance = 300_000

    /// The time a new record gets at `now`, when the folder's last one
    /// bears `previous`. The newest time wins on every device, so a clock
    /// that was set back must not make the page just read the older one. A
    /// `previous` too far ahead is no time to go on from: the server would
    /// refuse what follows it, too.
    public static func nextTimestamp(after previous: Int?, now: Int) -> Int {
        guard let previous, previous >= now, previous - now < clockTolerance else { return now }
        return previous + 1
    }
}
