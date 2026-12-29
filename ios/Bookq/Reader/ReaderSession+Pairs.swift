import BookqCore
import Foundation

/// Which pages face each other (`Spreads`): when the spreads are grouped
/// anew, and the reader's own corrections.
extension ReaderSession {
    // MARK: When to regroup

    /// Something was learned or set that `regroup` has not shown yet: the
    /// margins of pages, long strips, or how the pages pair up.
    var isLayoutWaiting: Bool {
        trims.isWaiting
            || work.map { $0.longStrips != strips.pages || $0.evidence != evidence } ?? false
    }

    /// A regrouping undoes a zoom, so it waited for the end of this one.
    /// Not from in here: the engine may be in the middle of a turn or a
    /// layout, and the page still has to shrink back on screen.
    func regroupAfterZoom() {
        guard isLayoutWaiting else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.zoomOutDuration)
            self?.regroup()
        }
    }

    /// A little longer than UIKit takes for it.
    nonisolated static let zoomOutDuration: Duration = .milliseconds(350)

    /// A turn ends a zoom, and must not pass over a page that nobody has seen
    /// because the groups were about to change: where the turn goes is
    /// decided only after the regrouping. True when that alone has brought up
    /// what comes next — a page that was not on screen, or a long strip at a
    /// width to read it at. That is as far as the turn goes then, and to the
    /// reader it was one, or the first step down that strip.
    func regroupBeforeTurn(_ intent: TapIntent) -> Bool {
        guard intent == .next || intent == .previous, isLayoutWaiting, let old = work,
              let seen = old.spreads[safe: currentSpread] else { return false }
        engine?.resetZoom(animated: false)
        regroup()
        guard let work, let now = work.spreads[safe: currentSpread],
              let last = now.last, let lastSeen = seen.last,
              let first = now.first, let firstSeen = seen.first else { return false }
        if intent == .next ? last > lastSeen : first < firstSeen {
            offers.turned(forward: intent == .next)
            return true
        }
        guard intent == .next, work.longStrips.contains(currentIdx),
              !old.longStrips.contains(currentIdx) else { return false }
        offers.readOn()
        return true
    }

    // MARK: Corrections

    /// The reader's corrections among the pages of `work`.
    func pins(in work: ReaderWork) -> [Int: PagePin] {
        guard let notes else { return [:] }
        let pinned = notes.pages(with: .pin)
        guard !pinned.isEmpty else { return [:] }
        var pins: [Int: PagePin] = [:]
        for (idx, page) in work.images.enumerated() where !page.isSpacer && pinned.contains(page.path) {
            guard case .string(let word) = notes.value(.pin, of: page) else { continue }
            pins[idx] = PagePin(rawValue: word)
        }
        return pins
    }

    /// Notes were changed here or on another device.
    func notesChanged(_ keys: [String]) {
        guard loadState == .ready, let work,
              keys.contains(where: { PageNote.pin.page(ofKey: $0) != nil }) else { return }
        evidence.pins = pins(in: work)
        regroup()
    }

    /// One way the pages on screen could pair up.
    struct PairChoice: Identifiable, Equatable {
        /// Global indices, in reading order.
        var pages: [Int]
        /// Their numbers in the chapter, counted from 1.
        var numbers: [Int]
        var isCurrent: Bool

        var id: [Int] { pages }
        var label: String {
            numbers.count == 1 ? "\(numbers[0])ページだけ"
                : numbers.map { "\($0)ページ" }.joined(separator: "と") + "を組む"
        }
    }

    /// The pairs on offer, the one on screen first; none on single pages, nor
    /// while the end face covers them.
    var pairChoices: [PairChoice] {
        guard loadState == .ready, !endReached, let work, work.pageMode == .spread,
              let shown = work.spreads[safe: currentSpread], let first = shown.first else { return [] }
        let chapter = work.chapterInfo(at: first).chapterIdx
        let start = work.pages(ofChapter: chapter).lowerBound
        let now = first - start..<first - start + shown.count
        return Spreads.alternatives(to: now, in: work.pairPages(ofChapter: chapter)).map { face in
            PairChoice(pages: face.map { $0 + start }, numbers: face.map { $0 + 1 },
                       isCurrent: face == now)
        }
    }

    /// The reader says how the pages here belong together. The rest of the
    /// chapter follows, and the choice is what is on screen then.
    func choosePair(_ choice: PairChoice) {
        guard !choice.isCurrent, let work, let notes, let first = choice.pages.first else { return }
        let chapter = work.pages(ofChapter: work.chapterInfo(at: first).chapterIdx)
        let face = first - chapter.lowerBound..<first - chapter.lowerBound + choice.pages.count
        let fix = Spreads.correction(to: face, pageCount: chapter.count)
        func page(_ i: Int) -> PageRef { work.images[chapter.lowerBound + i] }
        var edits: [(key: String, value: JSONValue?)] = fix.set.map {
            (PageNote.pin.key(for: page($0)), .string($1.rawValue))
        }
        // Also where this device knows of none: an older one that another
        // device made would arrive later and contradict this choice.
        edits += fix.clear.map { (PageNote.pin.key(for: page($0)), nil) }
        for (i, pin) in fix.set { evidence.pins[chapter.lowerBound + i] = pin }
        for i in fix.clear { evidence.pins[chapter.lowerBound + i] = nil }
        // For the page the reader turned to: the pair is no position.
        saveIfDue()
        engine?.resetZoom(animated: false)
        regroup(around: first, atOnce: true)
        // Comes back through `notesChanged`, which finds nothing new.
        notes.set(edits)
    }

    var hasPairCorrections: Bool { !correctionsInVolume.isEmpty }

    /// Back to the pairs the app would choose, in all of the volume.
    func undoPairCorrections() {
        engine?.resetZoom(animated: false)
        notes?.set(correctionsInVolume.map { ($0, nil) })
    }

    /// Keys of the corrections in the volume being read: in all chapters its
    /// facts list, also those this reader does not go through. Without facts,
    /// in the chapter on screen.
    private var correctionsInVolume: [String] {
        guard let notes, let work, let leaf = work.images[safe: currentIdx]?.folder else { return [] }
        let book = volumes.facts(for: leaf)?.book
        let leaves = book?.leaves ?? [leaf]
        // By the pages of each chapter: the folder of another volume can lie
        // inside a chapter's.
        func isPage(_ name: String, of leaf: String) -> Bool {
            if book?.index(ofLeaf: leaf, name: name) != nil { return true }
            guard let chapter = work.chapterIndex(ofLeaf: leaf) else { return false }
            return work.chapters[chapter].images.contains { ServerPath.same($0.name, name) }
        }
        return notes.notes.compactMap { key, note in
            guard note.value != nil, let page = PageNote.pin.page(ofKey: key),
                  leaves.contains(where: { leaf in
                      ServerPath.relative(page, under: leaf).map { isPage($0, of: leaf) } == true
                  }) else { return nil }
            return key
        }
    }
}
