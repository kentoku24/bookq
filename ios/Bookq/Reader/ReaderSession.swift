import BookqCore
import Combine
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
    /// Spreads were regrouped or re-ordered (mode, pairs, direction,
    /// load): rebuild the strip and show `spread` without animation.
    func reloadLayout(scrollTo spread: Int)
    func scroll(to spread: Int, animated: Bool)
    func resetZoom(animated: Bool)
    /// A page's real aspect ratio became known: re-fit the materialized
    /// spreads while keeping the current one in place.
    func pageGeometryChanged()
    /// The page being read is a long strip: bring `offset` (points from its
    /// top) to the top of the screen. The session is already there.
    func scrollStrip(to offset: CGFloat, animated: Bool)
    /// A finger, a turn or a zoom has the strip of spreads: regrouping it
    /// now would tear it away. A settle follows (`engineDidSettle`).
    var isMoving: Bool { get }
    /// Something slides before the reader's eyes, and every frame counts. A
    /// zoomed page does not, unless it is pushed about.
    var isSliding: Bool { get }
    /// A finger has the strip of spreads, and may still take it back.
    var isStripHeld: Bool { get }
    /// A finger has the long page being read, or it glides on or slides to
    /// its next step. Its rest follows (`stripRested`).
    var isLongStripMoving: Bool { get }
    /// More previews are ready (`ReaderSession.previewImage(ofPage:)`).
    func previewsChanged()
    /// The pages on screen are neither shown nor failed yet. The engine
    /// calls `ReaderSession.pagesOnScreenChanged()` whenever this may have
    /// changed.
    var isLoadingPagesOnScreen: Bool { get }
    /// The place of page `idx` says that it could not be loaded.
    func tellsFailure(ofPage idx: Int) -> Bool
    /// The reader closes: nobody gets to see the pages beside the ones on
    /// screen.
    func stopLoadingOtherPages()
}

extension ReaderEngine {
    func scrollStrip(to offset: CGFloat, animated: Bool) {}
    var isMoving: Bool { false }
    var isSliding: Bool { isMoving }
    var isStripHeld: Bool { false }
    var isLongStripMoving: Bool { false }
    func previewsChanged() {}
    var isLoadingPagesOnScreen: Bool { false }
    func tellsFailure(ofPage idx: Int) -> Bool { false }
    func stopLoadingOtherPages() {}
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
        /// Of the device's screen, 0…1; read again whenever the screen
        /// says that it changed.
        var brightness: @MainActor () -> Double = { UIScreen.main.brightness }
        /// nil = nobody watches whether the reader falls asleep (tests).
        var vigil: Vigil?
        /// nil = no facts about the pages, and no previews (tests).
        var bookFacts: BookFactsStore?
        var previews: PreviewStore?
        var stripDepths: StripDepthStore?
        /// Whether a leaf may be offered (`LibraryStore.canOffer`).
        var canOffer: @MainActor (String) -> Bool = { _ in true }
        /// Whether `canOffer` knows of everything that is hidden by now
        /// (`VisibilityStore.isCurrent`).
        var knowsHidden: @MainActor () -> Bool = { true }
        /// Work and volume of a leaf (`WorkTitle.full`).
        var fullTitle: @MainActor (String) -> String = { WorkTitle.lastComponent($0) }
        /// Opens another book in this reader's place; false when it did not.
        var openBook: @MainActor (ReaderHop) -> Bool = { _ in false }
        /// nil = nothing is noted (tests).
        var notes: ReaderNotesStore? = nil
        /// The volumes to read on through from a path
        /// (`LibraryStore.readingOrder`). nil = `tree` as it is, with nothing
        /// broken or hidden (tests).
        var readingOrder: @MainActor (String) -> ReadingOrder? = { _ in nil }
        /// Told the volume being read, time and again.
        var reads: @MainActor (String) -> Void = { _ in }
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        /// What `saveDelay` is waited for with.
        var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        /// What the app has to say while the reader covers its toast.
        var notices: AnyPublisher<AppModel.Notice, Never> = Empty().eraseToAnyPublisher()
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
    /// How long a book has to lie still for the shelf under it to be brought
    /// up to date.
    nonisolated static let shelfDelay: Duration = .seconds(2)
    /// How long a page has to lie still for the system's bars to go. Longer
    /// than quick turns rest in between.
    nonisolated static let barsDelay: Duration = .milliseconds(200)
    /// The chapter banner stays longer when it also says which volumes were
    /// passed over.
    nonisolated static func bannerDuration(skipping volumes: Int) -> Duration {
        volumes == 0 ? .milliseconds(1500) : .seconds(4)
    }
    /// A downloaded work never waits longer than this for a fresh listing
    /// before opening from the one kept with it.
    nonisolated static let offlineListingCap: Duration = .seconds(4)
    /// Ceiling on the listing wait for a partly downloaded chapter opened
    /// online (see `listing(forLeaf:)`).
    nonisolated static let partialListingCap: Duration = .seconds(15)
    /// Two aspect ratios this close (relative) are the same page shape:
    /// header sizes and a downsampled decode differ only by rounding.
    nonisolated static let ratioTolerance: CGFloat = 0.002
    /// The boxes whole pages are decoded for are rounded up to this many
    /// pixels, so that a slightly different layout reuses the bitmap.
    nonisolated static let decodeQuantum = 128
    /// `/thumb` widths the server caches.
    nonisolated static let thumbnailWidths = [200, 400, 800]

    // MARK: Identity

    let path: String
    let prefs: ReaderPreferences
    /// Ignore the saved position and open the clicked chapter at page 0
    /// (「最初から読む」).
    let startFromBeginning: Bool
    /// Page to open the clicked chapter at instead of the saved one (the
    /// way back from another book).
    private let startPage: Int?
    @ObservationIgnored let deps: Dependencies
    /// Facts and previews of the chapters this reader has opened.
    @ObservationIgnored let volumes: ReaderVolumes

    // MARK: Reading state

    private(set) var loadState: LoadState = .loading
    private(set) var work: ReaderWork?
    /// Global page index being read — the first page of the current
    /// spread after any turn, or the exact page a jump landed on.
    private(set) var currentIdx = 0
    /// Spread being read. A tap moves it at once (the engine catches up),
    /// so rapid taps each advance one spread from here.
    private(set) var currentSpread = 0
    /// The spread last come to rest on or turned to, and the page there. A
    /// finger still on the strip can have `currentSpread` elsewhere.
    @ObservationIgnored private var restingSpread = 0
    @ObservationIgnored private(set) var restingIdx = 0
    /// A finger took hold of the strip, which has not landed since.
    @ObservationIgnored private var isInHand = false
    /// The page the reader turned from into the chapter it rests in. nil once
    /// it has turned a page there or was led there by a jump: until then it
    /// has only looked in.
    @ObservationIgnored private var enteredFrom: Int?
    /// Nobody has read the page on screen yet: it was jumped to, or it is the
    /// one the book opened at and news from another device leads off it.
    @ObservationIgnored private var isPassingBy = false
    private(set) var viewport: CGSize = .zero
    private(set) var isZoomed = false
    /// Chapter name shown for a moment after a turn crosses into it, or a
    /// notice of the app.
    private(set) var chapterBanner: String?
    /// Which way the last page turn went: the prefetch window leans that
    /// way, so paging back through a book keeps the pages before it warm.
    /// A jump (overview, scrubber, chapter keys) reads on forward again.
    @ObservationIgnored private(set) var prefetchHeading: PrefetchPlan.Heading = .forward
    /// Shown on open (UI tests rely on it), hidden by the first page turn.
    var chromeVisible = true {
        didSet {
            if chromeVisible, !oldValue { openDrawer = nil }
            followBars()
        }
    }
    /// The status bar and the home indicator: they come with the chrome and
    /// go with it, or once the page lies still (`followBars`).
    private(set) var barsVisible = true
    /// What is open inside the panel. A chrome shown again starts closed.
    private(set) var openDrawer: ReaderDrawer?
    var overviewPresented = false
    var settingsPresented = false
    @ObservationIgnored weak var engine: (any ReaderEngine)?
    let offers = ReaderOffers()
    private let end = ReaderEnd()

    /// Measured aspect ratios by global page index. Observable so the
    /// overview re-fits cells as pages arrive.
    private(set) var pageAR: [Int: CGFloat] = [:]
    /// Web `lastAR`: the most recent measurement, assumed for pages that
    /// have none yet so an unmeasured spread looks like its neighbours.
    private(set) var lastAR: CGFloat = ReaderSession.defaultAspectRatio
    /// Colour of the paper right now: the setting, and for the automatic
    /// one the brightness of the screen.
    private(set) var tone: Tone

    /// Bumped when previews became ready; read by whoever shows them.
    private(set) var previewRevision = 0

    /// Pages read downwards, and how far down the reader is
    /// (`ReaderSession+LongStrips`).
    @ObservationIgnored let strips = LongStripReading()
    /// What is known about how the pages pair up (`ReaderSession+Pairs`).
    /// `work` has it as of its last regrouping.
    @ObservationIgnored var evidence = PairEvidence()
    @ObservationIgnored private var noteChanges: AnyCancellable?
    /// What the pages lose of their margins (`ReaderSession+Trim`).
    @ObservationIgnored let trims: PageTrims
    @ObservationIgnored private var externalSize: AnyCancellable?

    // MARK: Internals

    /// Held while the pages on screen load: no other page is asked for.
    @ObservationIgnored private var pageHold: ImagePipeline.PageHold?
    @ObservationIgnored private(set) var displayScale: CGFloat = 2
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private(set) var hasStartedLoading = false
    @ObservationIgnored private(set) var closed = false
    @ObservationIgnored private var brightnessObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let prints = PaperPrints()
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
    /// An external display came or went.
    @ObservationIgnored private var display: AnyCancellable?
    /// In-flight size requests, cancelled on close.
    @ObservationIgnored private var sizeTasks: [Task<Void, Never>] = []
    /// Whose positions this reader reads and saves (`saveNow`).
    @ObservationIgnored private let progressScope: String
    @ObservationIgnored private let notesScope: String?
    @ObservationIgnored private let selectionFeedback: UISelectionFeedbackGenerator
    @ObservationIgnored private let edgeFeedback: UIImpactFeedbackGenerator

    init(path: String, deps: Dependencies, prefs: ReaderPreferences,
         startFromBeginning: Bool = false, hop: ReaderHop? = nil) {
        self.path = path
        self.deps = deps
        self.prefs = prefs
        self.startFromBeginning = startFromBeginning
        tone = Tone(prefs.paper, brightness: deps.brightness())
        startPage = hop?.page
        progressScope = deps.progress.lastScope
        notesScope = deps.notes?.scope
        selectionFeedback = UISelectionFeedbackGenerator()
        edgeFeedback = UIImpactFeedbackGenerator(style: .light)
        volumes = ReaderVolumes(facts: deps.bookFacts, previews: deps.previews,
                                offline: deps.offline)
        trims = PageTrims(isOn: prefs.trimsMargins)
        strips.cut = { [weak self] in self?.cut(ofPage: $0) }
        volumes.onFacts = { [weak self] in self?.adoptFacts($0) }
        volumes.onPreviews = { [weak self] in
            guard let self, !self.closed else { return }
            self.previewRevision &+= 1
            self.engine?.previewsChanged()
        }
        if let back = hop?.back, deps.canOffer(back.path) {
            offers.setBack(back, name: deps.fullTitle(back.path))
        }
        news = deps.progress.adopted.sink { [weak self] in self?.heard($0) }
        noteChanges = deps.notes?.changes.sink { [weak self] in self?.notesChanged($0) }
        // A turn later: `$connected` speaks before the store holds the value.
        display = deps.external?.$connected.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.prefetchAround() }
        notices = deps.notices.sink { [weak self] in
            self?.showBanner($0.text, for: $0.duration)
        }
    }

    // MARK: - Derived state

    var pageMode: ReaderPageMode {
        Self.pageMode(for: viewport, landscapeSpread: prefs.landscapeSpread)
    }

    /// `viewport.width >= viewport.height`; an unknown (zero) viewport is
    /// not landscape, matching `pageMode`.
    var isLandscape: Bool { viewport.width > 0 && viewport.width >= viewport.height }

    var pipeline: ImagePipeline { deps.pipeline }

    /// nil once they are another account's: a reader still on its way off the
    /// screen must not write into them.
    var notes: ReaderNotesStore? {
        deps.notes.flatMap { $0.scope == notesScope ? $0 : nil }
    }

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

    /// "Next" was pressed on the last spread: the end face is up.
    var endReached: Bool { end.words != nil }
    /// What the end face says.
    var ending: ReadingOrder.Ending? { end.words }
    /// Turned on from the end face: the reader is to close.
    var wantsToClose: Bool { end.isPassed }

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
        if let ar = pageAR[idx] ?? strips.ratios[idx] { return ar }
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
        guard let url = pageURL(idx), let target = pageTarget(idx) else { return nil }
        return ImageRequest(url: url, target: target, tone: tone)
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

    /// The page's preview on the paper, when it is ready. The page list and
    /// the scrubber tell which ones they show (`thumbnailAppeared`); those
    /// around the page being read are prepared as it moves.
    func previewImage(ofPage idx: Int) -> UIImage? {
        plainPreview(ofPage: idx).map(onPaper)
    }

    /// A preview (`plainPreview`) in the colours of the paper.
    func onPaper(_ preview: UIImage) -> UIImage {
        prints.print(of: preview, on: tone)
    }

    /// The preview as the server made it: on white.
    func plainPreview(ofPage idx: Int) -> UIImage? {
        _ = previewRevision
        guard let page = work?.images[safe: idx], !page.isSpacer else { return nil }
        return deps.previews?.image(ofLeaf: page.folder, name: page.name)
    }

    func thumbnailAppeared(ofPage idx: Int) {
        previewPage(idx).map { deps.previews?.show($0) }
    }

    /// Balances one `thumbnailAppeared`.
    func thumbnailDisappeared(ofPage idx: Int) {
        previewPage(idx).map { deps.previews?.hide($0) }
    }

    private func previewPage(_ idx: Int) -> PreviewStore.Page? {
        guard let page = work?.images[safe: idx], !page.isSpacer else { return nil }
        return PreviewStore.Page(leaf: page.folder, name: page.name)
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

    // MARK: - Loading

    /// Builds the work: chapters from the reading order, empty ones filled
    /// from `/api/v1/images` (falling back to the downloaded page names),
    /// assembled for the current mode, opened at the saved position.
    func load(viewport size: CGSize) async {
        hasStartedLoading = true
        loadGeneration += 1
        let generation = loadGeneration
        if size.width > 0, size.height > 0 { viewport = size }
        loadState = .loading
        pageHold = nil
        guard let api = deps.api else {
            loadState = .failed("未接続")
            return
        }
        var chapters = order.chapters
        deps.pipeline.reopenPages(under: chapters.map {
            api.pageURL(folder: $0.fullPath, name: "", original: deps.originalImages)
        })
        let ratioGeneration = deps.pipeline.aspectRatioGeneration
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

        strips.reset()
        strips.screen = viewport
        evidence = PairEvidence(direction: prefs.direction)
        var assembled = ReaderWork.assemble(clickedPath: path, chapters: chapters,
                                            pageMode: pageMode)
        guard !assembled.spreads.isEmpty else {
            work = assembled
            loadState = .empty
            return
        }
        let start = startIndex(in: assembled)
        // Before the first layout: page sizes, gutters and pairs kept from an
        // earlier reading shape it.
        if let page = assembled.images[safe: start] { volumes.read(page.folder) }
        findShapes(in: assembled, near: start)
        evidence.pins = pins(in: assembled)
        assembled = regrouped(assembled)
        strips.open(at: start, place: keptPlace(ofPage: start, in: assembled))
        work = assembled
        currentIdx = start
        currentSpread = clampedSpread(assembled.spreadOf(start), in: assembled)
        restingSpread = currentSpread
        restingIdx = currentIdx
        enteredFrom = nil
        isPassingBy = false
        end.leave()
        loadState = .ready
        // Unless 「戻る」 led to this very page, which is saved at once. One the
        // book has lost since is no choice of its first page.
        if let position = position(at: start, in: assembled) {
            if position.page == startPage { scheduleSave() } else { notePosition(position) }
            noted?.startsOver = startFromBeginning
        }
        engine?.reloadLayout(scrollTo: currentSpread)
        followExternalSize()
        pagesOnScreenChanged()
        prefetchAround()
        publishExternal()
        // The opened chapter counts as entered: its retry waits for a
        // later entry, not for this very call.
        sizeChapter = assembled.chapterInfo(at: start).chapterIdx
        requestPageSizes()
        let missed = heardWhileLoading
        heardWhileLoading = []
        heard(missed)
    }

    /// As the library has it now: which volumes are broken may come out only
    /// while the book is open.
    private var order: ReadingOrder {
        deps.readingOrder(path) ?? ReadingOrder(for: path, in: deps.tree)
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
            start = work.resumeGlobalIndex(chapterIdx: clicked,
                                           localIdx: startPage ?? saved?.page ?? 0)
        }
        // A page-less chapter resolves to a spacer or past the end; open
        // the first readable page instead.
        if let page = work.images[safe: start], !page.isSpacer { return start }
        return work.spreads.first?.first ?? 0
    }

    /// The leaf's listing, and whether the server sent it (false: the one
    /// kept with the download stood in after it failed, timed out or came
    /// without a page).
    private func listing(forLeaf leaf: String,
                         api: BookqAPI) async throws -> (ImagesResponse, fromServer: Bool) {
        // Behind the screen the caps below would run out without a question
        // asked, and the pages that are not here be missing without need.
        try await api.mayAsk()
        let kept = deps.offline.keptListing(of: leaf)
        // The short cap holds only when the saved pages are the whole
        // chapter, or the device is offline. A partial download opened
        // online waits for the real listing: its other pages can be read
        // only while the server answers. It still has a ceiling
        // (`partialListingCap`): a network that died before the status
        // noticed would otherwise hold the open for the request's own 60 s
        // timeout before the saved pages could be read.
        let cap: Duration? = kept == nil ? nil
            : (deps.offline.isFullyDownloaded(leaf: leaf) || !deps.offline.onlineProvider())
                ? Self.offlineListingCap : Self.partialListingCap
        do {
            let listing = if let cap {
                try await Self.cappedListing(leaf, api: api, cap: cap)
            } else {
                try await api.imageListing(folder: leaf)
            }
            // The server lists a damaged file without pages. What is not here
            // of it will never come: only a whole copy is a book.
            if listing.images.isEmpty, let names = deps.offline.wholeCopy(of: leaf) {
                return (ImagesResponse(folder: leaf, images: names, sizes: nil), false)
            }
            return (listing, true)
        } catch APIError.status(404) where Self.isArchiveLeaf(leaf)
                    && deps.offline.wholeCopy(of: leaf) == nil {
            // What it says of a folder inside a damaged archive.
            throw APIError.status(404)
        } catch {
            // Re-read: a download may have completed while we waited.
            if let names = deps.offline.keptListing(of: leaf) ?? kept {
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
                self.findShapes(ofLeaf: leaf)
                self.regroup()
                self.engine?.pageGeometryChanged()
                // The pages near are asked for in their own shape now.
                self.prefetchAround()
                self.publishExternal()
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
        var learned = false
        for (name, size) in zip(listing.images, sizes) {
            guard let size, size.w > 0, size.h > 0 else { continue }
            let url = api.pageURL(folder: leaf, name: name, original: deps.originalImages)
            let ratio = CGFloat(size.w) / CGFloat(size.h)
            if let known = deps.pipeline.aspectRatio(for: url),
               abs(known - ratio) <= ratio * Self.ratioTolerance { continue }
            deps.pipeline.recordPixelSize(CGSize(width: size.w, height: size.h), for: url,
                                          generation: ratioGeneration)
            learned = true
        }
        return learned
    }

    /// The chapter's facts name the size of every page the server could
    /// read. With them a page's frame — and so its preview — is where the
    /// page itself will be. A ratio already known came from the page's own
    /// bytes and stays.
    private func adoptFacts(_ facts: LeafFacts) {
        guard !closed, let api = deps.api else { return }
        let pipeline = deps.pipeline
        let generation = pipeline.aspectRatioGeneration
        var learned = false
        for page in facts.book.pages[facts.range] where page.width > 0 && page.height > 0 {
            let url = api.pageURL(folder: facts.leaf, name: page.name,
                                  original: deps.originalImages)
            guard pipeline.aspectRatio(for: url) == nil else { continue }
            pipeline.recordPixelSize(CGSize(width: page.width, height: page.height), for: url,
                                     generation: generation)
            learned = true
        }
        trims.learn(facts)
        guard loadState == .ready, let work else {
            // Nobody has seen a page yet.
            adoptMargins()
            return
        }
        learnFromFacts(in: work, around: currentIdx)
        guard learned || isLayoutWaiting else { return }
        // Not from here: this also runs while the engine lays out.
        let load = loadGeneration
        Task { [weak self] in
            guard let self, self.isLive(load) else { return }
            guard !self.regroup(), learned else { return }
            self.engine?.pageGeometryChanged()
            self.prefetchAround()
            self.publishExternal()
        }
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
        dropStripPieces()
        viewport = size
        strips.screen = size
        guard let work, loadState == .ready else { return }
        if pageMode != work.pageMode {
            applyLayoutMode()
        } else {
            // Laid out for this size, which the engine may have seen first.
            engine?.pageGeometryChanged()
            // Same grouping, other pictures: warm the new size.
            prefetchAround()
        }
    }

    /// The screen's scale feeds the decode box. Set by ReaderScreen from
    /// the SwiftUI environment.
    func setDisplayScale(_ scale: CGFloat) {
        guard scale > 0, scale.isFinite, scale != displayScale else { return }
        dropStripPieces()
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

    /// The switch in this reader. Direction lives in preferences
    /// (`applyDirection` also flips the tap side); the strip is rebuilt
    /// because spread 0 changes ends, and the pages pair up anew because
    /// left-hand ones come first now, or last.
    func setDirection(_ direction: ReadingDirection) {
        prefs.applyDirection(direction)
        evidence.direction = direction
        regroup(atOnce: true)
    }

    /// The setting changed, here or in another window, which is no reason to
    /// tear a turn or a zoom away from who reads in this one.
    func followDirection() {
        evidence.direction = prefs.direction
        regroup()
    }

    /// The direction the pages on screen lie in: the setting as of the last
    /// regrouping. Whatever has to agree with them goes by this.
    var direction: ReadingDirection {
        guard loadState == .ready, let work else { return prefs.direction }
        return work.evidence.direction
    }

    func setLandscapePeek(_ on: Bool) {
        prefs.landscapePeek = on
        guard loadState == .ready else { return }
        engine?.reloadLayout(scrollTo: currentSpread)
        prefetchAround()
        publishExternal()
    }

    func toggleDrawer(_ drawer: ReaderDrawer) {
        openDrawer = openDrawer == drawer ? nil : drawer
    }

    func setBackground(_ background: ReaderBackground) {
        prefs.background = background
    }

    /// Scheme of the chrome and of the status bar over the pages.
    var chromeColorScheme: ColorScheme { prefs.background.chromeColorScheme(on: tone) }

    func setPaper(_ paper: ReaderPaper) {
        prefs.paper = paper
        followPaper()
    }

    func setShade(_ shade: Double) {
        prefs.shade = Shade.clamped(shade)
    }

    /// The setting or the brightness changed: the pages on screen are asked
    /// for again on the new paper, each keeping its old bitmap until then.
    func followPaper() {
        let now = Tone(prefs.paper, brightness: deps.brightness())
        guard now != tone else { return }
        dropStripPieces()
        tone = now
        guard loadState == .ready, !closed else { return }
        engine?.pageGeometryChanged()
        prefetchAround()
    }

    /// Re-groups spreads for the current mode around the page being read:
    /// entering spread mode shows the pair it is in, from that pair's first
    /// page on; leaving it, that first page.
    private func applyLayoutMode() {
        guard let old = work, loadState == .ready else { return }
        let rebuilt = regrouped(old, mode: pageMode)
        // There is nothing to pair up on single pages.
        if rebuilt.pageMode != .spread, openDrawer == .pairs { openDrawer = nil }
        var page = currentIdx
        if rebuilt.pageMode != old.pageMode {
            let pair = rebuilt.pageMode == .spread ? rebuilt : old
            page = pair.spreads[safe: pair.spreadOf(currentIdx)]?.first ?? page
        }
        show(rebuilt, at: page)
        guard rebuilt.spreads != old.spreads || rebuilt.pageMode != old.pageMode
                || rebuilt.longStrips != old.longStrips
                || rebuilt.evidence.direction != old.evidence.direction else {
            // The device's grouping did not change (portrait keeps single
            // pages), but the external display groups by the settings with
            // its own orientation: it still needs them.
            publishExternal()
            return
        }
        engine?.reloadLayout(scrollTo: currentSpread)
        landed()
    }

    /// Puts the pages of the work into the groups of `rebuilt`, with `page`
    /// on screen. The same page under another number is no turn, and the
    /// first page of its pair is where this reader has been all along: it is
    /// not a new position either. `isChosen`: the reader picked that pair.
    private func show(_ rebuilt: ReaderWork, at page: Int, isChosen: Bool = false) {
        rest()
        let unmoved = noted != nil
            && work.flatMap { position(at: currentIdx, in: $0) } == noted?.position
        if page != currentIdx {
            currentIdx = page
            strips.turn(to: page, place: .start)
        }
        work = rebuilt
        if unmoved, let position = position(at: page, in: rebuilt),
           isChosen || position != noted?.position {
            noted?.position = position
            noted?.regrouped = true
            if isChosen { noted?.chosenAt = deps.progress.entries[position.path]?.ts }
        }
        currentSpread = clampedSpread(rebuilt.spreadOf(page), in: rebuilt)
        restingSpread = currentSpread
        restingIdx = currentIdx
    }

    private static func pageMode(for viewport: CGSize, landscapeSpread: Bool) -> ReaderPageMode {
        // Before the first layout there is no orientation to speak of.
        guard viewport.width > 0, viewport.height > 0 else { return .single }
        return ReaderWork.pageMode(for: viewport, landscapeSpread: landscapeSpread)
    }

    private func clampedSpread(_ s: Int, in work: ReaderWork) -> Int {
        min(max(s, 0), max(work.spreads.count - 1, 0))
    }

    /// `work` with its pages grouped by all that is known about them now.
    private func regrouped(_ work: ReaderWork, mode: ReaderPageMode? = nil) -> ReaderWork {
        work.regrouped(mode: mode, longStrips: strips.pages, evidence: evidence)
    }

    /// Shows all at once what `isLayoutWaiting` for: groups the spreads anew
    /// around the page being read, or around `page`, the first of a pair that
    /// the reader chose, and has the pages lose their margins as is known now.
    /// Under a finger, a running turn or step and while zoomed that waits for
    /// the end of it, unless it has to be `atOnce`: the reader asked for it.
    /// Whether it was done now.
    @discardableResult
    func regroup(around page: Int? = nil, landing: Bool = false, atOnce: Bool = false) -> Bool {
        let isMoving = landing ? engine?.isLongStripMoving : engine?.isMoving
        guard !closed, let old = work, loadState == .ready, isLayoutWaiting,
              atOnce || isMoving != true else { return false }
        adoptMargins()
        let rebuilt = regrouped(old)
        if rebuilt != old {
            show(rebuilt, at: page ?? currentIdx, isChosen: page != nil)
            // A turn still under way ends with the old layout.
            strips.settle()
        }
        if rebuilt.spreads == old.spreads, rebuilt.evidence.direction == old.evidence.direction {
            engine?.pageGeometryChanged()
        } else {
            engine?.reloadLayout(scrollTo: currentSpread)
        }
        // The page being read may have a depth only now.
        keepStripDepth()
        prefetchAround()
        publishExternal()
        return true
    }

    // MARK: - Navigation

    /// One spread forward/back from the session's target spread (not from
    /// wherever an in-flight slide currently is), so rapid taps never lose
    /// a turn. Past the last one comes the end face (`goOn`); at the first
    /// it gives feedback instead of moving. A long strip is first read to its
    /// end, unless `pastStrip`: a sideways swipe turns from anywhere on it.
    func turn(_ intent: TapIntent, pastStrip: Bool = false) {
        // VoiceOver's commands never touch the screen. A step down a long
        // page ends here, too, without a turn, and so do the end face and
        // the way back from it.
        deps.vigil?.touched()
        if regroupBeforeTurn(intent) {
            hideChromeForMove()
            end.leave()
            return
        }
        guard let work, loadState == .ready, !work.spreads.isEmpty else { return }
        if endReached, turnAtEnd(intent, in: work) { return }
        // Opt-in measurement times the turn from here, the input.
        let perfStart = PerfMonitor.shared.map { _ in CACurrentMediaTime() }
        if !pastStrip, stepInStrip(intent) { return }
        let target: Int
        switch intent {
        case .next:
            guard !work.isLastSpread(currentSpread) || goOn(after: work) else { return }
            target = currentSpread + 1
        case .previous:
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
        move(toSpread: target, animated: prefs.pageTurnAnimation, hidesChrome: true)
        if let perfStart {
            PerfMonitor.shared?.turnBegan(toSpread: target, at: perfStart, input: .command)
        }
    }

    /// Past the last spread. Volumes that have come to the shelf since the
    /// book was opened are read on into (true), or the end face comes up.
    private func goOn(after work: ReaderWork) -> Bool {
        guard let last = work.chapters.last?.fullPath else { return false }
        let order = order
        let more = order.chapters(after: last).filter { work.chapterIndex(ofLeaf: $0.fullPath) == nil }
        guard !more.isEmpty else {
            reachEnd(saying: order.ending(after: last))
            return false
        }
        if let api = deps.api {
            deps.pipeline.reopenPages(under: more.map {
                api.pageURL(folder: $0.fullPath, name: "", original: deps.originalImages)
            })
        }
        let grown = work.appending(more)
        findShapes(in: grown, near: currentIdx)
        evidence.pins = pins(in: grown)
        show(regrouped(grown), at: currentIdx)
        engine?.reloadLayout(scrollTo: currentSpread)
        return true
    }

    /// The end face comes up. Turning to it is reading on, but it is no
    /// page: the position stays. The last page may have come up without a
    /// turn, though, and is read only now.
    private func reachEnd(saying words: ReadingOrder.Ending) {
        end.reach(saying: words, at: deps.now())
        engine?.resetZoom(animated: false)
        offers.turned(forward: true)
        setChromeVisible(false)
        bannerTask?.cancel()
        chapterBanner = nil
        edgeHaptic()
        scheduleSave()
    }

    /// A turn with the end face up; false when `intent` is none.
    private func turnAtEnd(_ intent: TapIntent, in work: ReaderWork) -> Bool {
        switch intent {
        case .next:
            end.turnOn(at: deps.now())
            edgeHaptic()
        case .previous:
            guard work.isLastSpread(currentSpread) else {
                // The device was turned meanwhile, or one of the last two
                // pages is a long strip: they are apart now.
                let last = work.spreads.count - 1
                openStrip(at: work.spreads[last][0], place: .end)
                move(toSpread: last, animated: false, hidesChrome: true)
                break
            }
            end.leave()
            offers.turned(forward: false)
            setChromeVisible(false)
            returnToEndOfStrip()
        case .toggleChrome, .resetZoom, .none:
            return false
        }
        return true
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
        openStrip(at: first, place: .start)
        move(toSpread: clampedSpread(work.spreadOf(first), in: work), page: first,
             animated: false, hidesChrome: true, isJump: true)
    }

    /// End key: the current chapter's last spread (web Home/End parity —
    /// the first page of the edge spread).
    func goToChapterEnd() {
        guard let work, loadState == .ready else { return }
        let range = work.chapterSpreadRange(work.chapterInfo(at: currentIdx).chapterIdx)
        guard let last = work.spreads[safe: range.hi]?.first else { return }
        openStrip(at: last, place: .end)
        move(toSpread: range.hi, animated: prefs.pageTurnAnimation, hidesChrome: true,
             isJump: true)
    }

    func toggleChrome() {
        setChromeVisible(!chromeVisible)
    }

    private func move(toSpread s: Int, page: Int? = nil, animated: Bool, hidesChrome: Bool,
                      isJump: Bool = false, isTurn: Bool = true) {
        guard let work, let pages = work.spreads[safe: s], let first = pages.first else { return }
        rest()
        applyPosition(spread: s, page: page ?? first, in: work, hidesChrome: hidesChrome,
                      isJump: isJump, isTurn: isTurn)
        rest(isTurn: isTurn, isJump: isJump)
        // The resume point follows the counter from the turn's start, as the
        // web's snapTo does: waiting for the strip to settle let a process
        // ended mid-turn (a crash, a kill without a scene change) resume
        // one page back.
        scheduleSave()
        if let engine {
            let landingsBefore = landings
            if !animated { strips.settle() }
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
    /// effects: prefetch heading, chrome, end face, chapter banner. A turn
    /// (tap, key, swipe) points the heading the way it went; a jump reads
    /// on forward. `isTurn` false: an offer led there, maybe by itself —
    /// that is no sign of anyone being awake here.
    private func applyPosition(spread s: Int, page idx: Int, in work: ReaderWork,
                               hidesChrome: Bool, isJump: Bool = false, isTurn: Bool = true) {
        let previousChapter = work.chapterInfo(at: currentIdx).chapterIdx
        let chapter = work.chapterInfo(at: idx).chapterIdx
        strips.turn(to: idx, place: !isJump && s < currentSpread ? .end : .start)
        if isJump {
            prefetchHeading = .forward
        } else if let heading = PrefetchPlan.Heading(from: currentSpread, to: s) {
            prefetchHeading = heading
        }
        currentSpread = s
        currentIdx = idx
        if isTurn { deps.vigil?.touched() }
        end.leave()
        if hidesChrome { hideChromeForMove() }
        if work.isCrossChapter, chapter != previousChapter,
           let from = work.chapters[safe: previousChapter], let to = work.chapters[safe: chapter] {
            // Who picks a page from a list has seen what lies between.
            announceChapter(to.name, past: isJump ? []
                : order.skipped(between: from.fullPath, and: to.fullPath))
        }
    }

    /// The reader is where `currentIdx` says: a tap, a key or a jump puts it
    /// there at once, a swipe where it lands — or where it is when the next
    /// move, the next finger or a new layout overtakes it. Until then it is
    /// where it last rested, since a finger can take the strip past the
    /// midpoint and back. `isTurn` false: an offer led there.
    private func rest(isTurn: Bool = true, isJump: Bool = false) {
        defer {
            restingSpread = currentSpread
            restingIdx = currentIdx
        }
        let isElsewhere = currentSpread != restingSpread
        // A jump can cross into the other chapter of one spread, too.
        guard let work, isElsewhere || isInOtherChapter else { return }
        isInHand = false
        if isTurn, isElsewhere { offers.turned(forward: currentSpread > restingSpread) }
        if !isInOtherChapter {
            enteredFrom = nil
        } else {
            saveChaptersLeft(isJump: isJump, in: work)
            enteredFrom = isJump ? nil : restingIdx
            // Armed for the chapter left, a save would come too soon for a
            // look into this one.
            cancelSave()
            scheduleSave()
        }
        isPassingBy = isJump
    }

    /// The page on screen belongs to another chapter than the one rested on.
    private var isInOtherChapter: Bool {
        guard let work else { return false }
        return work.chapterInfo(at: currentIdx).chapterIdx
            != work.chapterInfo(at: restingIdx).chapterIdx
    }

    /// The reader is on its way back out of a chapter that it has only looked
    /// into, or may be: which way a finger goes shows at the midpoint.
    private var isLeavingLook: Bool {
        guard let enteredFrom else { return false }
        guard isInOtherChapter else { return isInHand && currentIdx == restingIdx }
        return (enteredFrom > restingIdx) == (currentIdx > restingIdx)
    }

    /// The move that ends now has led out of a chapter, a long swipe out of
    /// several. An armed save would find the reader in the next one: without
    /// this the page each was left at, often its last, would be lost.
    private func saveChaptersLeft(isJump: Bool, in work: ReaderWork) {
        // One jump after another is looking for a place, and who goes back
        // the way they came has only looked in. Who stayed until the page was
        // saved has also seen what came up beside it since — unless nobody
        // has read here yet, and the reader leaves by itself.
        let isLook = isLeavingLook
        let wasSeen = isChapterSaved && !offers.mayFollow
            && noted?.position == position(at: restingIdx, in: work)
        var pages = [restingIdx]
        if !isJump {
            let step = currentSpread > restingSpread ? 1 : -1
            pages += stride(from: restingSpread + step, to: currentSpread, by: step)
                .compactMap { work.spreads[safe: $0]?.first }
        }
        let chapters = (pages + [currentIdx]).map { work.chapterInfo(at: $0).chapterIdx }
        for (n, page) in pages.enumerated() where chapters[n] != chapters[n + 1] {
            let isRead = chapters[n] != chapters[0] || wasSeen
                || !(isLook || isJump && isPassingBy)
            if isRead, !closed { save(at: page) }
            noted?.hasLeft = true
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

    @ObservationIgnored private var barsTask: Task<Void, Never>?

    /// On an iPad the status bar takes height from everything in the window.
    /// As it goes, the shelf under the book is laid out anew, navigation bar
    /// and all. Done with the chrome, that came in the second frame of the
    /// first turn and took most of it, now and then too much (#766). So the
    /// bars outlive the chrome that a turn or a step takes away, until the
    /// page has lain still for a moment. Otherwise they go with it, and they
    /// always come with it. `landed`: it lies still from here.
    func followBars(landed: Bool = false) {
        guard !closed, barsVisible != chromeVisible || barsTask != nil else { return }
        barsTask?.cancel()
        barsTask = nil
        guard !chromeVisible, landed || isSettingOut else {
            barsVisible = chromeVisible
            return
        }
        barsTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.barsDelay)
                guard !Task.isCancelled, let self else { return }
                if self.engine?.isSliding == true { continue }
                self.barsTask = nil
                withAnimation(.easeInOut(duration: 0.2)) { self.barsVisible = false }
                return
            }
        }
    }

    @ObservationIgnored private var isSettingOut = false

    /// The chrome goes because the page is about to.
    func hideChromeForMove() {
        isSettingOut = true
        defer { isSettingOut = false }
        setChromeVisible(false)
    }

    /// A finger can stay on a long page for as long as it is read: nothing
    /// waits for it to lie still, not even what a turn has left behind.
    func hideChromeUnderFinger() {
        guard chromeVisible || barsVisible else { return }
        setChromeVisible(false)
        withAnimation(.easeInOut(duration: 0.2)) { followBars() }
    }

    private func announceChapter(_ name: String, past skipped: [String]) {
        showBanner(ReadingOrder.arrival(at: name, past: skipped),
                   for: Self.bannerDuration(skipping: skipped.count))
        if prefs.haptics { selectionFeedback.selectionChanged() }
    }

    private func showBanner(_ text: String, for duration: Duration) {
        bannerTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { chapterBanner = text }
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeIn(duration: 0.3)) { self.chapterBanner = nil }
        }
    }

    private func edgeHaptic() {
        if prefs.haptics { edgeFeedback.impactOccurred() }
    }

    // MARK: - Engine callbacks

    /// A finger takes hold of the strip. A swipe that is still sliding is
    /// over: this is another one.
    func engineWillBeginDragging() {
        guard loadState == .ready else { return }
        rest()
        isInHand = true
    }

    /// The finger dragged the strip past the midpoint to spread `s`. Under the
    /// end face that counts only where the strip lands: the finger was down
    /// before the face came, and may only be slipping as it taps.
    func engineDidChangeSpread(_ s: Int, userInitiated: Bool) {
        guard let work, loadState == .ready, s != currentSpread, !endReached,
              let page = pageSwiped(to: s, in: work) else { return }
        applyPosition(spread: s, page: page, in: work, hidesChrome: userInitiated)
        scheduleTurnStartEffects()
    }

    /// The page a swipe to spread `s` shows: its first, unless the finger has
    /// only come back to where it took hold.
    private func pageSwiped(to s: Int, in work: ReaderWork) -> Int? {
        s == restingSpread ? restingIdx : work.spreads[safe: s]?.first
    }

    /// The strip came to rest on `s` (end of a swipe or an animated turn).
    func engineDidSettle(on s: Int) {
        guard let work, loadState == .ready,
              let page = pageSwiped(to: s, in: work) else { return }
        if s != currentSpread {
            applyPosition(spread: s, page: page, in: work, hidesChrome: true)
        }
        // The time the finger took was not spent in that chapter.
        if isLeavingLook { cancelSave() }
        rest()
        landed()
    }

    func engineZoomChanged(_ zoomed: Bool) {
        guard isZoomed != zoomed else { return }
        isZoomed = zoomed
        if !zoomed { regroupAfterZoom() }
    }

    /// A page decoded and its real aspect ratio is known.
    /// `laidOutAs` is the ratio the engine's cell for the page was laid out
    /// with. It must come from the cell: the decode has already written its
    /// own ratio to the aspect-ratio store, so the store would always agree.
    func pageDidLoad(_ idx: Int, aspectRatio ar: CGFloat, laidOutAs: CGFloat? = nil) {
        guard ar.isFinite, ar > 0 else { return }
        // The shape the layout used for this page (server sizes, an
        // earlier decode, or the `lastAR` guess).
        let laidOut = laidOutAs ?? aspectRatio(ofPage: idx)
        // A long strip says nothing about the shape of the pages beside it.
        let lastChanged = abs(lastAR - ar) > ar * Self.ratioTolerance
            && !LongStrip.isLongStrip(aspectRatio: ar)
        if lastChanged { lastAR = ar }
        let firstMeasured = pageAR[idx] == nil
        if pageAR[idx] != ar { pageAR[idx] = ar }
        let isAlone = learn(aspectRatio: ar, ofPage: idx)
        if isAlone || lastChanged {
            // The pages near were asked for in the shape taken for theirs
            // before. Where all pages differ a little this comes with each of
            // them, and still ends: only pages that nobody has seen the bytes
            // of are asked for otherwise. One that has been drawn has its own
            // shape from then on, and is drawn once more, in that. Other
            // spreads ask for theirs themselves. Not from in here: the engine
            // may be laying out the very cell that reports this.
            Task { [weak self] in
                guard let self, !(isAlone && self.regroup()), lastChanged else { return }
                self.prefetchAround()
            }
        }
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

    /// The engine shows other pages, or the ones on screen began or ended
    /// loading. Until they are there (or failed) no other page is asked for;
    /// then the volumes beside this one are looked up too.
    func pagesOnScreenChanged() {
        guard !closed, loadState == .ready else { return }
        guard engine?.isLoadingPagesOnScreen != true else {
            if pageHold == nil { pageHold = deps.pipeline.holdOtherPages() }
            return
        }
        pageHold = nil
        guard let work else { return }
        let leaves = leavesNearby(in: work).filter { !volumes.isOpen($0.leaf, withPreviews: $0.isNext) }
        guard !leaves.isEmpty else { return }
        // Not from here: this also runs while the engine lays out.
        Task { [weak self] in
            guard let self, !self.closed else { return }
            for (leaf, isNext) in leaves { self.volumes.warm(leaf, withPreviews: isNext) }
        }
    }

    /// The chapters a turn may lead into soon. They can be volumes of their
    /// own, and what the server knows about their pages has to be here before
    /// these are seen, or they change their size on screen: the next chapter,
    /// or the volume that has come to the shelf since (`goOn`), and the one
    /// before while its pages are near: of that one only the facts.
    private func leavesNearby(in work: ReaderWork) -> [(leaf: String, isNext: Bool)] {
        let near = prefetchPages, chapter = work.chapterInfo(at: currentIdx).chapterIdx
        var leaves: [(leaf: String, isNext: Bool)] = []
        if let next = work.nextChapterFirstPage(after: currentIdx) {
            leaves.append((work.images[next].folder, true))
        } else if let last = work.chapters.last, let end = work.spreads.last?.first, near.contains(end) {
            leaves += order.chapters(after: last.fullPath).prefix(1).map { ($0.fullPath, true) }
        }
        if let before = near.first(where: { work.chapterInfo(at: $0).chapterIdx < chapter }) {
            leaves.append((work.images[before].folder, false))
        }
        return leaves
    }

    /// The chapter being read is the one whose volume is on screen.
    private func followChapter() {
        guard let work, let leaf = work.images[safe: currentIdx]?.folder else { return }
        let hasChanged = volumes.read(leaf)
        deps.reads(leaf)
        guard hasChanged else { return }
        learnFromFacts(in: work, around: currentIdx)
        regroup()
    }

    /// The chapter `StripDepthStore` has no note of (`keepStripDepth`).
    @ObservationIgnored var chapterWithoutDepth: String?

    // MARK: - Landing side effects

    /// Effects of coming to rest on the current position: save (debounced),
    /// warm the neighbourhood, update the external display.
    private func landed() {
        guard !closed else { return }
        landings &+= 1
        isInHand = false
        followBars(landed: true)
        strips.settle()
        trimStripsLeft()
        followChapter()
        regroup(landing: true)
        keepStripDepth()
        scheduleSave()
        prefetchAround()
        leaveFarVolumes()
        publishExternal()
        // Entering a chapter asks for the next one's page sizes.
        requestPageSizes()
    }

    @ObservationIgnored private var shelfTask: Task<Void, Never>?

    /// To be called with everything that leads to a save. The shelf hears
    /// nothing of the pages read while the book covers it
    /// (`ReadingProgressStore.isShelfCovered`). It catches up behind a page
    /// that lies still, not only as the book is closed (`flush`): the places
    /// there have changed by then, and the volume has come onto the device.
    private func tellShelfAtRest() {
        shelfTask?.cancel()
        shelfTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.shelfDelay)
                guard !Task.isCancelled, let self else { return }
                if self.engine?.isSliding == true { continue }
                self.deps.progress.tellShelf()
                return
            }
        }
    }

    /// A `scheduleTurnStartEffects` hop is queued.
    @ObservationIgnored private var turnStartPending = false
    /// Counts `landed()` (`move` tells whether `scroll` already settled, and
    /// the engine's tests that it answers).
    @ObservationIgnored private(set) var landings = 0

    func prefetchAround() {
        guard !closed, let work else { return }
        let projected = deps.external?.connected == true
            ? Set(PrefetchPlan.pages(around: currentSpread, in: work, heading: prefetchHeading,
                                     ahead: Self.projectedAhead, behind: Self.projectedBehind))
            : []
        // One that has failed is not asked for again by this: it would be for
        // every size its frame takes (`PageImageView.setRequest`).
        submitPrefetch(prefetchPages.filter { engine?.tellsFailure(ofPage: $0) != true }.flatMap {
            prefetchRequests(ofPage: $0)
                + (projected.contains($0) ? projectedRequests(ofPage: $0) : [])
        })
        followChapter()
        preparePreviews()
    }

    /// A chapter is being read for as long as its pages are among those a
    /// turn from here would prefetch, whichever way it goes. The device may
    /// need the room of the others. Not while offline: nothing could come in
    /// their place, and turned back to they could not be read.
    private func leaveFarVolumes() {
        guard let work, deps.offline.onlineProvider() else { return }
        volumes.leave {
            [PrefetchPlan.Heading.forward, .backward].flatMap {
                PrefetchPlan.pages(around: currentSpread, in: work, heading: $0)
            }.compactMap { work.images[safe: $0]?.folder }
        }
    }

    /// The previews of the pages around this one, also those let go of
    /// since (a long page list pushes them out): page views made anew have
    /// nothing else to show.
    func preparePreviews() {
        guard !closed else { return }
        deps.previews?.prepare(prefetchPages.compactMap { previewPage($0) })
    }

    /// Spreads around the one being read that are also kept the way an
    /// external display shows them (`projectedRequests`), or it would begin
    /// every turn with an empty frame. Two ahead, because it may show pairs
    /// where the device turns single pages; no more, because each of these
    /// pages is in memory twice.
    nonisolated static let projectedAhead = 2
    nonisolated static let projectedBehind = 1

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
    /// `slides`: only the depth changed, by a step.
    func publishExternal(slides: Bool = false) {
        guard !closed, loadState == .ready, let external = deps.external,
              let work else { return }
        var ratios = pageAR.merging(strips.ratios) { measured, _ in measured }
        for idx in prefetchPages where ratios[idx] == nil {
            if let url = pageURL(idx), let ar = deps.pipeline.aspectRatio(for: url),
               ar.isFinite, ar > 0 {
                ratios[idx] = ar
            }
        }
        let api = deps.api
        let original = deps.originalImages
        external.updatePresentation(.init(
            work: work, currentIdx: currentIdx, pageAR: ratios, lastAR: lastAR,
            landscapeSpread: prefs.landscapeSpread,
            urlFor: { page in
                api?.pageURL(folder: page.folder, name: page.name, original: original)
            },
            direction: direction,
            landscapePeek: prefs.landscapePeek,
            stripDepth: strips.depthOnPage ?? 0,
            slidesToDepth: slides))
    }

    /// The external display's size narrows what a step may cover.
    private func followExternalSize() {
        externalSize = deps.external?.$contentSize.sink { [weak self] size in
            MainActor.assumeIsolated {
                guard let self, self.strips.otherScreen != size else { return }
                self.strips.otherScreen = size
                guard !self.strips.ratios.isEmpty else { return }
                self.engine?.pageGeometryChanged()
                self.prefetchAround()
            }
        }
    }

    // MARK: - Progress

    /// Saves `saveDelay` after the first request of a burst. An armed save
    /// reads the page when it fires, so a further turn or the landing
    /// must not push it back: re-arming made a burst of turns save only
    /// after its end, and a turn only after tap + settle + the delay.
    private func scheduleSave() {
        // Closed: `close` made the last save; a turn reaching a closing
        // reader (a key during the dismissal) must not write after it.
        guard !closed else { return }
        tellShelfAtRest()
        guard saveTask == nil else { return }
        let sleep = deps.sleep
        saveTask = Task { [weak self] in
            try? await sleep(Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveNow()
        }
    }

    /// Makes an armed save at once: what it was armed for ends here.
    func saveIfDue() {
        guard saveTask != nil else { return }
        cancelSave()
        saveNow()
    }

    private func cancelSave() {
        saveTask?.cancel()
        saveTask = nil
    }

    /// Under a finger that has the strip elsewhere, where it took hold. Not
    /// on the way back out of a look: should that lead nowhere, the landing
    /// counts anew.
    private func saveNow() {
        if !isLeavingLook { save(at: restingIdx) }
    }

    /// The position in the chapter the reader rests in has been stored, or
    /// taken from the store, since they came to it.
    var isChapterSaved: Bool { noted?.hasLeft == false }

    /// Records that `page` was read, with how deep. A chapter come to from
    /// another one, or from another book, becomes the newest: its record may
    /// still be the page left there before, and older than that of the place
    /// come from.
    private func save(at page: Int) {
        guard loadState == .ready, let work, !work.images.isEmpty else { return }
        // A server switch takes the reader off the screen after the store
        // has moved on: its last save would put the book on the next
        // account's shelf.
        guard deps.progress.lastScope == progressScope,
              let position = position(at: page, in: work) else { return }
        if let noted, noted.isLook, noted.position == position {
            // Where the stored page is this very one, only what else has been
            // on screen with it: that may be the last page.
            if let stored = deps.progress.entries[position.path],
               stored.page == position.page, stored.total == position.total {
                record(position, at: page, in: work)
            }
            return
        }
        let isArrival = noted?.hasLeft ?? true
        // Unmoved, the stored page stays, whoever it is from.
        let isMoved = !isUnmoved(at: position, page: page, in: work)
        if isMoved { record(position, at: page, in: work) }
        if isArrival { deps.progress.makeNewest(position.path) }
        keepStripDepth(ofPage: page)
        if isMoved { notePosition(position) } else { noted?.hasLeft = false }
    }

    /// Same keys and meaning as the previous reader: a multi-chapter work
    /// saves the chapter's leaf path with the chapter-local page; a single
    /// chapter saves the opened path with the page index.
    private func record(_ position: Position, at page: Int, in work: ReaderWork) {
        // The spread's last page, so a final two-page spread counts as read
        // to the end (`ReadingProgressMath`). The saved page is unchanged:
        // the page to resume on (a spread's first page after a turn).
        let lastOnScreen = work.spreads[safe: work.spreadOf(page)]?.max() ?? page
        if work.isCrossChapter {
            let info = work.chapterInfo(at: page)
            let last = work.chapterInfo(at: lastOnScreen)
            deps.progress.record(path: position.path, page: position.page,
                                 total: position.total, title: info.name,
                                 lastVisible: last.chapterIdx == info.chapterIdx
                                     ? last.localIdx : info.localIdx)
        } else {
            deps.progress.record(path: position.path, page: position.page,
                                 total: position.total,
                                 title: BrowseModel.splitDisplayName(path).leaf,
                                 lastVisible: max(lastOnScreen, page))
        }
    }

    /// Where this reader is, as `save` names it.
    private struct Position: Equatable {
        var path: String
        var page: Int
        var total: Int

        /// By bytes: the NFD sibling of an NFC chapter is another one.
        static func == (a: Position, b: Position) -> Bool {
            ServerPath.same(a.path, b.path) && a.page == b.page && a.total == b.total
        }
    }

    /// The position the reader opened at, followed another device to or last
    /// saved, and the stored entry's time then. `regrouped`: a layout change
    /// alone has moved it to the first page of its spread since, so it is not
    /// the saved page. `hasLeft`: another chapter has been gone to since. nil:
    /// 「戻る」 was tapped, and the page it led to is saved whatever is stored.
    @ObservationIgnored
    private var noted: Noted?

    private struct Noted {
        var position: Position
        var storedAt: Int?
        /// The stored entry's time as the reader last chose the pair on
        /// screen (`choosePair`), which also counts as `regrouped`.
        var chosenAt: Int?
        var regrouped = false
        var hasLeft = false
        /// The book was opened from its start: its position is meant to go.
        var startsOver = false
        /// `noteLook`: nothing is saved until the page is turned, as if the
        /// reader were not here yet (`hasLeft`).
        var isLook = false
    }

    private func position(at page: Int, in work: ReaderWork) -> Position? {
        guard work.isCrossChapter else {
            return Position(path: path, page: page, total: work.realCount)
        }
        let info = work.chapterInfo(at: page)
        return work.chapters[safe: info.chapterIdx].map {
            Position(path: $0.fullPath, page: info.localIdx, total: $0.images.count)
        }
    }

    private func notePosition(_ position: Position) {
        noted = Noted(position: position, storedAt: deps.progress.entries[position.path]?.ts)
    }

    /// The reader has not moved since `noted`, and saving would still write
    /// a new position: over another device's newer one that the sync brought
    /// meanwhile, or — after a rotation — over a stored page one further on,
    /// or — in a book that gained or lost pages since, or has others on the
    /// device it followed — over the position it was opened from. The page
    /// that merely stayed open must not become the newest.
    ///
    /// Other spreads are no move either, unless they have brought up the last
    /// page: then the chapter is read to its end, as after a turn. A record
    /// that was there before the reader chose them gives way to that.
    private func isUnmoved(at position: Position, page: Int, in work: ReaderWork) -> Bool {
        guard let noted, noted.position == position else { return false }
        guard let stored = deps.progress.entries[position.path] else { return noted.storedAt != nil }
        let isNews = stored.ts != noted.storedAt
        if noted.startsOver, !isNews { return false }
        if noted.regrouped, work.showsChapterEnd(at: page) {
            return stored.isFinished || isNews && stored.ts != noted.chosenAt
        }
        return isNews || stored.page != position.page || stored.total != position.total
    }

    // MARK: - Other devices

    /// Where another device went on, waiting for a tap (the 札).
    var elsewhere: ReaderOffers.Offer? { offers.elsewhere }
    /// Where the reader was before it went there.
    var wayBack: ReaderOffers.Offer? { offers.back }

    @ObservationIgnored private var news: AnyCancellable?
    @ObservationIgnored private var notices: AnyCancellable?
    /// Came while the pages were still loading.
    @ObservationIgnored private var heardWhileLoading: [ProgressSync.Record] = []

    /// A sync took positions from other devices. The page being read never
    /// goes away under someone who has turned one: then the new place is
    /// only offered.
    private func heard(_ positions: [ProgressSync.Record]) {
        // The next account's are none of this reader's business.
        guard !closed, deps.progress.lastScope == progressScope else { return }
        guard loadState == .ready, let work else {
            heardWhileLoading += positions
            return
        }
        switch ReaderOffers.verdict(on: positions, in: work,
                                    shown: work.spreads[safe: currentSpread] ?? [],
                                    entries: deps.progress.entries) {
        case .nothing:
            break
        case .thisWork(let place, let index):
            let canOffer = deps.canOffer(place.path)
            // Within the chapter on screen a move tells nothing that a
            // hidden folder keeps to itself.
            let isHere = work.place(at: currentIdx).map { ServerPath.same($0.path, place.path) }
            // A swipe on its way is as good as a turn.
            if offers.mayFollow, currentSpread == restingSpread, !startFromBeginning,
               canOffer || isHere == true {
                isPassingBy = true
                go(toOffered: index, in: work)
                // Not a position of its own: the stored one stays as the
                // other device wrote it.
                if let position = position(at: currentIdx, in: work) { notePosition(position) }
            } else if canOffer {
                offers.offer(place, name: name(of: place, in: work))
            }
        case .otherWork(let place):
            judgeOffers()
            // Nobody here has asked for that book: it is not named while it
            // may have been hidden since.
            guard deps.knowsHidden() else {
                offers.withhold(positions)
                return
            }
            guard deps.canOffer(place.path) else { return }
            offers.offer(place, name: deps.fullTitle(place.path), isOtherWork: true)
        }
    }

    /// The 札 was tapped.
    func followElsewhere() {
        guard !spentOnWaking(), !closed, loadState == .ready, let work,
              let place = offers.elsewhere?.place else { return }
        guard let index = work.index(of: place) else {
            open(ReaderHop(path: place.path, back: work.place(at: currentIdx)))
            return
        }
        // Turned to it meanwhile: nothing to come back from.
        guard work.spreads[safe: currentSpread]?.contains(index) != true else {
            end.leave()
            offers.dropElsewhere()
            return
        }
        // A swipe still sliding is as good as landed.
        rest()
        // Within a chapter the landing notes the depth of its position, so
        // the look is noted before. Leaving a chapter may save it, and what
        // is saved by then tells whether it is a look.
        let isHere = work.chapterInfo(at: index).chapterIdx
            == work.chapterInfo(at: currentIdx).chapterIdx
        if isHere {
            // The page just turned to, not yet saved, has been read as well.
            // Not one that was only looked into or jumped to.
            if currentIdx > index, enteredFrom == nil, !isPassingBy {
                cancelSave()
                saveNow()
            }
            noteLook(at: index, in: work)
        }
        go(toOffered: index, in: work)
        if !isHere { noteLook(at: currentIdx, in: work) }
    }

    /// Led by the 札 to `page`, which the reading here has left behind: it is
    /// only looked at, and the position stays where that has got to.
    private func noteLook(at page: Int, in work: ReaderWork) {
        guard ReaderOffers.isReadPast(page, in: work, entries: deps.progress.entries),
              let position = position(at: page, in: work) else { return }
        noted = Noted(position: position, hasLeft: true, isLook: true)
    }

    /// 「戻る」 was tapped.
    func goBack() {
        guard !spentOnWaking(), !closed, let place = offers.back?.place else { return }
        guard loadState == .ready, let work, let index = work.index(of: place) else {
            open(ReaderHop(path: place.path, page: place.page))
            return
        }
        offers.dropBack()
        jump(to: index, in: work)
        // The page last saved here is read again now: a save has to put it
        // over what the other device wrote since. Not before the jump, which
        // may save the chapter it leaves.
        noted = nil
    }

    /// Something `canOffer` or `knowsHidden` judges by has changed.
    func recheckOffers() {
        judgeOffers()
        if deps.knowsHidden(), !offers.withheld.isEmpty { heard(offers.withheld) }
    }

    private func judgeOffers() {
        // The next account's list says nothing about this one's books.
        guard deps.progress.lastScope == progressScope else {
            offers.dropAll()
            return
        }
        offers.nameOthers(deps.knowsHidden())
        offers.recheck(canOffer: deps.canOffer)
    }

    private func go(toOffered index: Int, in work: ReaderWork) {
        let here = work.place(at: currentIdx)
        jump(to: index, in: work)
        guard let here else { return }
        offers.left(here, name: name(of: here, in: work))
        recheckOffers()
    }

    private func jump(to index: Int, in work: ReaderWork) {
        move(toSpread: clampedSpread(work.spreadOf(index), in: work), page: index,
             animated: false, hidesChrome: false, isJump: true, isTurn: false)
    }

    private func name(of place: ReadingPlace, in work: ReaderWork) -> String {
        let name = work.chapterIndex(ofLeaf: place.path).map { work.chapters[$0].name } ?? ""
        // The chapter of the pictures at the top of the library has none.
        return name.isEmpty ? deps.fullTitle(place.path) : name
    }

    /// Another book takes this reader's place. Closed at once, not when the
    /// screen goes: the next reader may be up by then, and this one's close
    /// would end its external projection.
    private func open(_ hop: ReaderHop) {
        if deps.openBook(hop) { close() }
    }

    // MARK: - Lifecycle

    /// The reader came on screen: keep the display awake while somebody
    /// reads, and follow its brightness.
    func activate() {
        guard !closed else { return }
        deps.vigil?.begin(self)
        guard brightnessObserver == nil else { return }
        brightnessObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.brightnessDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followPaper() }
        }
        followPaper()
    }

    /// Somebody asks for something without a finger on the screen: a key, a
    /// VoiceOver command. True when that only woke the screen: it does
    /// nothing else then.
    func spentOnWaking() -> Bool {
        deps.vigil?.touched() ?? false
    }

    /// Save now and push the pending position (scene going inactive).
    /// Closed: `close` made the last save; a scene change before the
    /// reader leaves the screen must not save a turn that reached it after.
    func flush() {
        // A swipe that no finger can take back any more is as good as landed,
        // and the app may not be there when it does.
        if !closed, engine?.isStripHeld != true { rest() }
        cancelSave()
        if !closed {
            saveNow()
            keepStripDepth()
        }
        // The book is on its way back to its place there, or the app is
        // leaving and what is still to be fetched goes by it.
        deps.progress.tellShelf()
        deps.progress.settle()
        deps.progress.sync?.flush()
    }

    /// Final save, end the external projection and the vigil, and release
    /// the prefetch window. Idempotent.
    func close() {
        guard !closed else { return }
        PerfMonitor.shared?.readerClosed()
        // A swipe that is still sliding has no time left to land, and a
        // finger none to lead back.
        isInHand = false
        rest()
        flush()
        closed = true
        loadGeneration += 1
        bannerTask?.cancel()
        shelfTask?.cancel()
        barsTask?.cancel()
        news = nil
        noteChanges = nil
        display = nil
        notices = nil
        for task in sizeTasks { task.cancel() }
        sizeTasks = []
        externalSize = nil
        volumes.close()
        deps.external?.endPresentation()
        if let brightnessObserver { NotificationCenter.default.removeObserver(brightnessObserver) }
        brightnessObserver = nil
        deps.vigil?.end(self)
        engine?.stopLoadingOtherPages()
        submitPrefetch([])
        releasePageHold(after: prefetchTask)
    }

    /// The pages held back are not wanted any more. They are dropped before
    /// the hold is, or closing the book would send for all of them.
    private func releasePageHold(after dropped: Task<Void, Never>?) {
        guard let hold = pageHold else { return }
        pageHold = nil
        let pipeline = deps.pipeline
        Task {
            await dropped?.value
            await pipeline.endAfterAbandonedFetches(hold)
        }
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
