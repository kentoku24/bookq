import Foundation

/// What it means to the reader that a page did not load.
public enum PageFailure: Sendable, Equatable {
    /// The page itself is at fault: asking again gets the same answer.
    case unreadable
    /// The way to it is: the same page may load in a moment.
    case temporary

    /// How a load ended. `@frozen`: the app spells out every case.
    @frozen public enum Cause: Sendable, Equatable {
        /// The bytes are there and are no picture.
        case undecodable
        /// The server answered with this status instead of the page.
        case status(Int)
        case noAnswer
    }

    public init(_ cause: Cause) {
        switch cause {
        // 501 is this server's word for a page it has no means to draw (a
        // PDF without its renderer, a split RAR): waiting does not help.
        case .undecodable, .status(404), .status(410), .status(415), .status(501):
            self = .unreadable
        // 401 and 403 included: those are about the account, not the file.
        case .status, .noAnswer:
            self = .temporary
        }
    }

    /// The words in the page's place.
    public var text: String {
        switch self {
        case .unreadable: return "このページは開けません"
        case .temporary: return "このページは読み込めませんでした"
        }
    }
}

/// How often the pages that cannot be opened were asked for since their
/// book was opened: twice at most, by whoever asks (the page on screen, the
/// prefetch), then only when the reader says so.
///
/// It is not told the time, so waiting never earns a page another request.
public struct PageFailureLedger: Sendable {
    /// The first request, and one more in case the answer was a fluke.
    public static let limit = 2

    private struct Entry: Sendable {
        var asks: Int
        var last: PageFailure.Cause
        var lastAsk: UInt64
    }
    private var pages: ServerPathMap<Entry> = [:]

    public init() {}

    /// nil while `page` may be asked for, else the answer it gave last.
    public func refusal(for page: String) -> PageFailure.Cause? {
        guard let entry = pages[page], entry.asks >= Self.limit else { return nil }
        return entry.last
    }

    /// `page` could not be opened since its book was.
    public func hasFailed(_ page: String) -> Bool { pages[page] != nil }

    /// `ask` names the request that ended this way: two decodes of one
    /// download fail twice, but the server was asked once. Temporary
    /// failures are not counted. Whether this one was.
    @discardableResult
    public mutating func record(_ cause: PageFailure.Cause, for page: String,
                                ask: UInt64) -> Bool {
        let known = pages[page]
        guard PageFailure(cause) == .unreadable, known?.lastAsk != ask else { return false }
        pages[page] = Entry(asks: (known?.asks ?? 0) + 1, last: cause, lastAsk: ask)
        return true
    }

    public mutating func recordSuccess(for page: String) {
        pages.removeValue(forKey: page)
    }

    /// 再読み込み: one more request, also after the last one.
    public mutating func allowOneMore(for page: String) {
        guard var entry = pages[page] else { return }
        entry.asks = min(entry.asks, Self.limit - 1)
        pages[page] = entry
    }

    /// The book was opened again: every page whose name begins with
    /// `prefix` (compared by bytes) starts from nothing.
    public mutating func startOver(prefix: String) {
        for page in pages.keys where page.utf8.starts(with: prefix.utf8) {
            pages.removeValue(forKey: page)
        }
    }
}
