import BookqCore
import Foundation
import os
import UIKit

// MARK: - Public value types

/// One decode: a URL at a target pixel size, on a paper. Two requests that
/// differ only in target or paper share one byte fetch but decode separately.
struct ImageRequest: Hashable, Sendable {
    enum Target: Hashable, Sendable {
        /// Pixel box; the long side comes from `DecodeMath.maxPixelSize`.
        case fit(width: Int, height: Int)
        /// Full-resolution decode (zoom).
        case original
        /// A part of the page at exactly these pixels, enlarged if need be
        /// (`PageRenderer`): what a page's frame on screen has.
        case exact(width: Int, height: Int, crop: PageCrop)
        /// A part of a long strip, `width` pixels wide — or as wide as the
        /// page is there, if that is less. Whole, such a page either has too
        /// few pixels across or takes more memory than a page may.
        case piece(Piece, width: Int)

        /// nil: the page in one picture.
        var piece: Piece? {
            if case .piece(let piece, _) = self { return piece }
            return nil
        }

        /// The part of the page that is shown, in pieces or not.
        var crop: PageCrop {
            switch self {
            case .fit, .original: return .whole
            case .exact(_, _, let crop): return crop
            case .piece(let piece, _): return piece.crop
            }
        }
    }

    /// One of `count` equal parts of what is shown of a page, from the top
    /// down.
    struct Piece: Hashable, Sendable {
        var index: Int
        var count: Int
        var crop = PageCrop.whole
    }

    var url: URL
    var target: Target
    /// Colour of the paper: white, the picture as it came, for everything
    /// but the reader's own pictures.
    var tone = Tone.white
}

enum ImagePriority: Int, Comparable, Sendable {
    case low, normal, high

    static func < (lhs: ImagePriority, rhs: ImagePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var taskPriority: TaskPriority {
        switch self {
        case .low: return .utility
        case .normal: return .medium
        case .high: return .userInitiated
        }
    }
}

/// A decoded, display-ready bitmap. `@unchecked` because UIImage is
/// immutable once ImageIO has produced it.
struct DecodedImage: @unchecked Sendable {
    /// Already decoded (ShouldCacheImmediately), scale 1, orientation up.
    let image: UIImage
    /// The source's pixel size after EXIF orientation.
    let sourcePixelSize: CGSize
    /// The part of the page the bitmap shows; of a piece, the part it is a
    /// piece of.
    var crop = PageCrop.whole
    /// Which bytes of its URL it was decoded from (`ImagePipeline.isCurrent`).
    var version: UInt64 = 0

    var aspectRatio: CGFloat { sourcePixelSize.width / max(sourcePixelSize.height, 1) }

    /// The bitmap's own pixel size (≤ `sourcePixelSize`, but for `.exact`).
    var pixelSize: CGSize {
        CGSize(width: image.size.width * image.scale,
               height: image.size.height * image.scale)
    }

    /// Whether this bitmap has at least the detail `target` would decode,
    /// so a request for `target` can be served by it without a re-decode.
    /// 1 px slack absorbs ImageIO's rounding of the short side. `.exact`
    /// wants its very pixels, not more of them. For a piece this holds only
    /// for a bitmap of that very piece.
    func covers(_ target: ImageRequest.Target) -> Bool {
        let need: CGSize
        switch target {
        case .exact(let width, let height, let crop):
            return crop == self.crop && pixelSize == CGSize(width: width, height: height)
        case .original:
            need = sourcePixelSize
        case .fit(let width, let height):
            need = DecodeMath.fitPixelSize(
                source: sourcePixelSize, box: CGSize(width: width, height: height))
        case .piece(let piece, let width):
            let across = (sourcePixelSize.width * piece.crop.width).rounded()
            return pixelSize.width >= min(CGFloat(width), across)
        }
        let have = pixelSize
        return crop == .whole
            && have.width + 1 >= need.width && have.height + 1 >= need.height
    }
}

enum ImagePipelineError: Error, Equatable {
    case notConfigured
    case cancelled
    case decodeFailed
    case unavailable(status: Int?)
}

// MARK: - Pipeline

/// Every remote image in the app goes through here: covers, reader pages,
/// overview thumbnails, the paired reader and the external display.
///
/// Lookup order: memory → downloaded offline file → disk byte cache →
/// network. Bytes are fetched once per URL and decoded once per
/// `ImageRequest`, at the requester's pixel size, with ImageIO on a
/// background thread — the main thread never decodes and never does file
/// I/O for an image.
///
/// Bytes served from the disk cache are re-checked with the server in the
/// background once a day (`If-None-Match` with the stored ETag), and once
/// after the user asked what is new (`askAgain`) — the caller gets the
/// cached bytes at once and never waits for it. A 304 moves the stamp
/// forward; changed bytes replace the cached ones and every decode of the
/// old bytes is dropped (stale-while-revalidate: a page on screen stays,
/// the next load shows the new image; a cover on screen is replaced).
///
/// Bytes read from a copy on this device that do not decode are not the
/// end of the load: the next source is tried, at most once each and so at
/// most one network fetch (`ByteSource`). A byte-cache entry that failed
/// is deleted first (only while it still holds those very bytes); a
/// downloaded page is left as the user's download. Bytes the server sent
/// that did not decode are remembered for the process (URL and ETag), so
/// their cached copy failing again ends the load instead of fetching them
/// once more — until the user asks again (`forgetUndecodable`).
///
/// A page the server twice could not give (`PageFailureLedger`) fails with
/// its last error, without a request, until the user asks again or opens
/// the book again (`reopenPages`). Copies on this device are still read.
///
/// The actor only does bookkeeping (job tables, waiter lists, slot
/// queues). File reads/writes, hashing and decoding run in detached
/// tasks, and the network fetch is an awaited nonisolated closure, so the
/// actor's executor is never blocked for long.
actor ImagePipeline {
    struct Configuration: Sendable {
        /// "host|email" — the same scope string the offline and progress
        /// stores use.
        var scope: String
        /// `BookqAPI.imageFetch` (Bearer + one 401 refresh). The second
        /// argument is the ETag to send as `If-None-Match` — nil for a
        /// plain fetch, the cached ETag for a revalidation.
        var fetch: @Sendable (URL, String?) async throws -> ImageFetchResult
        /// Downloaded pages (`OfflineFileIndex.candidateFile(for:)`). May
        /// name a file that does not exist; a failed read falls through to
        /// the byte cache and the network. Must not hop to the main actor.
        var offlineFile: @Sendable (URL) async -> URL? = { _ in nil }
    }

    static let shared = ImagePipeline(
        diskRoot: defaultDiskRoot,
        memoryLimitBytes: defaultMemoryLimitBytes,
        aspectRatioFile: defaultAspectRatioFile)

    /// `Caches/BookqImages` — the shared instance's byte cache root.
    static var defaultDiskRoot: URL {
        URL.cachesDirectory.appending(path: "BookqImages", directoryHint: .isDirectory)
    }

    /// `Application Support/bookq-aspect-ratios.json`.
    static var defaultAspectRatioFile: URL {
        URL.applicationSupportDirectory.appending(
            path: "bookq-aspect-ratios.json", directoryHint: .notDirectory)
    }

    /// min(physical memory / 8, 384 MB): a screen-sized page is ~10–20 MB
    /// RGBA, so this holds the prefetch window plus the visible spread on
    /// every supported device without inviting jetsam on 4 GB phones.
    /// `ImageMemoryCache` gives a quarter of it to thumbnails (covers) and
    /// the rest to pages, so pages can never evict the library's covers.
    static var defaultMemoryLimitBytes: Int {
        min(Int(clamping: ProcessInfo.processInfo.physicalMemory / 8), 384 * 1024 * 1024)
    }

    /// Disk cache ceiling (all scopes); trimmed to 80% when exceeded.
    static let diskLimitBytes: Int64 = 1536 * 1024 * 1024
    static let diskTrimFraction = 0.8
    /// Check the disk size every this many cache writes.
    static let writesPerTrimCheck = 32
    static let networkConcurrency = 6
    static let decodeConcurrency = 3
    /// Pieces of a long strip are decoded one at a time: some formats unpack
    /// the whole page (hundreds of MB) to give up a part of it.
    static let pieceDecodeConcurrency = 1
    /// Conditional requests in flight at once. They have their own slots,
    /// so a burst of stale covers never holds the network slots visible
    /// pages wait for.
    static let revalidationConcurrency = 2
    /// Revalidations queued or running at once. A stale disk hit past this
    /// is not re-checked this time; the next time it is read from disk
    /// tries again.
    static let maxPendingRevalidations = 64
    /// A byte fetch whose last waiter left survives this long before it
    /// is cancelled — a view that re-requests the same URL at a new size
    /// (cancel old task, start new one) must not restart the download.
    static let orphanGrace: Duration = .milliseconds(150)

    // MARK: State readable without an actor hop

    /// The server's bytes for a URL did not decode; this is the ETag they
    /// came with. When they pass the header sniff they are in the byte
    /// cache too (`persist`), and that copy is what the mark is checked
    /// against.
    private struct UndecodableMark: Equatable, Sendable {
        let etag: String?
    }

    private struct SyncState: Sendable {
        var epoch: UInt64 = 0
        var configuration: Configuration?
        /// Keyed by `undecodableKey(url)`. For this process and epoch only.
        var undecodableFromServer: [String: UndecodableMark] = [:]
        /// Same keys. Pages only: nothing would ever start a cover's count
        /// over, and it would be gone until the app is.
        var pageFailures = PageFailureLedger()
        /// When the user last asked what is new (`askAgain`).
        var askedAt: Date?
        /// What `recheck` has looked at since.
        var rechecked: Set<URL> = []

        mutating func markUndecodable(_ key: String, _ mark: UndecodableMark) {
            if undecodableFromServer.count >= ImagePipeline.maxUndecodableMarks,
               undecodableFromServer[key] == nil {
                undecodableFromServer.removeAll()
            }
            undecodableFromServer[key] = mark
        }
    }

    /// Undecodable server bytes remembered at once; past this the marks
    /// start over (a forgotten page costs one more fetch, nothing else).
    static let maxUndecodableMarks = 512

    /// The byte-exact identity of an image URL — the string the disk
    /// cache's file name is hashed from (`ServerPath.key`, so two spellings
    /// of a name never share a mark).
    private static func undecodableKey(_ url: URL) -> String {
        ServerPath.key(url.absoluteString)
    }

    /// Epoch + configuration, and the undecodable server bytes. Behind a
    /// lock (not actor state) so that `configure`/`reset` and
    /// `forgetUndecodable` take effect the moment they return: a request
    /// issued right after a server switch (or a 再読み込み) can never start
    /// under the old state, and a stale job's result is checked against the
    /// epoch under the same lock it is cached and marked under.
    private let sync: OSAllocatedUnfairLock<SyncState>
    private let memory: ImageMemoryCache
    private let aspectRatios: AspectRatioStore
    /// Shared with `PreviewStore`, whose packs are files of this cache.
    nonisolated let diskRoot: URL
    /// Bumped by `clearDiskCache`; a write issued before a clear is
    /// dropped instead of landing in the emptied cache.
    nonisolated let diskGeneration = ImageDiskGeneration()

    /// `PageHold`s alive. Behind a lock, so a hold is in force before any
    /// load the same main-actor turn started can reach the actor.
    private let pageHolds = OSAllocatedUnfairLock(initialState: 0)

    // MARK: Actor-isolated bookkeeping

    private final class DecodeJob {
        let id: UInt64
        let request: ImageRequest
        let epoch: UInt64
        var priority: ImagePriority
        var waiters: [UInt64: CheckedContinuation<DecodedImage, any Error>] = [:]
        /// Kept alive by the current prefetch set even with no waiters.
        var prefetchHeld = false
        var task: Task<Void, Never>?
        /// The data job this job is waiting on, so a raised priority
        /// reaches the fetch it actually waits for.
        var dataKey: DataKey?

        init(id: UInt64, request: ImageRequest, epoch: UInt64, priority: ImagePriority) {
            self.id = id
            self.request = request
            self.epoch = epoch
            self.priority = priority
        }
    }

    /// Where a URL's bytes are read from, in lookup order. A load starts at
    /// `.offline`; bytes from `.offline` or `.disk` that do not decode send
    /// the load on from the source after theirs. The order only grows, so a
    /// load reads each source at most once.
    enum ByteSource: Int, Comparable, Sendable {
        /// A downloaded page (`Configuration.offlineFile`).
        case offline
        /// This scope's byte cache.
        case disk
        /// The server.
        case network

        static func < (lhs: ByteSource, rhs: ByteSource) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// A data job reads `url` starting at `from`. A load that has to skip
    /// a source never joins a job that would read it again.
    private struct DataKey: Hashable, Sendable {
        let url: URL
        let from: ByteSource
    }

    /// A data job's result: the bytes, where they came from, their ETag
    /// (nil for a downloaded page or when the server sent none), and the
    /// version of the URL's bytes (`ImageMemoryCache.version(for:)`) taken
    /// before they were read — the decodes made from them are stored under
    /// that version.
    private struct LoadedBytes: Sendable {
        let data: Data
        let source: ByteSource
        let etag: String?
        let version: UInt64
        /// The data job that read them (`PageFailureLedger.record`).
        let ask: UInt64
        /// The server was asked for them: they are its answer, or bytes of
        /// this device that it was asked to confirm.
        let asked: Bool
    }

    private final class DataJob {
        let id: UInt64
        let key: DataKey
        let epoch: UInt64
        /// Queue order within a priority — inherited from the decode job
        /// that created it, so prefetch fetches run nearest-first.
        let seq: UInt64
        var priority: ImagePriority
        var waiters: [UInt64: CheckedContinuation<LoadedBytes, any Error>] = [:]
        var task: Task<Void, Never>?
        var graceTask: Task<Void, Never>?

        var url: URL { key.url }

        init(id: UInt64, key: DataKey, epoch: UInt64, seq: UInt64, priority: ImagePriority) {
            self.id = id
            self.key = key
            self.epoch = epoch
            self.seq = seq
            self.priority = priority
        }
    }

    /// A background conditional request for bytes served from the disk
    /// cache. Nobody waits on it, so it is not cancelled when a view goes
    /// away — only when the epoch moves on.
    private final class RevalidationJob {
        let id: UInt64
        let epoch: UInt64
        var task: Task<Void, Never>?

        init(id: UInt64, epoch: UInt64) {
            self.id = id
            self.epoch = epoch
        }
    }

    /// What a revalidation learned.
    private enum RevalidationOutcome: Sendable {
        /// 304, or another answer about this image (404, …): keep the
        /// cached bytes; they are not asked about again for an interval.
        case keep
        /// 200 with a body (maybe the same bytes under a new ETag).
        case replaced(Data, etag: String?)
        /// No answer: pause every revalidation (`RevalidationBackoff`).
        case unreachable
        /// Cancelled (scope change, logout).
        case abandoned
    }

    private enum SlotKind: Sendable { case network, decode, pieceDecode, revalidation }

    private struct SlotRequest {
        let ticket: UInt64
        var priority: ImagePriority
        let seq: UInt64
        /// Fetches a page's bytes: held back by a `PageHold` below `.high`.
        let isPage: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }

    /// Counting semaphore with a priority-ordered wait queue (high before
    /// normal before low, FIFO by seq within a priority). A released slot
    /// is handed straight to the next waiter, so `running` only drops
    /// when nobody is queued that may run.
    private struct SlotLimiter {
        let limit: Int
        var running = 0
        var waiting: [SlotRequest] = []

        init(limit: Int) { self.limit = limit }

        /// `holdingPages`: only the pages on screen may start (`PageHold`).
        mutating func popNext(holdingPages: Bool) -> SlotRequest? {
            var next: Int?
            for i in waiting.indices {
                let c = waiting[i]
                if holdingPages, c.isPage, c.priority < .high { continue }
                guard let best = next else { next = i; continue }
                let b = waiting[best]
                if c.priority > b.priority || (c.priority == b.priority && c.seq < b.seq) {
                    next = i
                }
            }
            return next.map { waiting.remove(at: $0) }
        }

        mutating func raise(ticket: UInt64, to priority: ImagePriority) {
            guard let i = waiting.firstIndex(where: { $0.ticket == ticket }),
                  waiting[i].priority < priority else { return }
            waiting[i].priority = priority
        }
    }

    private var nextID: UInt64 = 0
    private var decodeJobs: [ImageRequest: DecodeJob] = [:]
    private var dataJobs: [DataKey: DataJob] = [:]
    /// Disk writes still running. Nobody waits for them but a load of the
    /// same page — or it would find nothing on disk and fetch the bytes once
    /// more — and the tests (`drainBackgroundWorkForTesting`).
    private var pendingWrites: [UInt64: (url: URL, task: Task<Void, Never>)] = [:]
    private var prefetchSet: Set<ImageRequest> = []
    private var networkSlots = SlotLimiter(limit: ImagePipeline.networkConcurrency)
    private var decodeSlots = SlotLimiter(limit: ImagePipeline.decodeConcurrency)
    private var pieceDecodeSlots = SlotLimiter(limit: ImagePipeline.pieceDecodeConcurrency)
    private var revalidationSlots = SlotLimiter(limit: ImagePipeline.revalidationConcurrency)
    private var revalidations: [URL: RevalidationJob] = [:]
    private var revalidationBackoff: RevalidationBackoff
    private let revalidationPolicy = ImageRevalidationPolicy()
    private var writesSinceTrimCheck = 0
    private var trim: Task<Void, Never>?
    /// Leftovers of an interrupted clear are deleted once per process.
    private var trashPurged = false

    /// Designated init — tests pass a temp `diskRoot`, nil
    /// `aspectRatioFile` (in-memory ratios) and, where the pause length
    /// matters, a `revalidationBackoff` with a long base.
    init(diskRoot: URL, memoryLimitBytes: Int, aspectRatioFile: URL?,
         revalidationBackoff: RevalidationBackoff = RevalidationBackoff()) {
        self.revalidationBackoff = revalidationBackoff
        let memory = ImageMemoryCache(costLimit: memoryLimitBytes)
        self.memory = memory
        self.diskRoot = diskRoot
        self.aspectRatios = AspectRatioStore(fileURL: aspectRatioFile)
        self.sync = OSAllocatedUnfairLock(initialState: SyncState())
        // UIApplication is main-actor territory; the purge itself only
        // touches the thread-safe NSCache wrapper.
        Task { @MainActor [weak memory] in
            guard let memory else { return }
            _ = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil, queue: nil
            ) { [weak memory] _ in
                memory?.removeAll()
            }
        }
    }

    // MARK: - Configuration

    /// Points the pipeline at a scope (server + account). Synchronous on
    /// purpose: the epoch bump and the memory purge are complete when this
    /// returns, so callers (AppModel on the main actor) need no ordering
    /// dance against views that start loading right after. Jobs from the
    /// previous epoch are cancelled asynchronously; their waiters get
    /// `.cancelled` and their results are never written to any cache.
    nonisolated func configure(_ configuration: Configuration) {
        let previousScope = sync.withLock { s -> String? in
            let previous = s.configuration?.scope
            s.epoch &+= 1
            s.configuration = configuration
            s.undecodableFromServer = [:]
            s.pageFailures = PageFailureLedger()
            s.askedAt = nil
            s.rechecked = []
            return previous
        }
        memory.removeAll()
        // Another server or account in this process: the page ratios (not
        // kept per scope; a path's shape on one server says nothing of the
        // same path on another) go, as with a logout.
        if let previousScope, previousScope != configuration.scope {
            aspectRatios.removeAll()
        }
        Task {
            await self.abortStaleJobs()
            await self.purgeDiskTrashOnce()
            await self.trimDiskIfNeeded()
        }
    }

    /// Logout: like `configure` but leaves the pipeline unconfigured —
    /// `image(_:)` throws `.notConfigured` until the next `configure`.
    /// The disk cache stays (it is per scope; the same account signing in
    /// again reuses it). The page ratios do not: they are not per scope,
    /// and name the pages the account viewed.
    nonisolated func reset() {
        sync.withLock { s in
            s.epoch &+= 1
            s.configuration = nil
            s.undecodableFromServer = [:]
            s.pageFailures = PageFailureLedger()
            s.askedAt = nil
            s.rechecked = []
        }
        memory.removeAll()
        aspectRatios.removeAll()
        Task { await self.abortStaleJobs() }
    }

    // MARK: - Synchronous reads

    /// Memory-only lookup, safe on the main thread. Returns the exact
    /// decode, or any cached decode of the same URL with at least the
    /// requested detail (a larger box or the original).
    nonisolated func cached(_ request: ImageRequest) -> DecodedImage? {
        memory.covering(request)
    }

    /// The most detailed cached decode of `url` at any size — a stand-in
    /// while the right size is decoded, or before a view knows its size.
    /// Only on the paper asked for: a white page must not flash at night.
    nonisolated func cachedAnySize(for url: URL, on tone: Tone = .white) -> DecodedImage? {
        memory.largest(for: url, on: tone)
    }

    /// The most detailed cached decode of `request`'s page on its paper, to
    /// stand in while the request itself is decoded. One that lacks margins
    /// does, too, where nothing shows all that is wanted: `crop` says which
    /// part of the page it is.
    nonisolated func cachedStandIn(for request: ImageRequest) -> DecodedImage? {
        memory.standIn(for: request)
    }

    /// A decode in memory of another rendition of the page `url` shows —
    /// the `/thumb` the page list or the scrubber drew a moment ago — to
    /// stand in while `url` itself loads. Memory only: never fetches, so
    /// a jump costs no extra request. Its pixels are a thumbnail's, and
    /// its size says nothing about the page's own bitmap.
    ///
    /// The shelf's covers are white whatever the reader's paper: one that is
    /// all there is gets the paper's colour here. Small enough for the main
    /// thread.
    nonisolated func cachedPlaceholder(forPage url: URL, on tone: Tone = .white) -> DecodedImage? {
        memory.largestOtherRendition(ofPage: url, on: tone)
            ?? memory.largestOtherRendition(ofPage: url)?.printed(on: tone)
    }

    /// Aspect ratio (w/h) recorded from any earlier header read of this
    /// page (`/view` and `/image` share an entry).
    nonisolated func aspectRatio(for url: URL) -> CGFloat? {
        aspectRatios.ratio(for: url).map { CGFloat($0) }
    }

    /// The ratio store's generation: read it before asking the server for
    /// sizes and pass it to `recordPixelSize`.
    nonisolated var aspectRatioGeneration: UInt64 { aspectRatios.generation }

    /// Records a page's pixel size learned without decoding it (the
    /// server's `/api/v1/images` `sizes`), so layout knows the page's shape
    /// before its bytes arrive. `generation` is `aspectRatioGeneration` as
    /// read before the request went out: an answer that lands after a cache
    /// clear, a logout or a switch of scope records nothing (read at record
    /// time it would always be current, so the caller reads it).
    nonisolated func recordPixelSize(_ size: CGSize, for url: URL, generation: UInt64) {
        aspectRatios.record(pixelSize: size, for: url, generation: generation)
    }

    nonisolated func clearMemory() {
        memory.removeAll()
    }

    /// A long strip scrolled on: of the pieces of its `crop` decoded at
    /// `width` on `tone`, only `indices` stay in memory. Those on another
    /// paper are not touched: an external display may be showing them.
    nonisolated func keepPieces(_ indices: Range<Int>, of count: Int, width: Int,
                                crop: PageCrop = .whole,
                                on tone: Tone = .white, for url: URL) {
        for index in 0..<count where !indices.contains(index) {
            memory.remove(ImageRequest(url: url, target: .piece(
                .init(index: index, count: count, crop: crop), width: width), tone: tone))
        }
    }

    /// The user asked for `url` again (再読み込み): if the server's bytes
    /// for it did not decode, the next load deletes their cached copy and
    /// fetches them once more instead of failing on it — the server may
    /// have fixed the file. A page the server is no longer asked for gets
    /// one more request. Takes effect before this returns, so a load
    /// started right after already sees it.
    nonisolated func forgetUndecodable(_ url: URL) {
        let key = Self.undecodableKey(url)
        sync.withLock {
            $0.undecodableFromServer.removeValue(forKey: key)
            $0.pageFailures.allowOneMore(for: key)
        }
    }

    /// Whether the page `url`, which just failed, may be asked for again —
    /// if so, the next load does not settle for the bytes that failed.
    nonisolated func allowsSecondAsk(for url: URL) -> Bool {
        let key = Self.undecodableKey(url)
        return sync.withLock {
            guard $0.pageFailures.refusal(for: key) == nil else { return false }
            $0.undecodableFromServer.removeValue(forKey: key)
            return true
        }
    }

    /// A book is opened: its pages, the URLs that begin with one of
    /// `folders`, are asked for as if none had failed before. The file may
    /// have been mended since.
    nonisolated func reopenPages(under folders: [URL]) {
        let prefixes = folders.map(Self.undecodableKey)
        sync.withLock { s in
            for prefix in prefixes {
                s.pageFailures.startOver(prefix: prefix)
                s.undecodableFromServer = s.undecodableFromServer.filter {
                    !$0.key.utf8.starts(with: prefix.utf8)
                }
            }
        }
    }

    /// The error a page ended with that is not asked for any more; nil for
    /// every other URL.
    private nonisolated func refusal(for url: URL) -> ImagePipelineError? {
        let key = Self.undecodableKey(url)
        return sync.withLock { $0.pageFailures.refusal(for: key) }.map(ImagePipelineError.init)
    }

    private nonisolated func hasFailed(_ url: URL) -> Bool {
        let key = Self.undecodableKey(url)
        return sync.withLock { $0.pageFailures.hasFailed(key) }
    }

    private static func countsFailures(of url: URL) -> Bool {
        ImageCacheClass.of(path: url.path) == .page
    }

    // MARK: - Loading

    /// Decoded image for `request`. Concurrent callers for the same
    /// request share one decode; callers for the same URL share one byte
    /// fetch. Cancelling the calling task returns `.cancelled` at once;
    /// the underlying work is cancelled only when no other caller (and no
    /// prefetch) still wants it.
    func image(_ request: ImageRequest,
               priority: ImagePriority = .high) async throws -> DecodedImage {
        if let hit = cached(request) { return hit }
        if Task.isCancelled { throw ImagePipelineError.cancelled }
        let (epoch, configured) = sync.withLock { ($0.epoch, $0.configuration != nil) }
        guard configured else { throw ImagePipelineError.notConfigured }
        let job = decodeJob(for: request, priority: priority, epoch: epoch)
        let jobID = job.id
        let waiterID = makeID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<DecodedImage, any Error>) in
                // The body runs on this actor before the first suspension,
                // so the job cannot have settled yet; the check only keeps
                // a waiter from being stranded if that ever changes.
                guard decodeJobs[request]?.id == jobID else {
                    if let hit = cached(request) {
                        continuation.resume(returning: hit)
                    } else {
                        continuation.resume(throwing: ImagePipelineError.cancelled)
                    }
                    return
                }
                job.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelDecodeWaiter(request: request, jobID: jobID, waiterID: waiterID) }
        }
    }

    /// Replaces the prefetch set. New requests start at low priority;
    /// requests that left the set are released — and cancelled if nobody
    /// is awaiting them. Requests already in memory are skipped.
    func prefetch(_ requests: [ImageRequest]) {
        let (epoch, configured) = sync.withLock { ($0.epoch, $0.configuration != nil) }
        let wanted = configured ? Set(requests) : []
        for old in prefetchSet where !wanted.contains(old) {
            guard let job = decodeJobs[old], job.prefetchHeld else { continue }
            job.prefetchHeld = false
            if job.waiters.isEmpty { abortDecodeJob(job) }
        }
        prefetchSet = wanted
        guard configured else { return }
        // Creation order = queue order within `.low`, so the caller's
        // nearest-first ordering is preserved.
        for request in requests where cached(request) == nil {
            decodeJob(for: request, priority: .low, epoch: epoch).prefetchHeld = true
        }
    }

    /// The bytes of `url` as this device has them — a downloaded page, else
    /// this scope's byte cache — or nil. Never sends a request: bytes that
    /// are due to be re-checked with the server are returned all the same.
    func localBytes(for url: URL) async -> Data? {
        let (epoch, configuration) = sync.withLock { ($0.epoch, $0.configuration) }
        guard let configuration else { return nil }
        var bytes: Data?
        if let file = await configuration.offlineFile(url) {
            bytes = await Self.readFileDetached(file)
        }
        if bytes == nil {
            let disk = ImageDiskCache(root: diskRoot, scope: configuration.scope)
            bytes = await Task.detached(priority: .userInitiated) { disk.read(url)?.data }.value
        }
        return currentEpoch == epoch ? bytes : nil
    }

    // MARK: - Pages on screen first

    /// Keeps fetches of other pages from starting while the pages on screen
    /// load. Ends when the last reference goes, so a reader that is dropped
    /// can never leave the pipeline held.
    final class PageHold: Sendable {
        private let end: @Sendable () -> Void
        fileprivate init(end: @escaping @Sendable () -> Void) { self.end = end }
        deinit { end() }
    }

    /// From the moment this returns, no request for a page (`/view`,
    /// `/image`) below `.high` starts. Requests already out go on, pages
    /// already on the device are still read, and thumbnails are not held.
    nonisolated func holdOtherPages() -> PageHold {
        pageHolds.withLock { $0 += 1 }
        return PageHold { [weak self] in
            guard let self else { return }
            self.pageHolds.withLock { $0 -= 1 }
            Task { await self.startWaitingFetches() }
        }
    }

    /// Ends `hold` for someone who just gave up what it kept waiting: a
    /// fetch outlives its last waiter by `orphanGrace`, and would start in
    /// that time.
    func endAfterAbandonedFetches(_ hold: PageHold) async {
        try? await Task.sleep(for: Self.orphanGrace * 2)
        withExtendedLifetime(hold) {}
    }

    private nonisolated var holdsPages: Bool { pageHolds.withLock { $0 > 0 } }

    private static func isPage(_ url: URL) -> Bool {
        ImageCacheClass.of(path: url.path) == .page
    }

    // MARK: - Disk cache maintenance

    /// A file was put in this cache by someone else (`PreviewStore`): it
    /// counts toward the limit like a cached image.
    func noteDiskWrite() async {
        if countWriteForTrim() { await trimDiskIfNeeded() }
    }

    /// Bytes on disk for every scope.
    func diskUsageBytes() async -> Int64 {
        let root = diskRoot
        return await Task.detached(priority: .utility) {
            ImageDiskCache.totalSize(root: root)
        }.value
    }

    /// Revalidations queued or running — for tests.
    var pendingRevalidationCount: Int { revalidations.count }

    /// The URLs in line for a network slot — for tests.
    var queuedURLs: [URL] {
        let line = Set(networkSlots.waiting.map(\.ticket))
        return dataJobs.values.filter { line.contains($0.id) }.map(\.key.url)
    }

    /// The revalidation pause as it stands — for tests.
    var revalidationBackoffForTesting: RevalidationBackoff { revalidationBackoff }

    /// Waits until every disk write and revalidation started so far (and
    /// any they start in turn) has finished — for tests, which can then
    /// assert what reached the disk without polling or sleeping. A test
    /// whose stub fetch parks a revalidation must release it first.
    func drainBackgroundWorkForTesting() async {
        while true {
            let tasks = pendingWrites.values.map(\.task) + revalidations.values.compactMap(\.task)
                + [trim].compactMap { $0 }
            if tasks.isEmpty { return }
            for task in tasks { await task.value }
        }
    }

    /// Deletes the byte cache of every scope (memory is separate — see
    /// `clearMemory`). The cache reads empty the moment the root is moved
    /// aside, a write of bytes fetched before the clear is dropped, and a
    /// deletion cut short is finished on the next launch
    /// (`ImageDiskCache.clear`).
    func clearDiskCache() async {
        // The page ratios too: 「一度表示したページ」 is what the user clears.
        aspectRatios.removeAll()
        let root = diskRoot
        let gate = diskGeneration
        writesSinceTrimCheck = 0
        await Task.detached(priority: .utility) {
            ImageDiskCache.clear(root: root, gate: gate)
        }.value
    }

    /// Finishes a clear an earlier process did not complete.
    private func purgeDiskTrashOnce() async {
        guard !trashPurged else { return }
        trashPurged = true
        let root = diskRoot
        await Task.detached(priority: .utility) {
            ImageDiskCache.purgeTrash(root: root)
        }.value
    }

    // MARK: - Decode jobs

    private func makeID() -> UInt64 {
        nextID &+= 1
        return nextID
    }

    private var currentEpoch: UInt64 { sync.withLock { $0.epoch } }

    /// The live decode job for `request`, created if needed. A job left
    /// over from an older epoch is aborted, never joined.
    @discardableResult
    private func decodeJob(for request: ImageRequest, priority: ImagePriority,
                           epoch: UInt64) -> DecodeJob {
        if let existing = decodeJobs[request] {
            if existing.epoch == epoch {
                raise(existing, to: priority)
                return existing
            }
            abortDecodeJob(existing)
        }
        let id = makeID()
        let job = DecodeJob(id: id, request: request, epoch: epoch, priority: priority)
        decodeJobs[request] = job
        job.task = Task(priority: priority.taskPriority) {
            await self.runDecodeJob(id: id, request: request, epoch: epoch)
        }
        return job
    }

    private func raise(_ job: DecodeJob, to priority: ImagePriority) {
        guard priority > job.priority else { return }
        job.priority = priority
        decodeSlots.raise(ticket: job.id, to: priority)
        pieceDecodeSlots.raise(ticket: job.id, to: priority)
        if let key = job.dataKey, let data = dataJobs[key], data.epoch == job.epoch,
           priority > data.priority {
            data.priority = priority
            networkSlots.raise(ticket: data.id, to: priority)
            startWaitingFetches()
        }
    }

    /// (priority, seq) of a live decode job; `.low` once it is gone.
    private func order(ofDecodeJob id: UInt64, _ request: ImageRequest) -> (ImagePriority, UInt64) {
        if let job = decodeJobs[request], job.id == id { return (job.priority, id) }
        return (.low, id)
    }

    private func runDecodeJob(id: UInt64, request: ImageRequest, epoch: UInt64) async {
        var result: Result<DecodedImage, any Error>
        var version: UInt64 = 0
        var from = ByteSource.offline
        while true {
            let loaded: LoadedBytes
            do {
                loaded = try await bytes(for: request, from: from, decodeJobID: id, epoch: epoch)
            } catch {
                result = .failure(error)
                break
            }
            version = loaded.version
            do {
                result = .success(try await decode(loaded, request: request, jobID: id))
                break
            } catch ImagePipelineError.decodeFailed {
                // `from` only grows, so this loop ends after the network.
                guard let next = await sourceAfterUndecodable(loaded, url: request.url,
                                                               epoch: epoch) else {
                    result = .failure(ImagePipelineError.decodeFailed)
                    break
                }
                from = next
            } catch {
                result = .failure(error)
                break
            }
        }
        finishDecodeJob(id: id, request: request, epoch: epoch, version: version, result: result)
    }

    /// One decode on a decode slot. Cancellation surfaces as a
    /// `CancellationError` (never as `.decodeFailed`), so a load that was
    /// called off never counts its bytes as broken.
    private func decode(_ loaded: LoadedBytes, request: ImageRequest,
                        jobID: UInt64) async throws -> DecodedImage {
        // Read before the slot: a logout or a cache clear while this waits
        // for a decode slot, or while it decodes, keeps its ratio from
        // being recorded (it would write the cleared file back).
        let generation = aspectRatios.generation
        let (priority, seq) = order(ofDecodeJob: jobID, request)
        let slot: SlotKind = request.target.piece == nil ? .decode : .pieceDecode
        try await acquireSlot(slot, ticket: jobID, priority: priority, seq: seq)
        defer { releaseSlot(slot) }
        return try await Self.decodeDetached(
            loaded.data, request: request, priority: priority, ratios: aspectRatios,
            generation: generation)
    }

    /// Bytes that do not decode: the source to read next, or nil to give
    /// up. Network bytes are the last word, and are marked (URL and ETag):
    /// they are cached like any fetch that looks like an image, and a later
    /// load (the reader prefetches a page on every landing near it) that
    /// finds them on disk would otherwise delete them and download them
    /// all over again, every time. A downloaded page is never touched — the
    /// byte cache and then the server are asked instead. A byte-cache
    /// entry the server's marked bytes are in (same URL and ETag) ends the
    /// load there. Any other entry is deleted while it still holds these
    /// very bytes (a revalidation may have just replaced them), then the
    /// server is asked once; its answer is cached like any fetch. Nothing
    /// is marked, deleted or retried once the load was cancelled or the
    /// scope moved on.
    private func sourceAfterUndecodable(_ loaded: LoadedBytes, url: URL,
                                        epoch: UInt64) async -> ByteSource? {
        guard !Task.isCancelled else { return nil }
        let key = Self.undecodableKey(url)
        let mark = UndecodableMark(etag: loaded.etag)
        let source = loaded.source
        let (scope, fromServer) = sync.withLock { s -> (String?, Bool) in
            guard s.epoch == epoch else { return (nil, false) }
            // Another part of the page from the same download says nothing
            // new: the page may be on its way again already.
            var isNews = true
            if loaded.asked, Self.countsFailures(of: url) {
                isNews = s.pageFailures.record(.undecodable, for: key, ask: loaded.ask)
            }
            if source == .network, isNews { s.markUndecodable(key, mark) }
            return (s.configuration?.scope, s.undecodableFromServer[key] == mark)
        }
        guard let scope else { return nil }
        switch source {
        case .network:
            return nil
        case .offline:
            return .disk
        case .disk:
            // The server's own bytes: fetching them again gets the same.
            if fromServer { return nil }
            let disk = ImageDiskCache(root: diskRoot, scope: scope)
            let gate = diskGeneration
            let bytes = loaded.data
            _ = await Task.detached(priority: .utility) {
                disk.removeIfUnchanged(url, expected: bytes, generation: gate.current, gate: gate)
            }.value
            return Task.isCancelled ? nil : .network
        }
    }

    private static func decodeDetached(_ data: Data, request: ImageRequest,
                                       priority: ImagePriority,
                                       ratios: AspectRatioStore,
                                       generation: UInt64) async throws -> DecodedImage {
        try await Task.detached(priority: priority.taskPriority) {
            try ImageDecoder.decode(data, target: request.target) { size in
                ratios.record(pixelSize: size, for: request.url, generation: generation)
            }.printed(on: request.tone)
        }.value
    }

    private func finishDecodeJob(id: UInt64, request: ImageRequest, epoch: UInt64,
                                 version: UInt64, result: Result<DecodedImage, any Error>) {
        var job: DecodeJob?
        if let live = decodeJobs[request], live.id == id {
            job = live
            decodeJobs[request] = nil
        }
        let waiters = job?.waiters ?? [:]
        job?.waiters = [:]
        // A piece nobody wants any more was scrolled past (`keepPieces`).
        if job == nil, request.target.piece != nil { return }
        switch result {
        case .success(var image):
            image.version = version
            // Even an orphaned job (its waiters cancelled) keeps the
            // bitmap when the epoch still matches — the work is done.
            switch storeInMemory(image, for: request, epoch: epoch, version: version) {
            case .stored, .superseded:
                // Superseded: the server replaced the bytes while this
                // decoded. The waiters still get what they asked for
                // (stale-while-revalidate); only the cache refuses it.
                for continuation in waiters.values { continuation.resume(returning: image) }
            case .staleEpoch:
                for continuation in waiters.values {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                }
            }
        case .failure(let error):
            // Failures are never cached: the next request tries again.
            let mapped = Self.map(error)
            for continuation in waiters.values { continuation.resume(throwing: mapped) }
        }
    }

    private enum StoreOutcome { case stored, superseded, staleEpoch }

    /// Inserts under the epoch lock: a `configure`/`reset` racing this
    /// call either happens first (epoch mismatch → not stored) or after
    /// (its memory purge removes the entry). The memory cache refuses
    /// the image when the URL's bytes were replaced after `version` was
    /// taken.
    private func storeInMemory(_ image: DecodedImage, for request: ImageRequest,
                               epoch: UInt64, version: UInt64) -> StoreOutcome {
        let memory = self.memory
        let key = Self.undecodableKey(request.url)
        return sync.withLock { s -> StoreOutcome in
            guard s.epoch == epoch else { return .staleEpoch }
            // A part that decodes says nothing about the rest of the page.
            if request.target.piece == nil { s.pageFailures.recordSuccess(for: key) }
            return memory.insert(image, for: request, version: version) ? .stored : .superseded
        }
    }

    private func cancelDecodeWaiter(request: ImageRequest, jobID: UInt64,
                                    waiterID: UInt64) async {
        guard let job = decodeJobs[request], job.id == jobID,
              let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: ImagePipelineError.cancelled)
        if job.waiters.isEmpty && !job.prefetchHeld { abortDecodeJob(job) }
    }

    private func abortDecodeJob(_ job: DecodeJob) {
        if decodeJobs[job.request]?.id == job.id { decodeJobs[job.request] = nil }
        job.task?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        for continuation in waiters.values {
            continuation.resume(throwing: ImagePipelineError.cancelled)
        }
    }

    // MARK: - Byte jobs

    /// Waits for the URL's bytes, read from `from` on, as one waiter of
    /// the (shared) data job for both.
    private func bytes(for request: ImageRequest, from: ByteSource, decodeJobID: UInt64,
                       epoch: UInt64) async throws -> LoadedBytes {
        if Task.isCancelled { throw CancellationError() }
        let (priority, seq) = order(ofDecodeJob: decodeJobID, request)
        let key = DataKey(url: request.url, from: from)
        guard let job = dataJob(for: key, priority: priority, seq: seq, epoch: epoch)
        else { throw ImagePipelineError.cancelled }
        if let decodeJob = decodeJobs[request], decodeJob.id == decodeJobID {
            decodeJob.dataKey = key
        }
        let jobID = job.id
        let waiterID = makeID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<LoadedBytes, any Error>) in
                guard dataJobs[key]?.id == jobID else {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                    return
                }
                job.waiters[waiterID] = continuation
                // A waiter is back — an armed orphan cancellation must not fire.
                job.graceTask?.cancel()
                job.graceTask = nil
            }
        } onCancel: {
            Task { await self.cancelDataWaiter(key: key, jobID: jobID, waiterID: waiterID) }
        }
    }

    /// The live data job for `key`, created if needed; nil when `epoch`
    /// is no longer current (the caller's work is stale).
    private func dataJob(for key: DataKey, priority: ImagePriority, seq: UInt64,
                         epoch: UInt64) -> DataJob? {
        let configuration = sync.withLock { s -> Configuration? in
            s.epoch == epoch ? s.configuration : nil
        }
        guard let configuration else { return nil }
        if let existing = dataJobs[key] {
            if existing.epoch == epoch {
                if priority > existing.priority {
                    existing.priority = priority
                    networkSlots.raise(ticket: existing.id, to: priority)
                    startWaitingFetches()
                }
                return existing
            }
            abortDataJob(existing)
        }
        let id = makeID()
        let job = DataJob(id: id, key: key, epoch: epoch, seq: seq, priority: priority)
        dataJobs[key] = job
        job.task = Task(priority: priority.taskPriority) {
            await self.runDataJob(id: id, key: key, epoch: epoch, configuration: configuration)
        }
        return job
    }

    private func runDataJob(id: UInt64, key: DataKey, epoch: UInt64,
                            configuration: Configuration) async {
        // Before any byte is read: a replacement landing after this point
        // makes the decodes of these bytes stale (`ImageMemoryCache`).
        let version = memory.version(for: key.url)
        let result: Result<LoadedBytes, any Error>
        do {
            let (data, source, etag, asked) = try await loadBytes(
                jobID: id, key: key, epoch: epoch, configuration: configuration)
            result = .success(LoadedBytes(data: data, source: source, etag: etag,
                                          version: version, ask: id, asked: asked))
        } catch {
            result = .failure(error)
        }
        finishDataJob(id: id, key: key, epoch: epoch, result: result)
    }

    /// Offline file → disk cache → network (bounded by the network slots),
    /// starting at `key.from`: the bytes, their source, their ETag and
    /// whether the server was asked for them.
    private func loadBytes(jobID: UInt64, key: DataKey, epoch: UInt64,
                           configuration: Configuration) async throws
        -> (Data, ByteSource, String?, asked: Bool) {
        let url = key.url
        // 1. A downloaded page — the SW cache-first equivalent. Never
        //    copied into the byte cache: it already lives on disk.
        if key.from <= .offline,
           let local = await configuration.offlineFile(url),
           let data = await Self.readFileDetached(local) {
            return (data, .offline, nil, asked: false)
        }
        try Task.checkCancellation()
        // 2. Byte cache of this scope, with what is on its way there. The
        //    generation is taken before the bytes are, so bytes fetched
        //    across a clear are never stored.
        if key.from <= .disk {
            for write in pendingWrites.values where write.url == url { await write.task.value }
        }
        let root = diskRoot
        let scope = configuration.scope
        let generation = diskGeneration.current
        if key.from <= .disk, let cached = await Task.detached(priority: .userInitiated, operation: {
            ImageDiskCache(root: root, scope: scope).read(url)
        }).value {
            // Served now; re-checked in the background when due — but not a
            // page that has failed: the answer would come after these bytes
            // failed again, and use up the request the reader asked for.
            let asked = !hasFailed(url)
                && revalidateIfDue(url: url, cached: cached, epoch: epoch,
                                   generation: generation, configuration: configuration)
            return (cached.data, .disk, cached.etag, asked: asked)
        }
        try Task.checkCancellation()
        // 3. Network.
        if let refusal = refusal(for: url) { throw refusal }
        let (priority, seq) = order(ofDataJob: jobID, key)
        try await acquireSlot(.network, ticket: jobID, priority: priority, seq: seq,
                              isPage: Self.isPage(url))
        let fetched: ImageFetchResult
        do {
            fetched = try await configuration.fetch(url, nil)
        } catch {
            releaseSlot(.network)
            if Self.countsFailures(of: url), let cause = Self.map(error).cause {
                let page = Self.undecodableKey(url)
                sync.withLock { s in
                    guard s.epoch == epoch else { return }
                    s.pageFailures.record(cause, for: page, ask: jobID)
                }
            }
            throw error
        }
        releaseSlot(.network)
        // A 304 answers only a conditional request; without a validator
        // there is nothing to fall back on.
        guard case .data(let data, let etag) = fetched else {
            throw ImagePipelineError.unavailable(status: 304)
        }
        // The server answered: whatever paused revalidation is over.
        revalidationBackoff.recordSuccess()
        persist(data, etag: etag, for: url, scope: scope, epoch: epoch, generation: generation)
        return (data, .network, etag, asked: true)
    }

    private func order(ofDataJob id: UInt64, _ key: DataKey) -> (ImagePriority, UInt64) {
        if let job = dataJobs[key], job.id == id { return (job.priority, job.seq) }
        return (.low, id)
    }

    private static func readFileDetached(_ file: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  !data.isEmpty else { return nil }
            return data
        }.value
    }

    /// Fire-and-forget atomic write of freshly fetched bytes. Skipped when
    /// the epoch moved on (logout / server switch), the disk cache was
    /// cleared since `generation` was taken, or the bytes are not an
    /// image — failures are never stored.
    private func persist(_ data: Data, etag: String?, for url: URL, scope: String,
                         epoch: UInt64, generation: UInt64) {
        let root = diskRoot
        let sync = self.sync
        let gate = diskGeneration
        let checkTrim = countWriteForTrim()
        let id = makeID()
        // Registered before this actor turn ends, so the task's own
        // removal (an actor hop) always finds it.
        pendingWrites[id] = (url, Task.detached(priority: .utility) {
            let isWanted = ImageDecoder.looksLikeImage(data) && sync.withLock { $0.epoch } == epoch
            if isWanted {
                ImageDiskCache(root: root, scope: scope).write(
                    data, etag: etag, validatedAt: Date(), for: url,
                    generation: generation, gate: gate)
            }
            await self.finishPendingWrite(id, checksTrim: isWanted && checkTrim)
        })
    }

    /// The trim goes through every file on the disk: whoever waits for the
    /// write must not wait for that, too.
    private func finishPendingWrite(_ id: UInt64, checksTrim: Bool) {
        pendingWrites[id] = nil
        if checksTrim { startTrim() }
    }

    /// Counts one cache write; true on every `writesPerTrimCheck`-th, when
    /// the writer should check the disk size afterwards.
    private func countWriteForTrim() -> Bool {
        writesSinceTrimCheck += 1
        guard writesSinceTrimCheck >= Self.writesPerTrimCheck else { return false }
        writesSinceTrimCheck = 0
        return true
    }

    // MARK: - Revalidation

    /// The user asked what is new (a pull on the shelf). A work whose files
    /// were replaced keeps its URLs, so what is on this device is asked about
    /// once more, whenever it was last: the covers on screen by `recheck`, the
    /// rest when it is next read from the disk. A pause after a server that
    /// could not be reached is over.
    func askAgain() {
        sync.withLock {
            $0.askedAt = Date()
            $0.rechecked = []
        }
        revalidationBackoff.recordSuccess()
    }

    /// Asks the server about a cover that is on screen, until it has answered
    /// once after each `askAgain`. The cover may have come from memory, where
    /// nothing is ever due.
    func recheck(_ url: URL) async {
        let (epoch, configuration, isWanted) = sync.withLock {
            ($0.epoch, $0.configuration, $0.askedAt != nil && !$0.rechecked.contains(url))
        }
        guard isWanted, let configuration else { return }
        for write in pendingWrites.values where write.url == url { await write.task.value }
        let cache = ImageDiskCache(root: diskRoot, scope: configuration.scope)
        let generation = diskGeneration.current
        guard let cached = await Task.detached(priority: .utility, operation: {
            cache.read(url)
        }).value, currentEpoch == epoch else { return }
        guard revalidateIfDue(url: url, cached: cached, epoch: epoch, generation: generation,
                              configuration: configuration) || !isDue(cached, at: Date())
        else { return }
        sync.withLock { if $0.epoch == epoch { $0.rechecked.insert(url) } }
    }

    /// Whether the server has not replaced the bytes `image` is of. A load
    /// that was under way then still hands out the old picture.
    nonisolated func isCurrent(_ image: DecodedImage, for url: URL) -> Bool {
        image.version == memory.version(for: url)
    }

    private func isDue(_ cached: ImageDiskCache.Entry, at now: Date) -> Bool {
        revalidationPolicy.needsRevalidation(
            etag: cached.etag, validatedAt: cached.validatedAt, now: now,
            askedAt: sync.withLock { $0.askedAt })
    }

    /// Starts a background conditional request for bytes just served from
    /// the disk cache, when they are due (`ImageRevalidationPolicy`) and
    /// revalidation is not paused after the server could not be reached
    /// (`RevalidationBackoff`). One per URL at a time. Never delays the
    /// caller — it already has the cached bytes. True when one is under way.
    private func revalidateIfDue(url: URL, cached: ImageDiskCache.Entry, epoch: UInt64,
                                 generation: UInt64, configuration: Configuration) -> Bool {
        let now = Date()
        guard let etag = cached.etag, isDue(cached, at: now),
              revalidationBackoff.allows(at: now) else { return false }
        if let existing = revalidations[url] {
            if existing.epoch == epoch { return true }
            abortRevalidation(existing, url: url)
        }
        guard revalidations.count < Self.maxPendingRevalidations else { return false }
        let id = makeID()
        let job = RevalidationJob(id: id, epoch: epoch)
        revalidations[url] = job
        let cachedBytes = cached.data
        job.task = Task(priority: .utility) {
            let outcome = await self.conditionalFetch(
                id: id, url: url, etag: etag, configuration: configuration)
            await self.apply(outcome, url: url, cachedBytes: cachedBytes, epoch: epoch,
                             generation: generation, scope: configuration.scope)
            self.finishRevalidation(id: id, url: url)
        }
        return true
    }

    /// The `If-None-Match` request, on a revalidation slot at low priority.
    /// The pause is checked again once the slot is ours: stale covers read
    /// together queue up to `maxPendingRevalidations` behind two slots, and
    /// one already out may have found the server unreachable while the
    /// rest waited. Such a revalidation is dropped without a request; its
    /// bytes keep their stamp, so the next disk read asks again.
    private func conditionalFetch(id: UInt64, url: URL, etag: String,
                                  configuration: Configuration) async -> RevalidationOutcome {
        do {
            try await acquireSlot(.revalidation, ticket: id, priority: .low, seq: id,
                                  isPage: Self.isPage(url))
        } catch {
            return .abandoned
        }
        defer { releaseSlot(.revalidation) }
        guard revalidationBackoff.allows(at: Date()) else { return .abandoned }
        do {
            switch try await configuration.fetch(url, etag) {
            case .notModified: return .keep
            case .data(let data, let freshETag): return .replaced(data, etag: freshETag)
            }
        } catch {
            return Self.revalidationOutcome(of: error)
        }
    }

    private static func revalidationOutcome(of error: any Error) -> RevalidationOutcome {
        if error is CancellationError { return .abandoned }
        if let urlError = error as? URLError, urlError.code == .cancelled { return .abandoned }
        if let api = error as? APIError {
            switch api {
            case .status(let status), .unauthorized(let status):
                return RevalidationFailure.classify(status: status) == .answered
                    ? .keep : .unreachable
            case .decode, .protocolError:
                return .unreachable
            // The client was replaced (server or account switch) or the URL
            // belongs to the previous server: neither says anything about
            // this server's reachability, so the backoff and the disk stay
            // untouched — the epoch bump drops the job anyway.
            case .staleCredentialScope, .foreignOrigin:
                return .abandoned
            }
        }
        return .unreachable
    }

    /// Records what the revalidation learned — in the backoff, on disk,
    /// and (for replaced bytes) in memory. Nothing is written once the
    /// epoch moved on: the request ran under the previous account.
    private func apply(_ outcome: RevalidationOutcome, url: URL, cachedBytes: Data,
                       epoch: UInt64, generation: UInt64, scope: String) async {
        guard currentEpoch == epoch, !Task.isCancelled else { return }
        let disk = ImageDiskCache(root: diskRoot, scope: scope)
        let gate = diskGeneration
        let sync = self.sync
        switch outcome {
        case .abandoned:
            sync.withLock { _ = $0.rechecked.remove(url) }
        case .unreachable:
            sync.withLock { _ = $0.rechecked.remove(url) }
            recordUnreachable()
        case .keep:
            revalidationBackoff.recordSuccess()
            await Task.detached(priority: .utility) {
                guard sync.withLock({ $0.epoch }) == epoch else { return }
                disk.markValidated(url, at: Date(), generation: generation, gate: gate)
            }.value
        case .replaced(let fresh, let freshETag):
            let checkTrim = countWriteForTrim()
            let verdict = await Task.detached(priority: .utility) { () -> ReplaceVerdict in
                // A 200 that is not an image is a proxy or portal page,
                // not the server answering for this image.
                guard ImageDecoder.looksLikeImage(fresh) else { return .notAnImage }
                guard sync.withLock({ $0.epoch }) == epoch else { return .stale }
                let changed = fresh != cachedBytes
                let stored = disk.write(fresh, etag: freshETag, validatedAt: Date(), for: url,
                                        generation: generation, gate: gate)
                if !stored && changed {
                    // Do not keep serving bytes the server has replaced.
                    disk.remove(url, generation: generation, gate: gate)
                }
                return changed ? .changed : .unchanged
            }.value
            switch verdict {
            case .notAnImage:
                recordUnreachable()
            case .stale:
                break
            case .changed:
                revalidationBackoff.recordSuccess()
                // After the disk write: a load from now on reads the new
                // bytes, and a decode of the old ones still in flight is
                // refused by the memory cache.
                memory.invalidate(url)
                if ImageCacheClass.of(path: url.path) == .thumbnail {
                    await ImageRetry.shared.wasReplaced(url)
                }
            case .unchanged:
                revalidationBackoff.recordSuccess()
            }
            if checkTrim { await trimDiskIfNeeded() }
        }
    }

    private enum ReplaceVerdict: Sendable { case notAnImage, stale, changed, unchanged }

    /// A revalidation did not reach the server: pause them all. One that
    /// fails while the pause already holds was sent before it began (two
    /// run at once) — the same outage, so it does not lengthen the pause.
    private func recordUnreachable() {
        let now = Date()
        guard revalidationBackoff.allows(at: now) else { return }
        revalidationBackoff.recordFailure(at: now)
    }

    private func finishRevalidation(id: UInt64, url: URL) {
        if revalidations[url]?.id == id { revalidations[url] = nil }
    }

    private func abortRevalidation(_ job: RevalidationJob, url: URL) {
        if revalidations[url]?.id == job.id { revalidations[url] = nil }
        job.task?.cancel()
    }

    private func finishDataJob(id: UInt64, key: DataKey, epoch: UInt64,
                               result: Result<LoadedBytes, any Error>) {
        guard let job = dataJobs[key], job.id == id else { return }
        dataJobs[key] = nil
        job.graceTask?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        let current = currentEpoch == epoch
        for continuation in waiters.values {
            switch result {
            case .success(let bytes):
                if current {
                    continuation.resume(returning: bytes)
                } else {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                }
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private func cancelDataWaiter(key: DataKey, jobID: UInt64, waiterID: UInt64) async {
        guard let job = dataJobs[key], job.id == jobID,
              let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        guard job.waiters.isEmpty else { return }
        job.graceTask?.cancel()
        job.graceTask = Task {
            try? await Task.sleep(for: Self.orphanGrace)
            if Task.isCancelled { return }
            await self.abortDataJobIfOrphaned(key: key, jobID: jobID)
        }
    }

    private func abortDataJobIfOrphaned(key: DataKey, jobID: UInt64) async {
        guard let job = dataJobs[key], job.id == jobID, job.waiters.isEmpty else { return }
        abortDataJob(job)
    }

    private func abortDataJob(_ job: DataJob) {
        if dataJobs[job.key]?.id == job.id { dataJobs[job.key] = nil }
        job.task?.cancel()
        job.graceTask?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        for continuation in waiters.values {
            continuation.resume(throwing: ImagePipelineError.cancelled)
        }
    }

    /// After `configure`/`reset`: every job of an older epoch is cancelled
    /// and its waiters released with `.cancelled`. The revalidation pause
    /// is lifted too — the new scope may well be another server.
    private func abortStaleJobs() async {
        let epoch = currentEpoch
        for job in Array(decodeJobs.values) where job.epoch != epoch { abortDecodeJob(job) }
        for job in Array(dataJobs.values) where job.epoch != epoch { abortDataJob(job) }
        for (url, job) in revalidations where job.epoch != epoch {
            abortRevalidation(job, url: url)
        }
        revalidationBackoff.recordSuccess()
    }

    // MARK: - Concurrency slots

    private func withSlots<R>(_ kind: SlotKind, _ body: (inout SlotLimiter) -> R) -> R {
        switch kind {
        case .network: return body(&networkSlots)
        case .decode: return body(&decodeSlots)
        case .pieceDecode: return body(&pieceDecodeSlots)
        case .revalidation: return body(&revalidationSlots)
        }
    }

    /// Takes a slot, waiting in priority order when all are busy. A
    /// cancelled waiter leaves the queue and throws; a slot handed over to
    /// a task cancelled in the meantime is given straight back.
    private func acquireSlot(_ kind: SlotKind, ticket: UInt64, priority: ImagePriority,
                             seq: UInt64, isPage: Bool = false) async throws {
        if Task.isCancelled { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                // Free slot → take it now; otherwise queue. Deciding both
                // in one actor turn means a slot freed in between can
                // never be missed.
                let held = isPage && priority < .high && holdsPages
                let granted = withSlots(kind) { slots -> Bool in
                    if slots.running < slots.limit, !held {
                        slots.running += 1
                        return true
                    }
                    slots.waiting.append(SlotRequest(ticket: ticket, priority: priority,
                                                     seq: seq, isPage: isPage,
                                                     continuation: continuation))
                    return false
                }
                if granted { continuation.resume() }
            }
        } onCancel: {
            Task { await self.cancelSlotWait(kind, ticket: ticket) }
        }
        if Task.isCancelled {
            releaseSlot(kind)
            throw CancellationError()
        }
    }

    private func releaseSlot(_ kind: SlotKind) {
        let holding = holdsPages
        let next = withSlots(kind) { slots -> SlotRequest? in
            if let next = slots.popNext(holdingPages: holding) { return next }
            slots.running = max(slots.running - 1, 0)
            return nil
        }
        next?.continuation.resume()
    }

    /// Hands free slots to fetches a `PageHold` kept waiting: it ended, or
    /// their page came on screen.
    private func startWaitingFetches() {
        let holding = holdsPages
        for kind in [SlotKind.network, .revalidation] {
            let started = withSlots(kind) { slots -> [SlotRequest] in
                var out: [SlotRequest] = []
                while slots.running < slots.limit,
                      let next = slots.popNext(holdingPages: holding) {
                    slots.running += 1
                    out.append(next)
                }
                return out
            }
            for request in started { request.continuation.resume() }
        }
    }

    private func cancelSlotWait(_ kind: SlotKind, ticket: UInt64) async {
        let removed = withSlots(kind) { slots -> SlotRequest? in
            guard let i = slots.waiting.firstIndex(where: { $0.ticket == ticket }) else {
                return nil
            }
            return slots.waiting.remove(at: i)
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    // MARK: - Disk trim

    private func trimDiskIfNeeded() async {
        await startTrim()?.value
    }

    /// nil: one is running already.
    @discardableResult
    private func startTrim() -> Task<Void, Never>? {
        guard trim == nil else { return nil }
        let root = diskRoot
        let gate = diskGeneration
        let task = Task {
            await Task.detached(priority: .utility) {
                ImageDiskCache.trim(root: root, limit: ImagePipeline.diskLimitBytes,
                                    targetFraction: ImagePipeline.diskTrimFraction, gate: gate)
            }.value
            trim = nil
        }
        trim = task
        return task
    }

    // MARK: - Errors

    private static func map(_ error: any Error) -> ImagePipelineError {
        if let own = error as? ImagePipelineError { return own }
        if error is CancellationError { return .cancelled }
        if let api = error as? APIError {
            switch api {
            case .status(let status): return .unavailable(status: status)
            case .unauthorized(let status): return .unavailable(status: status)
            case .decode, .protocolError, .staleCredentialScope, .foreignOrigin:
                return .unavailable(status: nil)
            }
        }
        if let url = error as? URLError, url.code == .cancelled { return .cancelled }
        return .unavailable(status: nil)
    }
}
