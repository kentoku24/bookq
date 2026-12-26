import BookqCore
import CoreGraphics

/// The long strips of the open work, and where on the one being read the
/// reader is. `ReaderSession` owns it: it says which page was reached and
/// how, and gets back layouts and offsets.
///
/// The place is a depth, not an offset, so it means the same after the
/// device is turned and on an external display. It is counted on the whole
/// page, so it means the same whether its margins are cut off or not.
@MainActor
final class LongStripReading {
    enum Place: Equatable {
        /// The first step and the last. They stand for a depth as soon as
        /// the page's shape is known.
        case start, end
        case depth(Double)
    }

    /// Aspect ratio of every page known to be a long strip, by global index.
    private(set) var ratios: [Int: CGFloat] = [:]
    private var cuts: [Int: [Double]] = [:]
    /// What a page loses of its margins. `marginsWillChange` comes before
    /// another answer.
    var cut: (Int) -> PageMargins? = { _ in nil }
    /// What was asked for so far on these screens.
    private var layouts: [Int: LongStrip] = [:]

    var screen: CGSize = .zero {
        willSet { if newValue != screen { fixPlace() } }
        didSet { if oldValue != screen { layouts = [:] } }
    }
    /// The external display's, while it shows the page too.
    var otherScreen: CGSize? {
        willSet { if newValue != otherScreen { fixPlace() } }
        didSet { if oldValue != otherScreen { layouts = [:] } }
    }

    private(set) var page = 0
    private(set) var place = Place.start
    /// Where the reader was before a turn that has not come to rest yet: the
    /// finger may still take them back there.
    private var departed: (page: Int, place: Place)?
    /// Strips the reader went away from or past, so that they are entered
    /// somewhere else than before.
    private var displaced: Set<Int> = []

    var pages: Set<Int> { Set(ratios.keys) }

    func reset() {
        ratios = [:]
        cuts = [:]
        layouts = [:]
        departed = nil
        displaced = []
    }

    // MARK: Shapes

    /// A page's shape is known. Whether that changed which pages are strips.
    @discardableResult
    func learn(aspectRatio: CGFloat, ofPage page: Int) -> Bool {
        let ratio = LongStrip.isLongStrip(aspectRatio: aspectRatio) ? aspectRatio : nil
        guard ratios[page] != ratio else { return false }
        let changes = (ratios[page] == nil) != (ratio == nil)
        ratios[page] = ratio
        layouts[page] = nil
        return changes
    }

    func learn(cuts new: [Double], ofPage page: Int) {
        guard cuts[page, default: []] != new else { return }
        cuts[page] = new
        layouts[page] = nil
    }

    func marginsWillChange() {
        fixPlace()
        layouts = [:]
    }

    /// nil for an ordinary page, and before the first layout.
    func layout(ofPage page: Int) -> LongStrip? {
        if let known = layouts[page] { return known }
        guard let ratio = ratios[page], screen.width > 0, screen.height > 0 else { return nil }
        let made = LongStrip(aspectRatio: ratio, screen: screen, cuts: cuts[page] ?? [],
                             otherScreen: otherScreen, cut: cut(page))
        layouts[page] = made
        return made
    }

    // MARK: Place

    /// How deep the reader is in what is shown of the page being read; nil
    /// unless it is a strip.
    var depth: Double? { depth(ofPage: page) }

    /// The same on the whole page, for whoever shows or keeps that.
    var depthOnPage: Double? { depthOnPage(ofPage: page) }

    /// `depth`, also of the page the reader went away from in a turn that has
    /// not come to rest yet; nil for any other.
    func depth(ofPage page: Int) -> Double? {
        guard let onPage = depthOnPage(ofPage: page) else { return nil }
        return layout(ofPage: page)?.crop.heightShown(ofPage: onPage)
    }

    func depthOnPage(ofPage page: Int) -> Double? {
        guard page == self.page || page == departed?.page,
              let strip = layout(ofPage: page) else { return nil }
        let place = place(ofPage: page)
        guard case .depth(let depth) = place else {
            return strip.depthOnPage(atOffset: offset(of: place, on: strip))
        }
        // Not in a margin that is not there.
        return min(max(depth, strip.crop.heightOnPage(ofShown: 0)), strip.crop.heightOnPage(ofShown: 1))
    }

    /// The offset a strip is shown at: where the reader is on the page being
    /// read, and on any other where they would enter it.
    func offset(ofPage page: Int) -> CGFloat? {
        layout(ofPage: page).map { offset(of: place(ofPage: page), on: $0) }
    }

    private func place(ofPage page: Int) -> Place {
        if page == self.page { return place }
        if let departed, departed.page == page { return departed.place }
        return page < self.page ? .end : .start
    }

    private func offset(of place: Place, on strip: LongStrip) -> CGFloat {
        switch place {
        case .start: return strip.stops.first ?? 0
        case .end: return strip.stops.last ?? 0
        case .depth(let depth): return strip.offset(atDepth: strip.crop.heightShown(ofPage: depth))
        }
    }

    /// The same content must stay in place when the screens change, wherever
    /// the first and last steps are then.
    private func fixPlace() {
        if case .depth = place { return }
        if let depthOnPage { place = .depth(depthOnPage) }
    }

    // MARK: Moving

    /// The reader opened the work at `page`.
    func open(at page: Int, place: Place) {
        displaceStrips(goingTo: page)
        self.page = page
        self.place = place
        departed = nil
    }

    /// The reader turned to `page`.
    func turn(to page: Int, place: Place) {
        guard page != self.page else { return }
        displaceStrips(goingTo: page)
        let old = (page: self.page, place: self.place)
        self.place = departed?.page == page ? departed?.place ?? place : place
        departed = departed ?? old
        self.page = page
    }

    /// The turn came to rest, or is one that nothing can take back.
    func settle() {
        departed = nil
    }

    private func displaceStrips(goingTo page: Int) {
        let passed = min(page, self.page)...max(page, self.page)
        displaced.formUnion(ratios.keys.filter(passed.contains))
    }

    /// The strips that wait at another place since the last call, without
    /// the one being read.
    func takeDisplaced() -> Set<Int> {
        defer { displaced = [] }
        return displaced.subtracting([page])
    }

    /// The next step down (or up) the page being read, as an offset. nil:
    /// it is not a strip, or that end of it has been reached.
    func step(forward: Bool) -> CGFloat? {
        guard let strip = layout(ofPage: page), let depth else { return nil }
        let y = strip.offset(atDepth: depth)
        guard let stop = forward ? strip.stop(after: y) : strip.stop(before: y) else { return nil }
        place = .depth(strip.depthOnPage(atOffset: stop))
        departed = nil
        return stop
    }

    /// The page being read was moved by hand.
    func move(to offset: CGFloat) {
        guard let strip = layout(ofPage: page) else { return }
        place = .depth(strip.depthOnPage(atOffset: offset))
    }
}
