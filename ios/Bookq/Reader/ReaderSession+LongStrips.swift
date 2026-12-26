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

    /// What the server measured in the chapter of `page` and those beside it:
    /// a turn back leads into one that nobody may have opened yet.
    func findStripsInFacts(in work: ReaderWork, around page: Int) {
        let current = work.chapterInfo(at: page).chapterIdx
        for chapter in current - 1...current + 1 {
            guard let leaf = work.chapters[safe: chapter]?.fullPath,
                  let pages = work.pages(ofLeaf: leaf),
                  let facts = volumes.facts(for: leaf) else { continue }
            var known: ServerPathMap<PageFacts> = [:]
            for page in facts.book.pages[facts.range] { known[page.name] = page }
            for idx in pages {
                guard let page = known[work.images[idx].name], page.isLongStrip else { continue }
                // What was decoded here is what is drawn.
                strips.learn(aspectRatio: recordedAspectRatio(of: work.images[idx])
                                ?? CGFloat(page.width) / CGFloat(page.height), ofPage: idx)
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
                     pieceWidth: Self.pieceWidth(of: layout, scale: displayScale), tone: tone)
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
        offers.readOn()
        engine?.scrollStrip(to: offset, animated: prefs.pageTurnAnimation)
        keepStripDepth()
        publishExternal(slides: prefs.pageTurnAnimation)
        return true
    }

    /// Home and End lead to one end of `page`. Where that is the page being
    /// read already, they move the reader along it as a step does, and no
    /// turn will tell of it.
    func openStrip(at page: Int, place: LongStripReading.Place) {
        let before = page == currentIdx ? strips.depth : nil
        strips.open(at: page, place: place)
        if let before, strips.depth != before { offers.readOn() }
    }

    /// From the end face, as from a page after this one: a strip is entered at
    /// its last step, wherever it was left by a swipe.
    func returnToEndOfStrip() {
        openStrip(at: currentIdx, place: .end)
        guard let offset = strips.offset(ofPage: currentIdx) else { return }
        engine?.scrollStrip(to: offset, animated: false)
        keepStripDepth()
        publishExternal()
    }

    /// A finger moves the strip being read, or it glides on after one. One
    /// that may still turn out to tap leaves the controls to the tap
    /// (`hidesChrome`).
    func stripMoved(to offset: CGFloat, hidesChrome: Bool = true) {
        let before = strips.depth
        strips.move(to: offset)
        if strips.depth != before {
            offers.readOn()
            deps.vigil?.touched()
        }
        // Under the end face it is only gliding out.
        if hidesChrome, chromeVisible, !endReached { toggleChrome() }
        if let depth = strips.depthOnPage, let external = deps.external, external.connected {
            external.follow(stripDepth: depth)
        }
    }

    /// It lies still again.
    func stripRested() {
        keepStripDepth()
        // UIKit tells of the end of a touch after the step it asked for: the
        // other screen already knows that place, and slides there.
        if deps.external?.presentation?.stripDepth != strips.depthOnPage { publishExternal() }
        regroupAroundStrips()
    }

    /// For VoiceOver: "12パーセント".
    var stripDepthText: String? {
        strips.depth.map { "\(Int(($0 * 100).rounded()))パーセント" }
    }

    // MARK: Regrouping after a zoom

    /// Something was learned or set that `regroupAroundStrips` has not shown
    /// yet.
    var isLayoutWaiting: Bool {
        trims.isWaiting || work.map { $0.longStrips != strips.pages } ?? false
    }

    /// A regrouping undoes a zoom, so it waited for the end of this one.
    /// Not from in here: the engine may be in the middle of a turn or a
    /// layout, and the page still has to shrink back on screen.
    func regroupAfterZoom() {
        guard isLayoutWaiting else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.zoomOutDuration)
            self?.regroupAroundStrips()
        }
    }

    /// A turn ends a zoom, and must not pass over a strip found during it:
    /// where the turn goes is decided only after the regrouping. Whether the
    /// page being read is one of those strips.
    func regroupBeforeTurn() -> Bool {
        guard isLayoutWaiting else { return false }
        let wasStrip = work?.longStrips.contains(currentIdx) == true
        engine?.resetZoom(animated: false)
        regroupAroundStrips()
        return !wasStrip && work?.longStrips.contains(currentIdx) == true
    }

    /// A little longer than UIKit takes for it.
    nonisolated static let zoomOutDuration: Duration = .milliseconds(350)

    // MARK: Pieces in memory

    /// The reader came to rest somewhere else: a strip that was left halfway
    /// down is held only where it would be entered next.
    func trimStripsLeft() {
        for page in strips.takeDisplaced() {
            guard let layout = strips.layout(ofPage: page),
                  let offset = strips.offset(ofPage: page) else { continue }
            holdPieces(layout.piecesKept(at: offset), ofStrip: page, drawnAs: layout)
        }
    }

    /// The screen is about to change, or the paper. The pieces cut for this
    /// one do not fit the next.
    func dropStripPieces() {
        for page in strips.pages {
            guard let layout = strips.layout(ofPage: page) else { continue }
            holdPieces(0..<0, ofStrip: page, drawnAs: layout)
        }
    }

    private func holdPieces(_ indices: Range<Int>, ofStrip page: Int, drawnAs layout: LongStrip) {
        guard let url = pageURL(page) else { return }
        deps.pipeline.keepPieces(indices, of: layout.pieceCount,
                                 width: Self.pieceWidth(of: layout, scale: displayScale),
                                 crop: layout.crop, on: tone, for: url)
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

    /// What an external display will ask for when `idx` comes up and nobody
    /// else does: the page as it came, for it has no paper and shows all of
    /// it, and of a long strip the pieces that its own screen cuts.
    func projectedRequests(ofPage idx: Int) -> [ImageRequest] {
        guard work?.longStrips.contains(idx) == true else {
            return wholePageRequest(idx).map { [$0] } ?? []
        }
        guard let layout = strips.layout(ofPage: idx), let offset = strips.offset(ofPage: idx),
              let ratio = strips.ratios[idx], let url = pageURL(idx),
              let external = deps.external, let screen = strips.otherScreen else { return [] }
        let strip = LongStripView.Content(
            projecting: idx, url: url, aspectRatio: ratio,
            depth: layout.depthOnPage(atOffset: offset),
            on: screen, scale: external.contentScale)
        return strip.layout.piecesSeen(at: strip.offset).map { strip.request(forPiece: $0) }
    }

    // MARK: Depth kept on this device

    /// Where to start on the page the book opens at.
    func keptPlace(ofPage idx: Int, in work: ReaderWork) -> LongStripReading.Place {
        guard !startFromBeginning, let page = work.images[safe: idx],
              let depth = deps.stripDepths?.depth(leaf: page.folder, page: page.name)
        else { return .start }
        return .depth(depth)
    }

    /// Notes the depth of the page the reader rests on. A chapter only looked
    /// into, or passed by, keeps its note with its position: there the save
    /// notes it.
    func keepStripDepth() {
        if isChapterSaved { keepStripDepth(ofPage: restingIdx) }
    }

    /// Notes how deep the reader is in `page`, or was as they left it.
    func keepStripDepth(ofPage page: Int) {
        guard let store = deps.stripDepths, let image = work?.images[safe: page] else { return }
        if let depth = strips.depth(ofPage: page), let onPage = strips.depthOnPage(ofPage: page) {
            if depth > 0 {
                store.keep(onPage, leaf: image.folder, page: image.name)
            } else {
                store.forget(leaf: image.folder)
            }
        } else if store.depth(leaf: image.folder, page: image.name) == nil {
            // The note, if any, is of a page left since.
            store.forget(leaf: image.folder)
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
