import BookqCore
import Combine

/// A manifest the pair took up, and which of the session's loads it is.
struct PairLoad {
    var session: String?
    var epoch: Int
    var book: PairManifest

    /// The reader opened a book, maybe the same one again. A reconnection
    /// brings the last load once more, and the server loads a book anew to
    /// shift its pairing.
    func isOpening(after last: PairLoad?) -> Bool {
        guard let last, last.session == session else { return true }
        return epoch != last.epoch
            && !(epoch == last.epoch + 1 && book.isShift(of: last.book))
    }
}

extension PairStore {
    /// Every book the pair opens from now on.
    var openings: AnyPublisher<PairManifest, Never> {
        loads
            .scan((last: PairLoad?.none, now: PairLoad?.none)) { ($0.now, $1) }
            .compactMap { last, now in
                now.flatMap { $0.isOpening(after: last) ? $0.book : nil }
            }
            .eraseToAnyPublisher()
    }
}
