import BookqCore
import Combine
import Foundation

/// The chapters one reader has open in the app-wide stores: the server's
/// facts about their pages (`BookFactsStore`) and their previews
/// (`PreviewStore`).
///
/// A chapter stays open until the reader closes, however often it is left
/// and entered again: each volume is asked about once per reading.
@MainActor
final class ReaderVolumes {
    /// What is known about a chapter: once when it is opened with a kept
    /// copy, and again whenever its volume's facts were replaced after anybody
    /// here had asked for them, be it open or not. An answer given before must
    /// not stand beside the new ones for the rest of the volume.
    var onFacts: ((LeafFacts) -> Void)?
    /// More previews are ready.
    var onPreviews: (() -> Void)?

    private let facts: BookFactsStore?
    private let previews: PreviewStore?
    private let offline: OfflineStore?
    private var opened: ServerPathSet = []
    /// Those of them whose previews are open, too.
    private var previewed: ServerPathSet = []
    /// Chapters whose facts were asked for.
    private var asked: ServerPathSet = []
    /// The chapter being read.
    private var current: String?
    /// The chapters that were on screen, except those left since (`leave`).
    private var entered: ServerPathSet = []
    private var watches: [AnyCancellable] = []

    init(facts: BookFactsStore?, previews: PreviewStore?, offline: OfflineStore? = nil) {
        self.facts = facts
        self.previews = previews
        self.offline = offline
        watches = [
            facts?.changes.sink { [weak self] book in self?.factsChanged(book) },
            previews?.changes.sink { [weak self] in self?.onPreviews?() },
        ].compactMap { $0 }
    }

    func isOpen(_ leaf: String, withPreviews: Bool = true) -> Bool {
        (withPreviews ? previewed : opened).contains(leaf)
    }

    /// What the device knows about any chapter, open or not. Never asks the
    /// server.
    func facts(for leaf: String) -> LeafFacts? {
        asked.insert(leaf)
        return facts?.facts(for: leaf)
    }

    /// `leaf` is the chapter on screen now. False when it was already.
    @discardableResult
    func read(_ leaf: String) -> Bool {
        if let current {
            if ServerPath.same(current, leaf) { return false }
            facts?.setOnScreen(false, for: current)
        }
        current = leaf
        if entered.insert(leaf) { offline?.watcher?.readerEntered(leaf) }
        open(leaf, onScreen: true)
        return true
    }

    /// Of the chapters that were on screen, only those in `near` are still
    /// being read.
    func leave(except near: () -> [String]) {
        guard entered.count > 1 else { return }
        let near = ServerPathSet(near())
        let left = entered.filter { !near.contains($0) }
        guard !left.isEmpty else { return }
        for leaf in left { entered.remove(leaf) }
        offline?.watcher?.readerLeft(left)
    }

    /// `leaf` may be read soon: have what is known about it ready. Previews
    /// are pictures of its whole volume, so only for the one that comes next.
    func warm(_ leaf: String, withPreviews: Bool = true) {
        open(leaf, onScreen: false, withPreviews: withPreviews)
    }

    /// The reader closed: nothing is asked about these chapters any more.
    func close() {
        for leaf in previewed { previews?.close(leaf) }
        for leaf in opened { facts?.close(leaf) }
        previewed = []
        opened = []
        asked = []
        current = nil
        if !entered.isEmpty { offline?.watcher?.readerLeft(Array(entered)) }
        entered = []
    }

    private func open(_ leaf: String, onScreen: Bool, withPreviews: Bool = true) {
        let isNew = opened.insert(leaf)
        if isNew {
            facts?.open(leaf, onScreen: onScreen)
        } else if onScreen {
            facts?.setOnScreen(true, for: leaf)
        }
        if withPreviews, previewed.insert(leaf) { previews?.open(leaf) }
        if isNew, let known = facts(for: leaf) { onFacts?(known) }
    }

    private func factsChanged(_ book: String) {
        for leaf in asked {
            guard let path = facts?.bookPath(ofLeaf: leaf), ServerPath.same(path, book),
                  let known = facts?.facts(for: leaf) else { continue }
            onFacts?(known)
        }
    }
}
