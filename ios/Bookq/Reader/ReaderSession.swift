import BookqCore
import SwiftUI
import UIKit

/// Commands the session sends to the UIKit paging engine. The session owns
/// every piece of reading state; the engine only turns it into geometry and
/// reports what the finger did.
///
/// Settle contract: after `scroll(to:animated: true)` the engine always
/// answers with `ReaderSession.engineDidSettle(on:)` — immediately when it
/// decides not to animate (Reduce Motion, not on screen). A non-animated
/// scroll and `reloadLayout` never call back; the session lands those
/// itself, so tests can drive the session with no engine at all.
@MainActor
protocol ReaderEngine: AnyObject {
    /// Spreads were regrouped or re-ordered (mode, offset, direction,
    /// load): rebuild the strip and show `spread` without animation.
    func reloadLayout(scrollTo spread: Int)
    func scroll(to spread: Int, animated: Bool)
    func resetZoom(animated: Bool)
    /// A page's real aspect ratio became known: re-fit the materialized
    /// spreads while keeping the current one in place.
    func pageGeometryChanged()
    /// A long-strip page moved to another depth (stage step, rotation or a
    /// restore). The engine scrolls its vertical view to `position` points.
    func scrollStrip(to position: CGFloat, animated: Bool)
}

extension ReaderEngine {
    /// Most engines (and test doubles) have no vertical strip view.
    func scrollStrip(to position: CGFloat, animated: Bool) {}
}

/// The reader's single source of truth: what is open, which page is being
/// read, what the chrome shows, and every side effect of moving (saving
/// progress, prefetching, projecting to an external display). SwiftUI
/// chrome binds to it; the UIKit engine is commanded through
/// `ReaderEngine` and reports gestures back through the `engine…` calls.
@MainActor
@Observable
final class ReaderSession {
    enum LoadState: Equatable {
        case loading, ready, empty, failed(String)
    }

    struct Dependencies {
        var api: BookqAPI?
        var tree: [TreeNode]
        var progress: ReadingProgressStore
        var offline: OfflineStore
        var originalImages: Bool
        /// nil = no projection (tests).
        var external: ExternalDisplayStore?
        var pipeline: ImagePipeline = .shared
        var facts: BookFactsStore? = nil
        var stripDepth: StripDepthStore? = nil
    }

    // MARK: Tuning

    /// One device pixel at `scale`: the seam between the two pages of a
    /// spread, between neighbouring spreads while they slide, and around the
    /// landscape peek page. A hairline is enough to tell pages apart, and
    /// anything wider shows as a dark bar sliding through on every turn.
    nonisolated static func pageGap(scale: CGFloat) -> CGFloat { 1 / max(scale, 1) }
    /// Aspect ratio assumed before any page has been measured.
    nonisolated static let defaultAspectRatio: CGFloat = 0.7
    /// Debounce between landing on a page and recording it — a burst of
    /// turns writes (and pushes) once.
    nonisolated static let saveDelay: Duration = .milliseconds(500)
    nonisolated static let bannerDuration: Duration = .milliseconds(1500)
    /// A downloaded work never waits longer than this for a fresh listing
    /// before opening from the downloaded page names.
    nonisolated static let offlineListingCap: Duration = .seconds(4)
    /// Ceiling on the listing wait for a partly downloaded chapter opened
    /// online (see `listing(forLeaf:)`).
    nonisolated static let partialListingCap: Duration = .seconds(15)
    /// Two aspect ratios this close (relative) are the same page shape:
    /// header sizes and a downsampled decode differ only by rounding.
    nonisolated static let ratioTolerance: CGFloat = 0.002
    /// Decode boxes are rounded up to this many pixels so prefetch and the
    /// page views agree on one cache key per page.
    nonisolated static let decodeQuantum = 128
    /// `/thumb` widths the server caches.
    nonisolated static let thumbnailWidths = [200, 400, 800]

    // MARK: Identity

    let path: String
    let prefs: ReaderPreferences
    /// Ignore the saved position and open the clicked chapter at page 0
    /// (「最初から読む」).
    let startFromBeginning: Bool
    @ObservationIgnored private let deps: Dependencies

    // MARK: Reading state

    private(set) var loadState: LoadState = .loading
    private(set) var work: ReaderWork?
    /// Global page index being read — the first page of the current
    /// spread after any turn, or the exact page a jump landed on.
    private(set) var currentIdx = 0
    /// Spread being read. A tap moves it at once (the engine catches up),
    /// so rapid taps each advance one spread from here.
    private(set) var currentSpread = 0
    /// 0 = default pairing, 1 = cover shown alone (spread mode only).
    private(set) var spreadOffset = 0
    private(set) var viewport: CGSize = .zero
    private(set) var isZoomed = false
    /// Chapter name shown for 1.5 s after a turn crosses into it.
    private(set) var chapterBanner: String?
    /// "Next" was pressed on the last spread.
    private(set) var endReached = false
    /// Which way the last page turn went: the prefetch window leans that
    /// way, so paging back through a book keeps the pages before it warm.
    /// A jump (overview, scrubber, chapter keys) reads on forward again.
    @ObservationIgnored private(set) var prefetchHeading: PrefetchPlan.Heading = .forward
    /// Shown on open (UI tests rely on it), hidden by the first page turn.
    var chromeVisible = true
    var overviewPresented = false
    var settingsPresented = false
    @ObservationIgnored weak var engine: (any ReaderEngine)?

    /// Measured aspect ratios by global page index. Observable so the
    /// overview re-fits cells as pages arrive.
    private(set) var pageAR: [Int: CGFloat] = [:]
    /// Web `lastAR`: the most recent measurement, assumed for pages that
    /// have none yet so an unmeasured spread looks like its neighbours.
    private(set) var lastAR: CGFloat = ReaderSession.defaultAspectRatio

    /// Long-strip scroll position in points from the page's top, clamped to
    /// what the current window can show. This is the engine's visual offset.
    private(set) var stripPosition: CGFloat = 0
    /// The depth the reader chose or restored, before viewport clamping.
    /// Rotation and external-display stage geometry may make the visual
    /// offset shallower; neither is allowed to rewrite this choice.
    @ObservationIgnored private var stripIntendedDepth: Double?
    /// `stripIntendedDepth` in the current display height's points. Stage
    /// steps use this logical position even when the device window is
    /// already clamped at the bottom.
    @ObservationIgnored private var stripLogicalPosition: CGFloat = 0
    /// Source pixel sizes and page facts learned from listings, `/api/v1/book`
    /// and decodes, keyed by leaf path then page name (both byte-exact).
    @ObservationIgnored private var knownSizes: [ServerPathKey: [ServerPathKey: CGSize]] = [:]
    @ObservationIgnored private var knownFacts: [ServerPathKey: [ServerPathKey: PageFacts]] = [:]
    /// The page whose strip position has been initialized/reset.
    @ObservationIgnored private var stripPageKey: String?
    @ObservationIgnored private var factsTasks: [Task<Void, Never>] = []

    /// Geometry of a long-strip page at the current viewport.
    struct StripGeometry: Equatable {
        var pageIndex: Int
        var sourceWidth: CGFloat
        var sourceHeight: CGFloat
        var displayWidth: CGFloat
        var displayHeight: CGFloat
        var window: CGFloat
        var cuts: [Double]
        var stops: [CGFloat]
    }

    // MARK: Internals

    @ObservationIgnored private var displayScale: CGFloat = 2
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private(set) var hasStartedLoading = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var idleTimerBefore: Bool?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    /// Prefetch submissions are chained so a newer window can never be
    /// overtaken by an older one on its way to the pipeline actor.
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// Leaves whose page sizes are all known (a complete `sizes` answer).
    /// By bytes, like every leaf key: NFC and NFD siblings are two chapters.
    @ObservationIgnored private var sizedLeaves: ServerPathSet = []
    /// Size requests per leaf this session, at most two: the first ask (as
    /// the current chapter or a neighbour) and one retry when the reader
    /// enters its chapter (a cold folder's first answer is partial while
    /// the server is still measuring). Counted before a task sends; what
    /// it never sends goes back (`giveBack`).
    @ObservationIgnored private var sizeAttempts: ServerPathMap<Int> = [:]
    /// Leaves whose first server answer has arrived. A next ask is a retry
    /// only for these: one sent while the first is still on its way, or
    /// after it failed, is still a first ask (by the time that one is
    /// answered the server may not have measured the folder yet).
    @ObservationIgnored private(set) var answeredLeaves: ServerPathSet = []
    /// Some answer carried a `sizes` key: the server measures (#735), and a
    /// missing key only means a folder it has not measured yet.
    @ObservationIgnored private var serverSendsSizes = false
    /// The session stops asking. Only for a server that never sent the key
    /// (the server of this tree: the key comes with #735, not merged), and
    /// only from a server answer for a plain, non-empty folder (never the
    /// downloaded-names stand-in): when a retry — the ask on entering a
    /// chapter, after the leaf's first answer — has no key either. By then
    /// #735 has usually measured the folder; when it has not (its
    /// measuring jobs all busy, a slow disk) the session falls back to
    /// learning ratios at decode, as with an old server, and the next
    /// session asks again. A first answer alone decides nothing: the first
    /// batch — current chapter and both neighbours — would otherwise end
    /// the asking before any retry. An old server is asked at most twice
    /// per leaf (2N for N chapters): a one-chapter work once; reading on
    /// from the first chapter 3 asks (ch1, ch2, then ch2's retry stops
    /// it), from a middle one 4; jumping only to chapters never asked, one
    /// per chapter until a landing retries. A chapter entered before its
    /// first answer arrived, or whose first ask failed, is asked again as
    /// a first ask, so a slow or flaky line can reach the 2N.
    @ObservationIgnored private(set) var sizesUnavailable = false

    /// An archive or PDF (or a folder inside one): the server never
    /// measures its pages, so its listing has no `sizes`, ever.
    nonisolated static func isArchiveLeaf(_ leaf: String) -> Bool {
        let suffixes = [".zip", ".cbz", ".rar", ".cbr", ".epub", ".pdf"]
        return leaf.split(separator: "/").contains { component in
            let c = component.lowercased()
            return suffixes.contains { c.hasSuffix($0) }
        }
    }

    /// Server answers handled by `noteServerAnswer` (tests wait on it: the
    /// stub records a request before it answers).
    @ObservationIgnored private(set) var sizeAnswersHandled = 0
    /// Size asks that failed (no listing). Tests wait on it: a failure
    /// reaches no `noteServerAnswer`.
    @ObservationIgnored private(set) var sizeAsksFailed = 0

    /// Records an answer the server sent for `leaf` — a first one or the
    /// retry — and decides `sizesUnavailable`.
    private func noteServerAnswer(_ listing: ImagesResponse, leaf: String, retry: Bool) {
        sizeAnswersHandled += 1
        if !retry { answeredLeaves.insert(leaf) }
        if listing.sizes != nil {
            // A server that sends the key is never given up on — not even
            // when the key lands after another task's answer stopped the
            // asking: the stop is lifted and this answer's sizes are kept.
            serverSendsSizes = true
            sizesUnavailable = false
        }
        // Retries come only from `requestPageSizes`, which never asks an
        // archive or a PDF.
        guard retry, !serverSendsSizes, !listing.images.isEmpty else { return }
        sizesUnavailable = true
    }

    /// Chapter the last size request was made from (retry trigger).
    @ObservationIgnored private var sizeChapter: Int?
    /// In-flight size requests, cancelled on close.
    @ObservationIgnored private var sizeTasks: [Task<Void, Never>] = []
    @ObservationIgnored private let selectionFeedback: UISelectionFeedbackGenerator
    @ObservationIgnored private let edgeFeedback: UIImpactFeedbackGenerator

    init(path: String, deps: Dependencies, prefs: ReaderPreferences,
         startFromBeginning: Bool = false) {
        self.path = path
        self.deps = deps
        self.prefs = prefs
        self.startFromBeginning = startFromBeginning
        selectionFeedback = UISelectionFeedbackGenerator()
        edgeFeedback = UIImpactFeedbackGenerator(style: .light)
    }

    // MARK: - Derived state

    var pageMode: ReaderPageMode {
        Self.pageMode(for: viewport, landscapeSpread: prefs.landscapeSpread)
    }

    /// `viewport.width >= viewport.height`; an unknown (zero) viewport is
    /// not landscape, matching `pageMode`.
    var isLandscape: Bool { viewport.width > 0 && viewport.width >= viewport.height }

    var pipeline: ImagePipeline { deps.pipeline }

    /// `N / M` — chapter-local when the work spans chapters, else over the
    /// whole work. Computed exactly as the previous reader did; UI tests
    /// read it through `readerCounter`.
    var counterText: String {
        guard let work else { return "" }
        let real = work.realIndex(at: currentIdx)
        if work.isCrossChapter {
            let info = work.chapterInfo(at: currentIdx)
            let total = work.chapters[info.chapterIdx].images.count
            return "\(info.localIdx + 1) / \(total)"
        }
        return "\(real + 1) / \(work.realCount)"
    }

    /// The work's display name: the series folder when chapters are
    /// concatenated (the chapter goes in `chapterTitle`), otherwise the
    /// opened folder prefixed by its parent ("Series vol1").
    var workTitle: String {
        let (leaf, parent) = BrowseModel.splitDisplayName(path)
        if work?.isCrossChapter == true, let parent {
            return BrowseModel.splitDisplayName(parent).leaf
        }
        guard let parent else { return leaf }
        return "\(BrowseModel.splitDisplayName(parent).leaf) \(leaf)"
    }

    var chapterTitle: String? {
        guard let work, work.isCrossChapter else { return nil }
        return work.chapterInfo(at: currentIdx).name
    }

    var sliderMax: Int { work?.chapterSliderMax(at: currentIdx) ?? 0 }
    var sliderValue: Int { work?.idxToChapterSlider(currentIdx) ?? 0 }

    var hasNextChapter: Bool {
        work?.nextChapterFirstPage(after: currentIdx) != nil
    }

    var hasPreviousChapter: Bool {
        work?.previousChapterFirstPage(before: currentIdx) != nil
    }

    /// Pages kept warm around the current spread, nearest first and
    /// leaning along `prefetchHeading`.
    var prefetchPages: [Int] {
        guard let work else { return [] }
        return PrefetchPlan.pages(around: currentSpread, in: work, heading: prefetchHeading)
    }

    /// Measured → recorded by any earlier decode (AspectRatioStore) →
    /// `lastAR`.
    func aspectRatio(ofPage idx: Int) -> CGFloat {
        knownAspectRatio(ofPage: idx) ?? lastAR
    }

    /// The page's own ratio, or nil while only the `lastAR` guess stands
    /// in for it.
    func knownAspectRatio(ofPage idx: Int) -> CGFloat? {
        if let ar = pageAR[idx] { return ar }
        if let size = sourceSize(ofPage: idx), size.width > 0, size.height > 0 {
            return size.width / size.height
        }
        if let url = pageURL(idx), let ar = deps.pipeline.aspectRatio(for: url),
           ar.isFinite, ar > 0 {
            return ar
        }
        return nil
    }

    func pageURL(_ idx: Int) -> URL? {
        guard let api = deps.api, let page = work?.images[safe: idx],
              !page.isSpacer else { return nil }
        return api.pageURL(folder: page.folder, name: page.name,
                           original: deps.originalImages)
    }

    /// The single place a page's decode request is built. Prefetch and the
    /// page views must produce byte-identical requests or the page on
    /// screen misses the bitmap prefetch already decoded.
    func pageRequest(_ idx: Int) -> ImageRequest? {
        // A known long-strip page is decoded in slices at full display width
        // by the strip view; a single fit decode would leave it unreadable.
        if isLongStripPage(idx) { return nil }
        guard let url = pageURL(idx), let target = pageDecodeTarget else { return nil }
        return ImageRequest(url: url, target: target)
    }

    /// Viewport × display scale, each side rounded up to 128 px: small
    /// layout jitter keeps the key, rotation changes it.
    private var pageDecodeTarget: ImageRequest.Target? {
        guard viewport.width > 0, viewport.height > 0,
              viewport.width.isFinite, viewport.height.isFinite else { return nil }
        let quantum = CGFloat(Self.decodeQuantum)
        func pixels(_ points: CGFloat) -> Int {
            let steps = min(max((points * displayScale / quantum).rounded(.up), 1), 64)
            return Int(steps) * Self.decodeQuantum
        }
        return .fit(width: pixels(viewport.width), height: pixels(viewport.height))
    }

    /// `/thumb` URL for the overview and the scrubber bubble. `width` is
    /// snapped up to a width the server caches (200 / 400 / 800).
    func thumbnailURL(ofPage idx: Int, width: Int) -> URL? {
        guard let api = deps.api, let page = work?.images[safe: idx],
              !page.isSpacer else { return nil }
        let snapped = Self.thumbnailWidths.first { width <= $0 }
            ?? Self.thumbnailWidths[Self.thumbnailWidths.count - 1]
        return api.thumbURL(folder: page.folder, name: page.name, w: snapped)
    }

    /// Scrubber value → the page it would land on (`chapterSliderToIdx`).
    func pageIndex(forSliderValue v: Int) -> Int? {
        work?.chapterSliderToIdx(v, at: currentIdx)
    }

    /// 1-based page number inside the page's own chapter (overview labels
    /// and the scrubber's "p.N").
    func chapterLocalPageNumber(ofPage idx: Int) -> Int {
        guard let work else { return idx + 1 }
        return work.chapterInfo(at: idx).localIdx + 1
    }

    // MARK: - Long strips (page facts, geometry, depth, slices)

    private func setKnownSize(_ size: CGSize, folder: String, name: String) {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        let fk = ServerPathKey(folder), nk = ServerPathKey(name)
        if let old = knownSizes[fk]?[nk],
           abs(old.width - size.width) < 0.5, abs(old.height - size.height) < 0.5 {
            return
        }
        var inner = knownSizes[fk] ?? [:]
        inner[nk] = size
        knownSizes[fk] = inner
    }

    private func knownSize(folder: String, name: String) -> CGSize? {
        if let s = knownSizes[ServerPathKey(folder)]?[ServerPathKey(name)] {
            return s
        }
        if let f = knownFacts[ServerPathKey(folder)]?[ServerPathKey(name)],
           f.width > 0, f.height > 0 {
            return CGSize(width: f.width, height: f.height)
        }
        return nil
    }

    /// Source pixel dimensions of a page when known from a listing, facts, or
    /// a decode.
    func sourceSize(ofPage idx: Int) -> CGSize? {
        guard let work, let page = work.images[safe: idx], !page.isSpacer else {
            return nil
        }
        return knownSize(folder: page.folder, name: page.name)
    }

    func pageFacts(ofPage idx: Int) -> PageFacts? {
        guard let work, let page = work.images[safe: idx], !page.isSpacer else {
            return nil
        }
        return knownFacts[ServerPathKey(page.folder)]?[ServerPathKey(page.name)]
    }

    /// C1: only known dimensions with width > 0 and width ≤ height × 0.4
    /// count as a long strip. Unknown pages are ordinary even beside one.
    func isLongStripPage(_ idx: Int) -> Bool {
        guard let size = sourceSize(ofPage: idx) else { return false }
        return LongStrip.isLong(width: size.width, height: size.height)
    }

    var isLongStripCurrentPage: Bool { isLongStripPage(currentIdx) }

    /// Long-strip geometry for `idx` at the current viewport, or nil when
    /// the page is not a long strip (or its size is unknown).
    func stripGeometry(forPage idx: Int) -> StripGeometry? {
        guard isLongStripPage(idx), let size = sourceSize(ofPage: idx),
              viewport.width > 0, viewport.height > 0,
              viewport.width.isFinite, viewport.height.isFinite else { return nil }
        let displayWidth = LongStrip.displayWidth(in: viewport)
        let displayHeight = displayWidth * size.height / max(size.width, 1)
        let cuts = pageFacts(ofPage: idx)?.cuts ?? []
        let stops = LongStrip.stageStops(height: displayHeight, cuts: cuts,
                                         window: viewport.height)
        return StripGeometry(pageIndex: idx, sourceWidth: size.width,
                             sourceHeight: size.height, displayWidth: displayWidth,
                             displayHeight: displayHeight, window: viewport.height,
                             cuts: cuts, stops: stops)
    }

    var currentStripGeometry: StripGeometry? { stripGeometry(forPage: currentIdx) }
    var stripStops: [CGFloat] {
        guard let g = currentStripGeometry else { return [] }
        return stripStageStops(for: g)
    }

    /// The window used for stage steps. The external projection often has
    /// a different scale: if it shows a smaller fraction of the strip than
    /// the device, its fraction is converted back into device-strip points
    /// so one tap can never jump over a band neither screen has shown.
    private func stripStageWindow(for g: StripGeometry) -> CGFloat {
        guard let external = deps.external, external.connected, external.userEnabled,
              let size = external.viewportSize,
              size.width > 0, size.height > 0,
              size.width.isFinite, size.height.isFinite
        else { return g.window }
        let externalHeight = LongStrip.displayHeight(sourceWidth: g.sourceWidth,
                                                     sourceHeight: g.sourceHeight,
                                                     in: size)
        return LongStrip.stageWindow(deviceWindow: g.window,
                                     deviceFullHeight: g.displayHeight,
                                     externalWindow: size.height,
                                     externalFullHeight: externalHeight)
    }

    private func stripStageStops(for g: StripGeometry) -> [CGFloat] {
        LongStrip.stageStops(height: g.displayHeight, cuts: g.cuts,
                             window: stripStageWindow(for: g))
    }

    /// C18: percent text used by the accessibility value. This is the
    /// reader's chosen depth, not the shallower visual offset a small
    /// window may be clamped to after a rotation.
    var stripPercent: Int? {
        guard currentStripGeometry != nil else { return nil }
        return LongStrip.percent(depth: stripDepth)
    }

    var stripDepth: Double {
        guard let g = currentStripGeometry else { return 0 }
        if let stripIntendedDepth { return stripIntendedDepth }
        return LongStrip.depth(position: stripPosition, fullHeight: g.displayHeight)
    }

    // MARK: Long-strip slices

    /// One horizontal band of a long-strip page, at most one screen high.
    struct StripSlice: Equatable {
        var page: Int
        var index: Int
        /// Top in displayed points from the strip's top.
        var top: CGFloat
        var height: CGFloat
        var target: ImageRequest.Target
    }

    private struct StripRequestKey: Hashable {
        var page: Int
        var target: ImageRequest.Target
    }

    /// All slices of a long-strip page: each is at most the viewport height
    /// tall and decoded at the width the screen can show (C3).
    func stripSlices(forPage idx: Int, geometry: StripGeometry? = nil) -> [StripSlice] {
        guard let g = geometry ?? stripGeometry(forPage: idx),
              g.displayHeight > 0, g.window > 0 else { return [] }
        let scale = max(displayScale, 1)
        let decodeWidth = Int(min(g.sourceWidth,
                                  max((g.displayWidth * scale).rounded(.up), 1)))
        let maxHeight = Int(max((g.window * scale).rounded(.up), 1))
        let count = max(1, Int((g.displayHeight / g.window).rounded(.up)))
        var out: [StripSlice] = []
        for i in 0..<count {
            let top = CGFloat(i) * g.window
            let height = min(g.window, g.displayHeight - top)
            guard height > 0 else { break }
            let y = Double(top / g.displayHeight)
            let h = Double(height / g.displayHeight)
            let target = ImageRequest.Target.strip(width: decodeWidth, maxHeight: maxHeight,
                                                   y: y, h: h)
            out.append(StripSlice(page: idx, index: i, top: top, height: height,
                                  target: target))
        }
        return out
    }

    func stripRequest(for slice: StripSlice) -> ImageRequest? {
        guard let url = pageURL(slice.page) else { return nil }
        return ImageRequest(url: url, target: slice.target)
    }

    /// Slices held for a strip at `position`: what is visible, the next
    /// screen, and half a screen before it.
    func heldStripSlices(forPage idx: Int, position: CGFloat,
                         geometry: StripGeometry? = nil) -> [StripSlice] {
        guard let g = geometry ?? stripGeometry(forPage: idx), g.displayHeight > 0 else {
            return []
        }
        let lo = max(0, position - g.window * 0.5)
        let hi = min(g.displayHeight, position + g.window * 2)
        return stripSlices(forPage: idx, geometry: g).filter {
            $0.height > 0 && $0.top + $0.height > lo && $0.top < hi
        }
    }

    func stripRequests(forPage idx: Int, position: CGFloat,
                       geometry: StripGeometry? = nil) -> [ImageRequest] {
        heldStripSlices(forPage: idx, position: position, geometry: geometry)
            .compactMap { stripRequest(for: $0) }
    }

    // MARK: Long-strip depth

    private enum StripEntry {
        case top
        case last
        case saved
    }

    private func chapterPath(forPage idx: Int, in work: ReaderWork) -> String {
        let info = work.chapterInfo(at: idx)
        return work.chapters[safe: info.chapterIdx]?.fullPath ?? path
    }

    private func stripPageKey(forPage idx: Int, in work: ReaderWork) -> String? {
        guard let page = work.images[safe: idx], !page.isSpacer else { return nil }
        return ServerPath.key(chapterPath(forPage: idx, in: work)) + "|"
            + ServerPath.key(page.name)
    }

    /// Recompute the logical and visual positions from the chosen depth
    /// after the display height changed (rotation, late facts). This never
    /// rewrites the depth itself.
    private func syncStripPosition(in g: StripGeometry) {
        guard let depth = stripIntendedDepth else {
            stripLogicalPosition = stripPosition
            return
        }
        stripLogicalPosition = LongStrip.logicalPosition(depth: depth,
                                                         fullHeight: g.displayHeight)
        let maxScroll = max(0, g.displayHeight - g.window)
        stripPosition = min(max(stripLogicalPosition, 0), maxScroll)
    }

    private func setStripDepth(_ depth: Double, in g: StripGeometry) {
        guard depth.isFinite else { return }
        stripIntendedDepth = min(max(depth, 0), 1)
        syncStripPosition(in: g)
    }

    /// Record a reader-caused logical position (stage step, restore entry,
    /// or finger scroll). It may be deeper than the current window can
    /// show; only the visual offset is clamped.
    private func setStripLogicalPosition(_ position: CGFloat, in g: StripGeometry) {
        guard position.isFinite else { return }
        let logical = min(max(position, 0), g.displayHeight)
        stripLogicalPosition = logical
        stripIntendedDepth = LongStrip.depth(position: logical, fullHeight: g.displayHeight)
        let maxScroll = max(0, g.displayHeight - g.window)
        stripPosition = min(logical, maxScroll)
    }

    private func resetStripPosition() {
        stripPosition = 0
        stripLogicalPosition = 0
        stripIntendedDepth = nil
    }

    private func enterStripPage(_ idx: Int, entry: StripEntry, in work: ReaderWork) {
        guard let g = stripGeometry(forPage: idx) else {
            stripPageKey = nil
            resetStripPosition()
            return
        }
        let key = stripPageKey(forPage: idx, in: work)
        if stripPageKey == key { return }
        stripPageKey = key
        switch entry {
        case .top:
            setStripDepth(0, in: g)
        case .last:
            setStripLogicalPosition(stripStageStops(for: g).last ?? 0, in: g)
        case .saved:
            let chapter = chapterPath(forPage: idx, in: work)
            let pageName = work.images[safe: idx]?.name ?? ""
            if !startFromBeginning,
               let d = deps.stripDepth?.depth(path: chapter, page: pageName) {
                setStripDepth(d, in: g)
            } else {
                setStripDepth(0, in: g)
            }
        }
        // Backwards navigation deliberately enters at the last stage. Keep
        // that choice at once: closing without another stage step or finger
        // scroll must reopen there. Restores (.saved) never rewrite what
        // they merely read.
        if case .last = entry { recordStripDepth() }
    }

    private func recordStripDepth() {
        guard let g = currentStripGeometry, let work else { return }
        let pageName = work.images[safe: g.pageIndex]?.name ?? ""
        let depth = stripIntendedDepth
            ?? LongStrip.depth(position: stripPosition, fullHeight: g.displayHeight)
        deps.stripDepth?.record(path: chapterPath(forPage: g.pageIndex, in: work),
                                page: pageName, depth: depth)
    }

    private func clearStripDepth(forPage idx: Int, in work: ReaderWork) {
        guard let store = deps.stripDepth else { return }
        let chapter = chapterPath(forPage: idx, in: work)
        guard let pageName = work.images[safe: idx]?.name else { return }
        if let entry = store.entry(forPath: chapter), ServerPath.same(entry.page, pageName) {
            store.clear(path: chapter)
        }
    }

    /// Move within the current long-strip page (a stage step or a finger's
    /// scroll). Does not change the page number or save reading progress.
    private func moveStrip(to position: CGFloat, hidesChrome: Bool,
                           fromEngine: Bool = false) {
        guard let g = currentStripGeometry else { return }
        setStripLogicalPosition(position, in: g)
        if hidesChrome { setChromeVisible(false) }
        recordStripDepth()
        if !fromEngine {
            engine?.scrollStrip(to: stripPosition, animated: prefs.pageTurnAnimation)
        }
        // The external display follows the depth at once, before any motion
        // finishes (C16).
        publishExternal()
        prefetchAround()
    }

    /// The engine's vertical strip scroll landed at `position` (user drag or
    /// momentum).
    func stripDidScroll(to position: CGFloat) {
        guard !closed, let g = currentStripGeometry else { return }
        let maxScroll = max(0, g.displayHeight - g.window)
        let clamped = min(max(position, 0), maxScroll)
        guard abs(clamped - stripPosition) > 0.01 else { return }
        // A finger moves the visible window itself, so its clamped offset
        // is the new chosen depth. Rotation alone never reaches this path.
        setStripLogicalPosition(clamped, in: g)
        recordStripDepth()
        publishExternal()
        prefetchAround()
    }

    // MARK: Page facts

    private func ingestBookFacts(_ facts: BookFacts) {
        if let parts = facts.parts, !parts.isEmpty {
            var cursor = 0
            for part in parts {
                let count = max(part.pages, 0)
                let end = min(cursor + count, facts.pages.count)
                if cursor < end {
                    for page in facts.pages[cursor..<end] {
                        storePageFacts(page, folder: part.path)
                    }
                }
                cursor += count
            }
        } else {
            for page in facts.pages { storePageFacts(page, folder: facts.path) }
        }
    }

    private func storePageFacts(_ page: PageFacts, folder: String) {
        let fk = ServerPathKey(folder), nk = ServerPathKey(page.name)
        var inner = knownFacts[fk] ?? [:]
        inner[nk] = page
        knownFacts[fk] = inner
        if page.width > 0, page.height > 0 {
            setKnownSize(CGSize(width: page.width, height: page.height),
                         folder: folder, name: page.name)
        }
    }

    private func adoptBookFacts(_ facts: BookFacts) {
        ingestBookFacts(facts)
        syncKnownRatios()
        refreshLongLayout(geometryChanged: true)
    }

    private func syncKnownRatios() {
        guard let work else { return }
        for (i, page) in work.images.enumerated() where !page.isSpacer {
            guard let s = knownSize(folder: page.folder, name: page.name),
                  s.width > 0, s.height > 0 else { continue }
            let ar = s.width / s.height
            if pageAR[i] != ar { pageAR[i] = ar }
        }
    }

    private func computeLongPages(in work: ReaderWork) -> ServerPathSet {
        var set = ServerPathSet()
        for page in work.images where !page.isSpacer {
            guard let s = knownSize(folder: page.folder, name: page.name) else { continue }
            if LongStrip.isLong(width: s.width, height: s.height) {
                set.insert(ReaderWork.longPageKey(page))
            }
        }
        return set
    }

    /// Rebuild spreads when a page's long-strip status changed, or tell the
    /// engine geometry changed (a cut/size update) while keeping place.
    private func refreshLongLayout(geometryChanged: Bool) {
        guard let old = work, loadState == .ready, !closed else { return }
        syncKnownRatios()
        let newLong = computeLongPages(in: old)
        if newLong != old.longPages {
            var rebuilt = old
            rebuilt.longPages = newLong
            rebuilt = rebuilt.rebuildSpreads(offset: spreadOffset)
            work = rebuilt
            currentSpread = clampedSpread(rebuilt.spreadOf(currentIdx), in: rebuilt)
            if isLongStripPage(currentIdx) {
                enterStripPage(currentIdx, entry: .saved, in: rebuilt)
            } else {
                resetStripPosition()
                stripPageKey = nil
            }
            engine?.reloadLayout(scrollTo: currentSpread)
            publishExternal()
            prefetchAround()
            return
        }
        if geometryChanged {
            if isLongStripCurrentPage, let g = currentStripGeometry {
                syncStripPosition(in: g)
            }
            engine?.pageGeometryChanged()
            publishExternal()
            prefetchAround()
        }
    }

    /// Start (or keep) the background fetch of `/api/v1/book` facts for the
    /// current chapter's leaf. The store keeps polling while incomplete.
    private func requestBookFacts() {
        guard !closed, loadState == .ready, let work, let store = deps.facts,
              let chapter = work.chapters[safe: work.chapterInfo(at: currentIdx).chapterIdx]
        else { return }
        let leaf = chapter.fullPath
        if requestedFactsLeaves.contains(leaf) { return }
        requestedFactsLeaves.insert(leaf)
        store.onFactsChanged = { [weak self] volume in
            self?.factsStoreChanged(volume: volume)
        }
        // Apply what is already cached before touching the network.
        if let cached = store.cachedVolumeFacts(forLeaf: leaf) {
            adoptBookFacts(cached)
        }
        factsTasks.append(Task { [weak self, weak store] in
            let facts = await store?.volumeFacts(forLeaf: leaf, shown: true)
            guard let self, let facts else { return }
            self.adoptBookFacts(facts)
        })
    }

    private func factsStoreChanged(volume: String) {
        guard !closed, let facts = deps.facts?.cachedFacts(forVolume: volume) else { return }
        adoptBookFacts(facts)
    }

    @ObservationIgnored private var requestedFactsLeaves: ServerPathSet = []

    // MARK: - Loading

    /// Builds the work the way the previous reader did: chapters from the
    /// tree, empty chapters filled from `/api/v1/images` (falling back to
    /// the downloaded page names), assembled for the current mode, opened
    /// at the saved position.
    func load(viewport size: CGSize) async {
        hasStartedLoading = true
        loadGeneration += 1
        let generation = loadGeneration
        if size.width > 0, size.height > 0 { viewport = size }
        loadState = .loading
        guard let api = deps.api else {
            loadState = .failed("未接続")
            return
        }
        var (chapters, _) = ReaderWork.chapters(for: path, in: deps.tree)
        let ratioGeneration = deps.pipeline.aspectRatioGeneration
        requestedFactsLeaves = []
        if let factsStore = deps.facts {
            for ch in chapters {
                if let facts = factsStore.cachedVolumeFacts(forLeaf: ch.fullPath) {
                    ingestBookFacts(facts)
                }
            }
        }
        do {
            for i in chapters.indices where chapters[i].images.isEmpty {
                let leaf = chapters[i].fullPath
                let (listing, fromServer) = try await listing(forLeaf: leaf, api: api)
                chapters[i].images = listing.images.map { PageRef(name: $0, folder: leaf) }
                // Sizes that came with the listing shape the very first
                // layout — no page lands at a guessed ratio.
                adoptPageSizes(listing, leaf: leaf, ratioGeneration: ratioGeneration)
                // Only a server answer is the leaf's first ask: after the
                // downloaded-names stand-in, the next ask is still a first
                // one, not the retry that can end the asking.
                if fromServer {
                    sizeAttempts[leaf, default: 0] += 1
                    noteServerAnswer(listing, leaf: leaf, retry: false)
                }
                if deps.pipeline.aspectRatioGeneration != ratioGeneration {
                    // Ratios cleared since the ask: nothing was recorded,
                    // so the leaf is not done — ask it again later.
                    if fromServer { giveBack([leaf][...]) }
                } else if listing.hasCompleteSizes {
                    sizedLeaves.insert(leaf)
                }
            }
        } catch {
            guard generation == loadGeneration, !closed else { return }
            if Task.isCancelled {
                // The view went away mid-load; a later appearance starts over.
                hasStartedLoading = false
                return
            }
            loadState = .failed(Self.message(for: error))
            return
        }
        guard generation == loadGeneration, !closed else { return }
        // Leaf reads update LRU timestamps (web lastReadAt).
        deps.offline.touchRead(leaves: chapters.map(\.fullPath))

        let mode = pageMode
        if mode != .spread { spreadOffset = 0 }
        // Long-strip pages known from cached facts, listing sizes or an
        // earlier session's measurements shape the very first layout.
        let setupWork = ReaderWork.assemble(clickedPath: path, chapters: chapters,
                                            pageMode: mode, spreadOffset: spreadOffset)
        let longKeys = computeLongPages(in: setupWork)
        let longRefs = setupWork.images.filter {
            !$0.isSpacer && longKeys.contains(ReaderWork.longPageKey($0))
        }
        let assembled = ReaderWork.assemble(clickedPath: path, chapters: chapters,
                                            pageMode: mode, spreadOffset: spreadOffset,
                                            longPages: longRefs)
        guard !assembled.spreads.isEmpty else {
            work = assembled
            loadState = .empty
            return
        }
        let start = startIndex(in: assembled)
        work = assembled
        currentIdx = start
        currentSpread = clampedSpread(assembled.spreadOf(start), in: assembled)
        endReached = false
        loadState = .ready
        stripPageKey = nil
        resetStripPosition()
        enterStripPage(start, entry: .saved, in: assembled)
        syncKnownRatios()
        if let position = position(in: assembled) { notePosition(position) }
        engine?.reloadLayout(scrollTo: currentSpread)
        prefetchAround()
        publishExternal()
        // The opened chapter counts as entered: its retry waits for a
        // later entry, not for this very call.
        sizeChapter = assembled.chapterInfo(at: start).chapterIdx
        requestPageSizes()
        requestBookFacts()
    }

    /// Re-runs the load after a failure (error view's 再試行).
    func retry() async {
        await load(viewport: viewport)
    }

    /// Resume semantics are the old reader's: the saved page is
    /// chapter-local and lives on the clicked leaf's path.
    private func startIndex(in work: ReaderWork) -> Int {
        let chapters = work.chapters
        let start: Int
        if startFromBeginning {
            let chapter = chapters.firstIndex {
                ServerPath.isSameOrDescendant($0.fullPath, of: path)
            } ?? 0
            start = work.resumeGlobalIndex(chapterIdx: chapter, localIdx: 0)
        } else {
            // By bytes: the NFD sibling chapter of an NFC one is not it.
            let clicked = chapters.firstIndex { ServerPath.same($0.fullPath, path) } ?? 0
            let resumePath = chapters.indices.contains(clicked)
                ? chapters[clicked].fullPath : path
            let saved = deps.progress.entries[resumePath] ?? deps.progress.entries[path]
            start = work.resumeGlobalIndex(chapterIdx: clicked, localIdx: saved?.page ?? 0)
        }
        // A page-less chapter resolves to a spacer or past the end; open
        // the first readable page instead.
        if let page = work.images[safe: start], !page.isSpacer { return start }
        return work.spreads.first?.first ?? 0
    }

    /// The leaf's listing, and whether the server sent it (false: the
    /// downloaded names stood in after the listing failed or timed out).
    private func listing(forLeaf leaf: String,
                         api: BookqAPI) async throws -> (ImagesResponse, fromServer: Bool) {
        let downloaded = deps.offline.downloadedNames(leaf: leaf)
        // The short cap holds only when the saved pages are the whole
        // chapter, or the device is offline. A partial download opened
        // online waits for the real listing: capped at 4 s, a slow server
        // opened a short chapter of only the saved pages, without a word,
        // and saved that short total with the reading position. It still
        // has a ceiling (`partialListingCap`): a network that died before
        // the status noticed would otherwise hold the open for the
        // request's own 60 s timeout before the saved pages stood in.
        let cap: Duration? = downloaded == nil ? nil
            : (deps.offline.isFullyDownloaded(leaf: leaf) || !deps.offline.onlineProvider())
                ? Self.offlineListingCap : Self.partialListingCap
        do {
            if let cap {
                return (try await Self.cappedListing(leaf, api: api, cap: cap), true)
            }
            return (try await api.imageListing(folder: leaf), true)
        } catch {
            // Re-read: a download may have completed while we waited.
            if let names = deps.offline.downloadedNames(leaf: leaf) ?? downloaded {
                return (ImagesResponse(folder: leaf, images: names, sizes: nil), false)
            }
            throw error
        }
    }

    private struct ListingTimedOut: Error {}

    private nonisolated static func cappedListing(_ leaf: String, api: BookqAPI,
                                                  cap: Duration) async throws -> ImagesResponse {
        try await withThrowingTaskGroup(of: ImagesResponse?.self) { group in
            group.addTask { try await api.imageListing(folder: leaf) }
            group.addTask {
                try await Task.sleep(for: cap)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let listing = first else {
                throw ListingTimedOut()
            }
            return listing
        }
    }

    // MARK: - Page sizes

    /// Asks the server for the page sizes of the current chapter and its
    /// neighbours (`/api/v1/images` `sizes`), once per leaf plus one retry
    /// on entering its chapter (`sizeAttempts`). Chapters built
    /// from the tree carry names only, so without this every unseen page is
    /// laid out at a guessed ratio and re-laid out when its image arrives.
    /// Background and best-effort: failures (offline, an old server without
    /// `sizes`) leave the header-learned path as it was.
    private func requestPageSizes() {
        guard !closed, loadState == .ready, let work, let api = deps.api,
              !sizesUnavailable else { return }
        let current = work.chapterInfo(at: currentIdx).chapterIdx
        let entered = current != sizeChapter
        sizeChapter = current
        let currentLeaf = work.chapters[safe: current]?.fullPath
        let leaves = [current, current + 1, current - 1]
            .compactMap { work.chapters[safe: $0]?.fullPath }
            .filter { leaf in
                guard !sizedLeaves.contains(leaf), !Self.isArchiveLeaf(leaf) else { return false }
                switch sizeAttempts[leaf, default: 0] {
                case 0: return true
                // One retry on entering the chapter: by now the server has
                // finished measuring what its first answer left out.
                case 1: return entered && currentLeaf.map { ServerPath.same(leaf, $0) } == true
                default: return false
                }
            }
        guard !leaves.isEmpty else { return }
        let retries = ServerPathSet(leaves.filter {
            sizeAttempts[$0, default: 0] == 1 && answeredLeaves.contains($0)
        })
        for leaf in leaves { sizeAttempts[leaf, default: 0] += 1 }
        let generation = loadGeneration
        let ratioGeneration = deps.pipeline.aspectRatioGeneration
        sizeTasks.append(Task { [weak self] in
            for (i, leaf) in leaves.enumerated() {
                guard self?.isLive(generation) == true else { return }
                // Another task's answer may have stopped the asking while
                // this one waited to start, or after its last ask failed:
                // send nothing more then.
                if self?.sizesUnavailable == true {
                    self?.giveBack(leaves[i...])
                    return
                }
                let listing = try? await api.imageListing(folder: leaf)
                guard !Task.isCancelled, let self, self.isLive(generation) else { return }
                guard let listing else {
                    self.sizeAsksFailed += 1
                    continue
                }
                self.noteServerAnswer(listing, leaf: leaf, retry: retries.contains(leaf))
                if self.sizesUnavailable {
                    self.giveBack(leaves[(i + 1)...])
                    return
                }
                if self.deps.pipeline.aspectRatioGeneration != ratioGeneration {
                    // Ratios cleared since the ask (`adoptPageSizes` recorded
                    // nothing): the leaf is not done, so it is asked again.
                    self.giveBack(leaves[i...i])
                    continue
                }
                if listing.hasCompleteSizes { self.sizedLeaves.insert(leaf) }
                guard self.adoptPageSizes(listing, leaf: leaf, ratioGeneration: ratioGeneration)
                else { continue }
                self.syncKnownRatios()
                self.refreshLongLayout(geometryChanged: true)
            }
        })
    }

    /// Leaves a size task counted but never asked, because the asking
    /// stopped first: their counts go back, so a stop lifted later (a keyed
    /// answer from another task) asks them as if the stop never happened —
    /// as neighbours, and once more on entering.
    private func giveBack(_ rest: ArraySlice<String>) {
        for leaf in rest {
            sizeAttempts[leaf, default: 0] = max(0, sizeAttempts[leaf, default: 0] - 1)
        }
    }

    /// The load `generation` is still the session's current one.
    private func isLive(_ generation: Int) -> Bool {
        !closed && generation == loadGeneration
    }

    /// Records every known page size of `listing` in the aspect-ratio
    /// store. Returns whether any page's shape was new or different.
    @discardableResult
    private func adoptPageSizes(_ listing: ImagesResponse, leaf: String,
                                ratioGeneration: UInt64) -> Bool {
        guard let sizes = listing.sizes, sizes.count == listing.images.count,
              let api = deps.api else { return false }
        // Ratios/known sizes cleared since the ask record nothing (logout,
        // server switch, cache clear).
        guard deps.pipeline.aspectRatioGeneration == ratioGeneration else { return false }
        var learned = false
        for (name, size) in zip(listing.images, sizes) {
            guard let size, size.w > 0, size.h > 0 else { continue }
            let url = api.pageURL(folder: leaf, name: name, original: deps.originalImages)
            let ratio = CGFloat(size.w) / CGFloat(size.h)
            let hadSize = knownSize(folder: leaf, name: name) != nil
            setKnownSize(CGSize(width: size.w, height: size.h), folder: leaf, name: name)
            if !hadSize { learned = true }
            if let known = deps.pipeline.aspectRatio(for: url),
               abs(known - ratio) <= ratio * Self.ratioTolerance { continue }
            deps.pipeline.recordPixelSize(CGSize(width: size.w, height: size.h), for: url,
                                          generation: ratioGeneration)
            learned = true
        }
        return learned
    }

    private static func message(for error: any Error) -> String {
        if let api = error as? APIError, case .status(let status) = api,
           [404, 401, 403].contains(status) {
            return "フォルダが見つかりません (HTTP \(status))"
        }
        return error.localizedDescription
    }

    // MARK: - Viewport and layout mode

    func viewportChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
              size.width.isFinite, size.height.isFinite, size != viewport else { return }
        // C12: a rotation keeps the depth the reader chose. The logical
        // position is recomputed for the new display height; only the
        // visual offset the engine can show is clamped to the new window.
        let hadStrip = currentStripGeometry != nil
        viewport = size
        guard let work, loadState == .ready else { return }
        if hadStrip, let g = currentStripGeometry {
            syncStripPosition(in: g)
        }
        if pageMode != work.pageMode {
            applyLayoutMode()
            if hadStrip {
                // Re-laying out kept the page; publish the re-clamped view.
                if let g = currentStripGeometry { syncStripPosition(in: g) }
                engine?.reloadLayout(scrollTo: currentSpread)
                publishExternal()
            }
        } else {
            // Same grouping, new decode box: warm the new size.
            if hadStrip {
                engine?.reloadLayout(scrollTo: currentSpread)
                publishExternal()
            }
            prefetchAround()
        }
    }

    /// The screen's scale feeds the decode box. Set by ReaderScreen from
    /// the SwiftUI environment.
    func setDisplayScale(_ scale: CGFloat) {
        guard scale > 0, scale.isFinite, scale != displayScale else { return }
        displayScale = scale
        guard loadState == .ready else { return }
        engine?.pageGeometryChanged()
        prefetchAround()
    }

    func setLandscapeSpread(_ on: Bool) {
        guard prefs.landscapeSpread != on else { return }
        prefs.landscapeSpread = on
        applyLayoutMode()
    }

    func toggleSpreadOffset() {
        guard let work, work.pageMode == .spread else { return }
        spreadOffset = spreadOffset == 0 ? 1 : 0
        applyLayoutMode()
    }

    /// Direction lives in preferences (`applyDirection` also flips the tap
    /// side); the strip is rebuilt because spread 0 changes ends.
    func setDirection(_ direction: ReadingDirection) {
        prefs.applyDirection(direction)
        guard loadState == .ready else { return }
        engine?.reloadLayout(scrollTo: currentSpread)
        publishExternal()
    }

    func setLandscapePeek(_ on: Bool) {
        prefs.landscapePeek = on
        guard loadState == .ready else { return }
        engine?.reloadLayout(scrollTo: currentSpread)
        publishExternal()
    }

    func setBackground(_ background: ReaderBackground) {
        prefs.background = background
    }

    func setKeepScreenOn(_ on: Bool) {
        prefs.keepScreenOn = on
        if idleTimerBefore != nil, !closed {
            UIApplication.shared.isIdleTimerDisabled = on
        }
    }

    /// Re-groups spreads for the current mode/offset while keeping the page
    /// being read (old `rebuild()`): leaving spread mode drops the cover
    /// offset, entering it snaps to the start of the page's pair.
    private func applyLayoutMode() {
        guard let old = work, loadState == .ready else { return }
        let mode = pageMode
        if mode != .spread { spreadOffset = 0 }
        let rebuilt = old.withMode(mode, offset: spreadOffset)
        let unmoved = noted != nil && position(in: old) == noted?.position
        if mode == .spread, old.pageMode != .spread,
           let pairStart = rebuilt.spreads[safe: rebuilt.spreadOf(currentIdx)]?.first {
            currentIdx = pairStart
        }
        let unchanged = rebuilt.spreads == old.spreads && rebuilt.pageMode == old.pageMode
        work = rebuilt
        // Turning the device is not reading on: the first page of the pair
        // is where this reader has been all along.
        if unmoved, let position = position(in: rebuilt), position != noted?.position {
            noted?.position = position
            noted?.regrouped = true
        }
        currentSpread = clampedSpread(rebuilt.spreadOf(currentIdx), in: rebuilt)
        if isLongStripPage(currentIdx) {
            let key = stripPageKey(forPage: currentIdx, in: rebuilt)
            if stripPageKey != key { enterStripPage(currentIdx, entry: .saved, in: rebuilt) }
        } else {
            resetStripPosition()
            stripPageKey = nil
        }
        guard !unchanged else {
            // The device's grouping did not change (portrait keeps single
            // pages), but the external display groups by the settings with
            // its own orientation: it still needs them.
            publishExternal()
            return
        }
        engine?.reloadLayout(scrollTo: currentSpread)
        landed()
    }

    private static func pageMode(for viewport: CGSize, landscapeSpread: Bool) -> ReaderPageMode {
        // Before the first layout there is no orientation to speak of.
        guard viewport.width > 0, viewport.height > 0 else { return .single }
        return ReaderWork.pageMode(for: viewport, landscapeSpread: landscapeSpread)
    }

    private func clampedSpread(_ s: Int, in work: ReaderWork) -> Int {
        min(max(s, 0), max(work.spreads.count - 1, 0))
    }

    // MARK: - Navigation

    /// One spread forward/back from the session's target spread (not from
    /// wherever an in-flight slide currently is), so rapid taps never lose
    /// a turn. At the ends it gives feedback instead of moving.
    func turn(_ intent: TapIntent, pageOnly: Bool = false) {
        guard let work, loadState == .ready, !work.spreads.isEmpty else { return }
        // Opt-in measurement times the turn from here, the input.
        let perfStart = PerfMonitor.shared.map { _ in CACurrentMediaTime() }
        let target: Int
        switch intent {
        case .next:
            if !pageOnly, let g = currentStripGeometry,
               let next = LongStrip.next(from: stripLogicalPosition,
                                         stops: stripStageStops(for: g),
                                         window: stripStageWindow(for: g)) {
                moveStrip(to: next, hidesChrome: true)
                if let perfStart {
                    PerfMonitor.shared?.turnBegan(toSpread: currentSpread, at: perfStart,
                                                  input: .command)
                }
                return
            }
            guard !work.isLastSpread(currentSpread) else {
                if !endReached {
                    withAnimation(.easeOut(duration: 0.2)) { endReached = true }
                }
                edgeHaptic()
                return
            }
            target = currentSpread + 1
        case .previous:
            if !pageOnly, let g = currentStripGeometry,
               let prev = LongStrip.previous(from: stripLogicalPosition,
                                             stops: stripStageStops(for: g),
                                             window: stripStageWindow(for: g)) {
                moveStrip(to: prev, hidesChrome: true)
                if let perfStart {
                    PerfMonitor.shared?.turnBegan(toSpread: currentSpread, at: perfStart,
                                                  input: .command)
                }
                return
            }
            guard currentSpread > 0 else {
                edgeHaptic()
                return
            }
            target = currentSpread - 1
        case .toggleChrome:
            toggleChrome()
            return
        case .resetZoom, .none:
            return
        }
        move(toSpread: target, animated: prefs.pageTurnAnimation, hidesChrome: true,
             stripEntry: intent == .previous ? .last : .top)
        if let perfStart {
            PerfMonitor.shared?.turnBegan(toSpread: target, at: perfStart, input: .command)
        }
    }

    /// Jump to any page (overview, scrubber, chapter buttons). Keeps the
    /// chrome as it is — the user is operating it.
    func goTo(page idx: Int, animated: Bool) {
        guard let work, loadState == .ready, let page = work.images[safe: idx],
              !page.isSpacer else { return }
        move(toSpread: clampedSpread(work.spreadOf(idx), in: work), page: idx,
             animated: animated, hidesChrome: false, isJump: true)
    }

    /// Scrubber release: one landing, no animation through the pages in
    /// between.
    func scrub(to sliderValue: Int) {
        guard let idx = pageIndex(forSliderValue: sliderValue) else { return }
        goTo(page: idx, animated: false)
    }

    func goToNextChapter() {
        guard let page = work?.nextChapterFirstPage(after: currentIdx) else { return }
        goTo(page: page, animated: false)
    }

    func goToPreviousChapter() {
        guard let page = work?.previousChapterFirstPage(before: currentIdx) else { return }
        goTo(page: page, animated: false)
    }

    /// Home key: first page of the current chapter.
    func goToChapterStart() {
        guard let work, loadState == .ready else { return }
        let chapter = work.chapterInfo(at: currentIdx).chapterIdx
        let first = work.resumeGlobalIndex(chapterIdx: chapter, localIdx: 0)
        guard let page = work.images[safe: first], !page.isSpacer else { return }
        move(toSpread: clampedSpread(work.spreadOf(first), in: work), page: first,
             animated: false, hidesChrome: true, isJump: true)
    }

    /// End key: the current chapter's last spread (web Home/End parity —
    /// the first page of the edge spread).
    func goToChapterEnd() {
        guard let work, loadState == .ready else { return }
        let range = work.chapterSpreadRange(work.chapterInfo(at: currentIdx).chapterIdx)
        guard work.spreads.indices.contains(range.hi) else { return }
        move(toSpread: range.hi, animated: prefs.pageTurnAnimation, hidesChrome: true,
             isJump: true)
    }

    func toggleChrome() {
        setChromeVisible(!chromeVisible)
    }

    func dismissEndCard() {
        guard endReached else { return }
        withAnimation(.easeOut(duration: 0.2)) { endReached = false }
    }

    func restartFromBeginning() {
        dismissEndCard()
        guard let first = work?.spreads.first?.first else { return }
        // An explicit restart is not an ordinary landing on the same page:
        // a one-page strip must scroll back to its top and overwrite the
        // depth left at its end. Other same-page landings keep their place.
        if first == currentIdx, currentStripGeometry != nil {
            moveStrip(to: 0, hidesChrome: false)
        } else {
            goTo(page: first, animated: false)
        }
    }

    private func move(toSpread s: Int, page: Int? = nil, animated: Bool, hidesChrome: Bool,
                      isJump: Bool = false, stripEntry: StripEntry = .top) {
        guard let work, let pages = work.spreads[safe: s], let first = pages.first else { return }
        let targetPage = page ?? first
        let previousPage = currentIdx
        if previousPage != targetPage {
            clearStripDepth(forPage: previousPage, in: work)
        }
        applyPosition(spread: s, page: targetPage, in: work, hidesChrome: hidesChrome,
                      isJump: isJump)
        if previousPage != targetPage {
            enterStripPage(targetPage, entry: stripEntry, in: work)
        }
        // The resume point follows the counter from the turn's start, as the
        // web's snapTo does: waiting for the strip to settle let a process
        // ended mid-turn (a crash, a kill without a scene change) resume
        // one page back.
        scheduleSave()
        if let engine {
            let landingsBefore = landings
            engine.scroll(to: s, animated: animated)
            // Animated moves land when the engine reports the settle; until
            // then the turn-start effects keep the display and the prefetch
            // window with the counter. An instant move lands right here — and
            // so does an animated one the engine made instant (Reduce
            // Motion, a dragging finger, no window): it settled inside
            // `scroll`, and the turn-start run would repeat the landing.
            if !animated {
                landed()
            } else if landings == landingsBefore {
                scheduleTurnStartEffects()
            }
        } else {
            landed()
        }
    }

    /// Moves the reading position and runs the immediate (turn-start)
    /// effects: prefetch heading, chrome, end card, chapter banner. A turn
    /// (tap, key, swipe) points the heading the way it went; a jump reads
    /// on forward.
    private func applyPosition(spread s: Int, page idx: Int, in work: ReaderWork,
                               hidesChrome: Bool, isJump: Bool = false) {
        let previousChapter = work.chapterInfo(at: currentIdx).chapterIdx
        if isJump {
            prefetchHeading = .forward
        } else if let heading = PrefetchPlan.Heading(from: currentSpread, to: s) {
            prefetchHeading = heading
        }
        currentSpread = s
        currentIdx = idx
        if endReached {
            withAnimation(.easeOut(duration: 0.2)) { endReached = false }
        }
        if hidesChrome { setChromeVisible(false) }
        let chapter = work.chapterInfo(at: idx).chapterIdx
        if work.isCrossChapter, chapter != previousChapter,
           let name = work.chapters[safe: chapter]?.name {
            announceChapter(name)
        }
    }

    /// The effects of a turn that has started but not yet settled: the
    /// external display moves with the counter (main's rule — it used to
    /// wait for the strip to settle, ~0.4 s after each tap, and not at all
    /// through a burst of taps, whose spring never settles in between),
    /// and the prefetch window moves to where the reader is going. Run a
    /// frame later, past the commit of the frame that acknowledged the
    /// input (a main-actor hop alone runs before it); moves within that
    /// frame share one run. The display is only published to while one is
    /// connected — `landed()` keeps the presentation current for one that
    /// attaches later, and repeats both at the settle.
    private func scheduleTurnStartEffects() {
        guard !turnStartPending else { return }
        turnStartPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.turnStartDelay)
            guard let self else { return }
            self.turnStartPending = false
            guard !self.closed else { return }
            self.prefetchAround()
            if self.deps.external?.connected == true { self.publishExternal() }
        }
    }

    /// About one frame at 60 Hz (`scheduleTurnStartEffects`).
    nonisolated static let turnStartDelay: Duration = .milliseconds(16)

    private func setChromeVisible(_ visible: Bool) {
        guard chromeVisible != visible else { return }
        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible = visible }
    }

    private func announceChapter(_ name: String) {
        bannerTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { chapterBanner = name }
        if prefs.haptics { selectionFeedback.selectionChanged() }
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.bannerDuration)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.chapterBanner = nil }
        }
    }

    private func edgeHaptic() {
        if prefs.haptics { edgeFeedback.impactOccurred() }
    }

    // MARK: - Engine callbacks

    /// The finger dragged the strip past the midpoint to spread `s`.
    func engineDidChangeSpread(_ s: Int, userInitiated: Bool) {
        guard let work, loadState == .ready, s != currentSpread,
              let first = work.spreads[safe: s]?.first else { return }
        let entry: StripEntry = s > currentSpread ? .top : .last
        let previousPage = currentIdx
        if previousPage != first { clearStripDepth(forPage: previousPage, in: work) }
        applyPosition(spread: s, page: first, in: work, hidesChrome: userInitiated)
        if previousPage != first { enterStripPage(first, entry: entry, in: work) }
        scheduleTurnStartEffects()
    }

    /// The strip came to rest on `s` (end of a swipe or an animated turn).
    func engineDidSettle(on s: Int) {
        guard let work, loadState == .ready,
              let first = work.spreads[safe: s]?.first else { return }
        if s != currentSpread {
            let entry: StripEntry = s > currentSpread ? .top : .last
            let previousPage = currentIdx
            if previousPage != first { clearStripDepth(forPage: previousPage, in: work) }
            applyPosition(spread: s, page: first, in: work, hidesChrome: true)
            if previousPage != first { enterStripPage(first, entry: entry, in: work) }
        }
        landed()
    }

    func engineZoomChanged(_ zoomed: Bool) {
        guard isZoomed != zoomed else { return }
        isZoomed = zoomed
    }

    /// A page decoded and its real aspect ratio is known.
    /// `laidOutAs` is the ratio the engine's cell for the page was laid out
    /// with. It must come from the cell: the decode has already written its
    /// own ratio to the aspect-ratio store, so the store would always agree.
    func pageDidLoad(_ idx: Int, aspectRatio ar: CGFloat, laidOutAs: CGFloat? = nil,
                     pixelSize: CGSize? = nil) {
        guard ar.isFinite, ar > 0 else { return }
        let wasLong = isLongStripPage(idx)
        if let pixelSize, pixelSize.width > 0, pixelSize.height > 0,
           let page = work?.images[safe: idx], !page.isSpacer {
            setKnownSize(pixelSize, folder: page.folder, name: page.name)
        }
        let nowLong = isLongStripPage(idx)
        if nowLong {
            // A long strip's ratio is known for this page, but never becomes
            // the provisional ratio of its neighbours (C1).
            if pageAR[idx] != ar { pageAR[idx] = ar }
            if !wasLong {
                refreshLongLayout(geometryChanged: true)
            }
            return
        }
        // The shape the layout used for this page (server sizes, an
        // earlier decode, or the `lastAR` guess).
        let laidOut = laidOutAs ?? aspectRatio(ofPage: idx)
        let lastChanged = lastAR != ar
        if lastChanged { lastAR = ar }
        let firstMeasured = pageAR[idx] == nil
        if pageAR[idx] != ar { pageAR[idx] = ar }
        // A page whose shape was already known lands exactly where it was
        // laid out: no relayout for it. A new `lastAR` still re-fits the
        // pages that are still guessed.
        let pageMoved = abs(laidOut - ar) > ar * Self.ratioTolerance
        guard pageMoved || lastChanged else {
            // The peek strip is fitted to the current page only once the
            // page's own shape is known, also when the guess was right.
            if firstMeasured, work?.spreads[safe: currentSpread]?.contains(idx) == true {
                engine?.pageGeometryChanged()
            }
            return
        }
        engine?.pageGeometryChanged()
        publishExternal()
    }

    // MARK: - Landing side effects

    /// Effects of coming to rest on the current position: save (debounced),
    /// warm the neighbourhood, update the external display.
    private func landed() {
        guard !closed else { return }
        landings &+= 1
        scheduleSave()
        prefetchAround()
        publishExternal()
        // Entering a chapter asks for the next one's page sizes and facts.
        requestPageSizes()
        requestBookFacts()
    }

    /// A `scheduleTurnStartEffects` hop is queued.
    @ObservationIgnored private var turnStartPending = false
    /// Counts `landed()` (`move` tells whether `scroll` already settled).
    @ObservationIgnored private var landings = 0

    private func prefetchAround() {
        guard !closed, work != nil else { return }
        if let g = currentStripGeometry {
            let requests = heldStripSlices(forPage: currentIdx, position: stripPosition,
                                           geometry: g)
                .compactMap { stripRequest(for: $0) }
            submitPrefetch(requests)
            return
        }
        submitPrefetch(prefetchPages.compactMap { pageRequest($0) })
    }

    private func submitPrefetch(_ requests: [ImageRequest]) {
        let pipeline = deps.pipeline
        let previous = prefetchTask
        prefetchTask = Task {
            await previous?.value
            await pipeline.prefetch(requests)
        }
    }

    /// Snapshot for the external display (same structure as before). Pages
    /// near the current spread carry their recorded ratios even before
    /// they were displayed here, so the projection fits them right.
    private func publishExternal() {
        guard !closed, loadState == .ready, let external = deps.external,
              let work else { return }
        var ratios = pageAR
        for idx in prefetchPages where ratios[idx] == nil {
            if let url = pageURL(idx), let ar = deps.pipeline.aspectRatio(for: url),
               ar.isFinite, ar > 0 {
                ratios[idx] = ar
            }
        }
        let api = deps.api
        let original = deps.originalImages
        let projectedDepth: Double? = currentStripGeometry != nil ? stripDepth : nil
        external.updatePresentation(.init(
            work: work, currentIdx: currentIdx, pageAR: ratios, lastAR: lastAR,
            spreadOffset: spreadOffset, landscapeSpread: prefs.landscapeSpread,
            urlFor: { page in
                api?.pageURL(folder: page.folder, name: page.name, original: original)
            },
            direction: prefs.direction,
            landscapePeek: prefs.landscapePeek,
            stripDepth: projectedDepth))
    }

    // MARK: - Progress

    /// Saves `saveDelay` after the first request of a burst. An armed save
    /// reads `currentIdx` when it fires, so a further turn or the landing
    /// must not push it back: re-arming made a burst of turns save only
    /// after its end, and a turn only after tap + settle + the delay.
    private func scheduleSave() {
        // Closed: `close` made the last save; a turn reaching a closing
        // reader (a key during the dismissal) must not write after it.
        guard !closed, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveNow()
        }
    }

    /// Same keys and meaning as the previous reader: a multi-chapter work
    /// saves the chapter's leaf path with the chapter-local page; a single
    /// chapter saves the opened path with the page index.
    private func saveNow() {
        guard loadState == .ready, let work, !work.images.isEmpty else { return }
        // The spread's last page, so a final two-page spread counts as read
        // to the end (`ReadingProgressMath`). The saved page is unchanged:
        // `currentIdx`, the page to resume on (a spread's first page after
        // a turn).
        let lastOnScreen = work.spreads[safe: work.spreadOf(currentIdx)]?.max() ?? currentIdx
        guard let position = position(in: work), !isUnmoved(at: position) else { return }
        if work.isCrossChapter {
            let info = work.chapterInfo(at: currentIdx)
            guard let chapter = work.chapters[safe: info.chapterIdx] else { return }
            let last = work.chapterInfo(at: lastOnScreen)
            deps.progress.record(path: chapter.fullPath, page: info.localIdx,
                                 total: chapter.images.count, title: chapter.name,
                                 lastVisible: last.chapterIdx == info.chapterIdx
                                     ? last.localIdx : info.localIdx)
        } else {
            deps.progress.record(path: path, page: currentIdx, total: work.realCount,
                                 title: BrowseModel.splitDisplayName(path).leaf,
                                 lastVisible: max(lastOnScreen, currentIdx))
        }
        notePosition(position)
    }

    /// Where this reader is, as `saveNow` names it.
    private struct Position: Equatable {
        var path: String
        var page: Int
    }

    /// The position the reader opened at or last saved, and the stored
    /// entry's time then. `regrouped`: a layout change alone has moved it
    /// to the first page of its spread since, so it is not the saved page.
    @ObservationIgnored
    private var noted: (position: Position, storedAt: Int?, regrouped: Bool)?

    private func position(in work: ReaderWork) -> Position? {
        guard work.isCrossChapter else { return Position(path: path, page: currentIdx) }
        let info = work.chapterInfo(at: currentIdx)
        return work.chapters[safe: info.chapterIdx].map {
            Position(path: $0.fullPath, page: info.localIdx)
        }
    }

    private func notePosition(_ position: Position) {
        noted = (position, deps.progress.entries[position.path]?.ts, false)
    }

    /// The reader has not moved since `noted`, and saving would still write
    /// a new position: over another device's newer one that the sync brought
    /// meanwhile, or — after a rotation — over a stored page one further on.
    /// The page that merely stayed open must not become the newest.
    private func isUnmoved(at position: Position) -> Bool {
        guard let noted, noted.position == position else { return false }
        let storedAt = deps.progress.entries[position.path]?.ts
        return storedAt != noted.storedAt || (noted.regrouped && storedAt != nil)
    }

    // MARK: - Lifecycle

    /// The reader came on screen: keep the display awake if asked to.
    func activate() {
        guard !closed, idleTimerBefore == nil else { return }
        idleTimerBefore = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = prefs.keepScreenOn
    }

    /// Save now and push the pending position (scene going inactive).
    /// Closed: `close` made the last save; a scene change before the
    /// reader leaves the screen must not save a turn that reached it after.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        if !closed { saveNow() }
        deps.progress.sync?.flush()
    }

    /// Final save, end the external projection, restore the idle timer and
    /// release the prefetch window. Idempotent.
    func close() {
        guard !closed else { return }
        PerfMonitor.shared?.readerClosed()
        flush()
        closed = true
        loadGeneration += 1
        bannerTask?.cancel()
        for task in sizeTasks { task.cancel() }
        sizeTasks = []
        for task in factsTasks { task.cancel() }
        factsTasks = []
        deps.facts?.close()
        deps.external?.endPresentation()
        if let before = idleTimerBefore {
            UIApplication.shared.isIdleTimerDisabled = before
            idleTimerBefore = nil
        }
        submitPrefetch([])
    }
}

extension ImagesResponse {
    /// Every page has a size. A partial answer (a cold folder the server
    /// was still measuring, or pages it cannot measure) is worth one more
    /// ask; a missing key (archives, PDF, an older server) is too, and is
    /// then left alone.
    var hasCompleteSizes: Bool {
        guard let sizes, sizes.count == images.count else { return false }
        return !sizes.contains(nil)
    }
}
