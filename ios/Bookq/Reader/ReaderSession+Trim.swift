import BookqCore
import CoreGraphics

/// Where the pages of a spread lie and which part of each is shown, and with
/// that the picture of every page: to the pixel, and without the margins its
/// volume can do without (`PageTrim`).
extension ReaderSession {
    /// The one answer for everybody: the frame on screen, the picture asked
    /// for there and ahead of time, and the neighbours beside a page. Every
    /// edge is on a whole pixel.
    func placement(ofSpread s: Int, in size: CGSize) -> SpreadPlacement? {
        guard let work, let pages = work.spreads[safe: s], !pages.isEmpty else { return nil }
        let sources = pages.map {
            SpreadPlacement.Source(aspectRatio: aspectRatio(ofPage: $0), cut: cut(ofPage: $0))
        }
        return SpreadPlacement(sources, direction: prefs.direction, gap: Self.pageGap(scale: displayScale),
                               in: size, amongPairs: work.pageMode == .spread)
            .aligned(toScale: displayScale)
    }

    /// As many pixels as the page's frame has, of what the frame shows.
    func pageTarget(_ idx: Int) -> ImageRequest.Target? {
        guard viewport.width.isFinite, viewport.height.isFinite,
              let work, let s = work.idxToSpread[safe: idx],
              let i = work.spreads[safe: s]?.firstIndex(of: idx),
              let page = placement(ofSpread: s, in: viewport)?.pages[safe: i] else { return nil }
        let width = Int((page.frame.width * displayScale).rounded())
        let height = Int((page.frame.height * displayScale).rounded())
        guard width > 0, height > 0 else { return nil }
        return .exact(width: width, height: height, crop: page.crop)
    }

    /// The page with its margins and on no paper, large enough for this
    /// screen: what other screens and the page list start from. nil where the
    /// reader's own picture of it is just that.
    func wholePageRequest(_ idx: Int) -> ImageRequest? {
        guard let own = pageRequest(idx), own.tone != .white || own.target.crop != .whole
        else { return nil }
        // In steps, so that a slightly different layout asks for the same.
        let quantum = CGFloat(Self.decodeQuantum)
        func pixels(_ points: CGFloat) -> Int {
            let steps = min(max((points * displayScale / quantum).rounded(.up), 1), 64)
            return Int(steps) * Self.decodeQuantum
        }
        return ImageRequest(url: own.url, target: .fit(width: pixels(viewport.width),
                                                       height: pixels(viewport.height)))
    }

    // MARK: Margins

    /// What page `idx` loses of its margins; nil when its volume is left as
    /// it is.
    func cut(ofPage idx: Int) -> PageMargins? {
        guard let page = work?.images[safe: idx], !page.isSpacer else { return nil }
        return trims.cut(of: page) { volumes.facts(for: page.folder) }
    }

    /// The server's facts about a chapter are new. Whether its pages lie
    /// differently now.
    func adoptMargins(_ facts: LeafFacts) -> Bool {
        guard trims.wouldChange(facts) else {
            trims.learn(facts)
            return false
        }
        changeMargins { trims.learn(facts) }
        return true
    }

    func setTrimsMargins(_ on: Bool) {
        prefs.trimsMargins = on
        followTrimsMargins()
    }

    /// The setting changed, here or in another window. The page being read
    /// stays, and nothing is fetched: only the pictures are drawn anew.
    func followTrimsMargins() {
        guard trims.isOn != prefs.trimsMargins else { return }
        changeMargins { trims.isOn = prefs.trimsMargins }
        guard loadState == .ready else { return }
        engine?.pageGeometryChanged()
        prefetchAround()
        publishExternal()
    }

    /// A long strip is laid out and cut into pieces by what is left of it.
    private func changeMargins(_ change: () -> Void) {
        dropStripPieces()
        strips.marginsWillChange()
        change()
    }
}

/// What the pages of each chapter lose. Once asked about a chapter it keeps
/// its answer until it is told of new facts: the frames on screen and the
/// pictures for them must not go by different ones.
@MainActor
final class PageTrims {
    /// The setting.
    var isOn: Bool

    private struct Chapter: Equatable {
        var trim = PageTrim.off
        var margins: ServerPathMap<PageMargins> = [:]

        init(_ facts: LeafFacts?) {
            trim = PageTrim(facts: facts?.book)
            guard let facts, trim != .off else { return }
            for page in facts.book.pages[facts.range] { margins[page.name] = page.trim }
        }
    }
    private var chapters: ServerPathMap<Chapter> = [:]

    init(isOn: Bool) { self.isOn = isOn }

    func cut(of page: PageRef, facts: () -> LeafFacts?) -> PageMargins? {
        guard isOn else { return nil }
        let chapter: Chapter
        if let known = chapters[page.folder] {
            chapter = known
        } else {
            chapter = Chapter(facts())
            chapters[page.folder] = chapter
        }
        return chapter.trim.cut(chapter.margins[page.name] ?? .none)
    }

    /// Not for a chapter nobody has asked about yet.
    func wouldChange(_ facts: LeafFacts) -> Bool {
        guard isOn, let known = chapters[facts.leaf] else { return false }
        return known != Chapter(facts)
    }

    func learn(_ facts: LeafFacts) { chapters[facts.leaf] = Chapter(facts) }
}
