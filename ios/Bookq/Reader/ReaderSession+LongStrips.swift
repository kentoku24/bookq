import BookqCore
import CoreGraphics

/// Long strips (`LongStrip`): finding them, stepping down them, and keeping
/// the depth.
extension ReaderSession {
    // MARK: Finding

    /// Every page of a work about to open whose shape is known, and what the
    /// server measured around `page`.
    func findStrips(in work: ReaderWork, near page: Int) {
        for (idx, ref) in work.images.enumerated() where !ref.isSpacer {
            if let ratio = recordedAspectRatio(of: ref) { strips.learn(aspectRatio: ratio, ofPage: idx) }
        }
        findStripsInFacts(in: work, around: page)
    }

    func findStrips(ofLeaf leaf: String) {
        guard let work, let pages = work.pages(ofLeaf: leaf) else { return }
        for idx in pages {
            if let ratio = recordedAspectRatio(of: work.images[idx]) {
                strips.learn(aspectRatio: ratio, ofPage: idx)
            }
        }
    }

    private func recordedAspectRatio(of page: PageRef) -> CGFloat? {
        deps.api.flatMap {
            deps.pipeline.aspectRatio(for: $0.pageURL(folder: page.folder, name: page.name,
                                                      original: deps.originalImages))
        }
    }

    /// The chapter being read is the one the server measures first; its
    /// facts and its neighbours' are looked at whenever it changes.
    func followChapterFacts() {
        guard let work, let chapterFacts,
              let leaf = work.chapters[safe: work.chapterInfo(at: currentIdx).chapterIdx]?.fullPath,
              chapterFacts.follow(leaf) else { return }
        findStripsInFacts(in: work, around: currentIdx)
        regroupAroundStrips()
    }

    func factsChanged(ofBook book: String) {
        guard let work, loadState == .ready else { return }
        findStripsInFacts(in: work, around: currentIdx)
        regroupAroundStrips()
    }

    private func findStripsInFacts(in work: ReaderWork, around page: Int) {
        guard let chapterFacts else { return }
        let current = work.chapterInfo(at: page).chapterIdx
        for chapter in current - 1...current + 1 {
            guard let leaf = work.chapters[safe: chapter]?.fullPath,
                  let pages = work.pages(ofLeaf: leaf),
                  let facts = chapterFacts.facts(for: leaf) else { continue }
            var known: ServerPathMap<PageFacts> = [:]
            for page in facts.book.pages[facts.range] { known[page.name] = page }
            for idx in pages {
                guard let page = known[work.images[idx].name], page.isLongStrip else { continue }
                // What was decoded here is what is drawn.
                if knownAspectRatio(ofPage: idx) == nil {
                    strips.learn(aspectRatio: CGFloat(page.width) / CGFloat(page.height),
                                 ofPage: idx)
                }
                strips.learn(cuts: page.cuts, ofPage: idx)
            }
        }
    }

    // MARK: Reading

    /// The strip that spread `s` shows, and where on it; nil for any other
    /// spread.
    func stripContent(ofSpread s: Int) -> LongStripView.Content? {
        guard let page = work?.longStrip(inSpread: s), let layout = strips.layout(ofPage: page),
              let offset = strips.offset(ofPage: page), let url = pageURL(page) else { return nil }
        return .init(page: page, layout: layout, offset: offset, url: url,
                     pieceWidth: Self.pieceWidth(of: layout, scale: displayScale))
    }

    /// As many pixels across as the screen shows.
    nonisolated static func pieceWidth(of layout: LongStrip, scale: CGFloat) -> Int {
        max(Int((layout.width * scale).rounded(.up)), 1)
    }

    /// A strip is read down (or back up) before the page turns. False when
    /// there is nothing left of it that way, or the page is not one.
    func stepInStrip(_ intent: TapIntent) -> Bool {
        guard intent == .next || intent == .previous,
              work?.longStrips.contains(currentIdx) == true,
              let offset = strips.step(forward: intent == .next) else { return false }
        if chromeVisible { toggleChrome() }
        dismissEndCard()
        engine?.scrollStrip(to: offset, animated: prefs.pageTurnAnimation)
        keepStripDepth()
        publishExternal(slides: true)
        return true
    }

    /// A finger moves the strip being read, or it glides on after one.
    func stripMoved(to offset: CGFloat) {
        strips.move(to: offset)
        if chromeVisible { toggleChrome() }
        dismissEndCard()
        if let depth = strips.depth, let external = deps.external, external.connected {
            external.follow(stripDepth: depth)
        }
    }

    /// It lies still again.
    func stripRested() {
        keepStripDepth()
        publishExternal()
        regroupAroundStrips()
    }

    /// For VoiceOver: "12パーセント".
    var stripDepthText: String? {
        strips.depth.map { "\(Int(($0 * 100).rounded()))パーセント" }
    }

    // MARK: Prefetch

    func prefetchRequests(ofPage idx: Int) -> [ImageRequest] {
        guard let work, let s = work.idxToSpread[safe: idx],
              let strip = stripContent(ofSpread: s) else {
            return pageRequest(idx).map { [$0] } ?? []
        }
        // The strip being read asks for its pieces itself as it moves.
        guard idx != currentIdx else { return [] }
        let pieces = abs(s - currentSpread) == 1 ? strip.layout.piecesKept(at: strip.offset)
            : strip.layout.piecesSeen(at: strip.offset)
        return pieces.map { strip.request(forPiece: $0) }
    }

    // MARK: Depth kept on this device

    /// Where to start on the page the book opens at.
    func keptPlace(ofPage idx: Int, in work: ReaderWork) -> LongStripReading.Place {
        guard !startFromBeginning, let page = work.images[safe: idx],
              let depth = deps.stripDepths?.depth(leaf: page.folder, page: page.name)
        else { return .start }
        return .depth(depth)
    }

    /// Notes the depth of the page being read, and forgets those of pages the
    /// reader has left.
    func keepStripDepth() {
        guard let store = deps.stripDepths, let work,
              let page = work.images[safe: currentIdx] else { return }
        if let left = depthPage, left != currentIdx {
            store.forget(leaf: work.images[left].folder)
            store.forget(leaf: page.folder)
        }
        depthPage = currentIdx
        guard let depth = strips.depth else { return }
        if depth > 0 {
            store.keep(depth, leaf: page.folder, page: page.name)
        } else {
            store.forget(leaf: page.folder)
        }
    }
}

private extension ReaderWork {
    /// Global indices of the chapter `leaf`'s pages.
    func pages(ofLeaf leaf: String) -> Range<Int>? {
        guard let c = chapters.firstIndex(where: { ServerPath.same($0.fullPath, leaf) })
        else { return nil }
        return boundaries[c]..<min(boundaries[c] + chapters[c].images.count, images.count)
    }
}
