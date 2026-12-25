import BookqCore
import Combine

/// The reader's hold on `BookFactsStore`: the chapter being read is open
/// there, and only that one. The store counts, so somebody else opening the
/// same chapter does no harm.
@MainActor
final class ChapterFacts {
    private let store: BookFactsStore
    private var leaf: String?
    private var changes: AnyCancellable?

    /// `onChange` gets the volume (`BookFacts.path`) whose facts are new.
    init(store: BookFactsStore, onChange: @escaping @MainActor (String) -> Void) {
        self.store = store
        changes = store.changes.sink { book in
            MainActor.assumeIsolated { onChange(book) }
        }
    }

    /// The reader is in the chapter `leaf`; nil: the reader is gone. False
    /// when it is the one followed already.
    @discardableResult
    func follow(_ leaf: String?) -> Bool {
        if let leaf, let old = self.leaf, ServerPath.same(leaf, old) { return false }
        // The new one first: chapters of one volume share its questions.
        if let leaf { store.open(leaf, onScreen: true) }
        if let old = self.leaf { store.close(old) }
        self.leaf = leaf
        if leaf == nil { changes = nil }
        return true
    }

    func facts(for leaf: String) -> LeafFacts? { store.facts(for: leaf) }
}
