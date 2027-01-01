import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// Solid and patterned pictures, and reading their pixels back.
enum TestPicture {
    typealias RGB = [Int]

    /// A colour of its own for each page of a book.
    static func color(_ page: Int) -> RGB {
        [40 + page * 22, 210 - page * 18, page.isMultiple(of: 2) ? 60 : 190]
    }

    static func jpeg(_ color: RGB, size: CGSize) -> Data {
        jpeg(size: size) { ctx in
            fill(color, CGRect(origin: .zero, size: size), ctx)
        }
    }

    /// 3 × 4 fields of different colours: wherever the picture is cut or
    /// moved, some point of it changes colour.
    static func fields(size: CGSize) -> Data {
        jpeg(size: size) { ctx in
            for row in 0..<4 {
                for column in 0..<3 {
                    fill(field(column: column, row: row),
                         CGRect(x: size.width * CGFloat(column) / 3,
                                y: size.height * CGFloat(row) / 4,
                                width: size.width / 3, height: size.height / 4), ctx)
                }
            }
        }
    }

    static func field(column: Int, row: Int) -> RGB {
        [60 + column * 70, 50 + row * 50, 200 - (row + column) * 25]
    }

    private static func fill(_ color: RGB, _ rect: CGRect, _ ctx: CGContext) {
        ctx.setFillColor(red: CGFloat(color[0]) / 255, green: CGFloat(color[1]) / 255,
                         blue: CGFloat(color[2]) / 255, alpha: 1)
        ctx.fill(rect)
    }

    static var format: UIGraphicsImageRendererFormat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return format
    }

    private static func jpeg(size: CGSize, _ draw: (CGContext) -> Void) -> Data {
        UIGraphicsImageRenderer(size: size, format: format)
            .jpegData(withCompressionQuality: 1) { draw($0.cgContext) }
    }

    /// `/api/v1/book-previews` for these pictures; nil = a page without one.
    static func pack(_ pictures: [Data?]) -> Data {
        var out = Data()
        for value in [pictures.count] + pictures.map({ $0?.count ?? 0 }) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { out.append(contentsOf: $0) }
        }
        return pictures.reduce(into: out) { $0.append($1 ?? Data()) }
    }

    /// The pixels of an image at scale 1.
    struct Pixels {
        let width: Int
        let height: Int
        private var bytes: [UInt8]

        init?(_ image: UIImage) {
            guard let cg = image.cgImage else { return nil }
            width = cg.width
            height = cg.height
            bytes = [UInt8](repeating: 0, count: width * height * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: &bytes, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        subscript(x: Int, y: Int) -> RGB {
            let i = (y * width + x) * 4
            return [Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2])]
        }

        func isAt(_ x: Int, _ y: Int, _ color: RGB, within tolerance: Int = 3) -> Bool {
            zip(self[x, y], color).allSatisfy { abs($0 - $1) <= tolerance }
        }

        /// The smallest rect around every pixel of `color`.
        func bounds(of color: RGB) -> (x: ClosedRange<Int>, y: ClosedRange<Int>)? {
            var xs: (Int, Int)?, ys: (Int, Int)?
            for y in 0..<height {
                for x in 0..<width where isAt(x, y, color) {
                    xs = (min(xs?.0 ?? x, x), max(xs?.1 ?? x, x))
                    ys = (min(ys?.0 ?? y, y), y)
                }
            }
            guard let xs, let ys else { return nil }
            return (xs.0...xs.1, ys.0...ys.1)
        }
    }

    /// The colour in the middle of `image`.
    static func middle(of image: UIImage?) -> RGB? {
        image.flatMap(Pixels.init).map { $0[$0.width / 2, $0.height / 2] }
    }
}

/// Answers `/works`, `/book` and `/book-previews` for made-up volumes, and
/// the page images of an `ImagePipeline`.
final class PreviewServer: Sendable {
    struct Volume: Sendable {
        var path: String
        /// Chapter folders and how many pages (`p00.jpg` …) each has.
        var chapters: [(leaf: String, pages: Int)]
        /// Pages that are not `pageSize`, by number inside their chapter.
        var sizes: [Int: CGSize] = [:]
        /// `lean` of the pages, by number in the volume.
        var leans: [Int: Double] = [:]
        /// The margins of every page: left, top, right, bottom.
        var trim: [Double] = [0, 0, 0, 0]

        init(_ path: String, chapters: [(leaf: String, pages: Int)]) {
            self.path = path
            self.chapters = chapters
        }

        /// A volume that is its own only chapter.
        init(_ path: String, pages: Int) { self.init(path, chapters: [(path, pages)]) }

        var pageCount: Int { chapters.reduce(0) { $0 + $1.pages } }
    }

    enum PageAnswer: Sendable {
        /// Never, until the answer is set to something else.
        case held
        case image(Data)
        case status(Int)
        case unreachable
    }

    /// What `/book` answers: it knows nothing of the volume, is still
    /// measuring it, or is done.
    enum Facts: Sendable { case none, unfinished, complete }

    /// What `/images` answers: nothing, nothing yet, or the size of every page.
    enum Sizes: Sendable { case none, held, known }

    typealias PreviewAnswer = @Sendable (_ book: String, _ asked: Int) async
        -> StubURLProtocol.Response

    static let pageSize = CGSize(width: 780, height: 1130)

    private struct State: Sendable {
        var pages: [String: PageAnswer] = [:]
        var pageRequests: [String] = []
        var asked: [String: Int] = [:]
        var previews: PreviewAnswer
        var facts = Facts.complete
        var sizes = Sizes.none
    }

    let volumes: [Volume]
    private let state: OSAllocatedUnfairLock<State>

    init(_ volumes: [Volume]) {
        self.volumes = volumes
        let packs = Dictionary(uniqueKeysWithValues: volumes.map {
            ($0.path, Self.pack(of: $0))
        })
        state = OSAllocatedUnfairLock(initialState: State(previews: { book, _ in
            .init(status: 200, body: packs[book] ?? Data(), headers: ["ETag": "\"one\""])
        }))
    }

    /// Page `n` of the volume in `TestPicture.color(n + shift)`.
    static func pack(of volume: Volume, shift: Int = 0) -> Data {
        TestPicture.pack((0..<volume.pageCount).map {
            TestPicture.jpeg(TestPicture.color($0 + shift), size: CGSize(width: 240, height: 348))
        })
    }

    /// Makes `StubURLProtocol` answer for this server.
    func start() {
        StubURLProtocol.reset()
        StubURLProtocol.asyncHandler = { [self] request in await answer(request) }
    }

    /// How `/book-previews` is answered from now on.
    func answerPreviews(_ answer: @escaping PreviewAnswer) {
        state.withLock { $0.previews = answer }
    }

    /// How `/book` is answered from now on.
    func answerFacts(_ facts: Facts) {
        state.withLock { $0.facts = facts }
    }

    /// How `/images` is answered from now on.
    func answerSizes(_ sizes: Sizes) {
        state.withLock { $0.sizes = sizes }
    }

    private func answer(_ request: URLRequest) async -> StubURLProtocol.Response {
        let missing = StubURLProtocol.Response(status: 404, body: Data("{}".utf8))
        guard let url = request.url else { return missing }
        let book = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "path" }?.value
        switch url.path {
        case "/api/v1/works":
            return StubURLProtocol.json(["works": volumes.map { volume in
                ["id": volume.path, "title": volume.path, "books": [
                    ["path": volume.path, "label": volume.path, "kind": "volume",
                     "pages": volume.pageCount, "parts": Self.parts(volume)] as [String: Any]]]
                    as [String: Any]
            }])
        case "/api/v1/book":
            let facts = state.withLock { $0.facts }
            guard facts != .none, let volume = volumes.first(where: { $0.path == book })
            else { return missing }
            return StubURLProtocol.json([
                "path": volume.path, "complete": facts == .complete, "parts": Self.parts(volume),
                "pages": volume.chapters.flatMap { chapter in
                    (0..<chapter.pages).map { page in
                        let size = volume.sizes[page] ?? Self.pageSize
                        return ["n": Self.name(page), "v": "1", "w": Int(size.width),
                                "h": Int(size.height), "trim": volume.trim] as [String: Any]
                    }
                }.enumerated().map { number, page in
                    page.merging(["lean": volume.leans[number] ?? 0]) { $1 }
                }])
        case "/api/v1/images":
            while state.withLock({ $0.sizes }) == .held, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            // Of volumes that are one chapter.
            let folder = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "folder" }?.value
            guard state.withLock({ $0.sizes }) == .known, let folder,
                  let volume = volumes.first(where: { $0.path == folder }) else { return missing }
            let sizes = (0..<volume.pageCount).map { volume.sizes[$0] ?? Self.pageSize }
            return StubURLProtocol.json([
                "folder": folder, "images": sizes.indices.map(Self.name),
                "sizes": sizes.map { ["w": Int($0.width), "h": Int($0.height)] }])
        case "/api/v1/book-previews":
            guard let book else { return missing }
            let (respond, asked) = state.withLock { s in
                s.asked[book, default: 0] += 1
                return (s.previews, s.asked[book, default: 0])
            }
            return await respond(book, asked)
        default:
            return missing
        }
    }

    private static func parts(_ volume: Volume) -> [[String: Any]] {
        volume.chapters.map { ["path": $0.leaf, "title": $0.leaf, "pages": $0.pages] }
    }

    static func name(_ page: Int) -> String { String(format: "p%02d.jpg", page) }

    // MARK: Requests

    /// Requests for the previews of `book`, in order.
    @MainActor
    func previewRequests(_ book: String) -> [URLRequest] {
        StubURLProtocol.requests.map(\.request).filter {
            guard let url = $0.url, url.path == "/api/v1/book-previews" else { return false }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "path" }?.value == book
        }
    }

    // MARK: Page images

    /// What `path` (`/view/Book/p00.jpg`), or everything under it, is
    /// answered with. Unset pages are held.
    func set(_ path: String, _ answer: PageAnswer) {
        state.withLock { $0.pages[path] = answer }
    }

    /// Paths the pipeline fetched, in order.
    var pageRequests: [String] { state.withLock { $0.pageRequests } }

    func fetch(_ url: URL) async throws -> ImageFetchResult {
        state.withLock { $0.pageRequests.append(url.path) }
        while true {
            let answer = state.withLock { s in
                s.pages.filter { url.path.hasPrefix($0.key) }
                    .max { $0.key.count < $1.key.count }?.value ?? .held
            }
            switch answer {
            case .held: try await Task.sleep(nanoseconds: 5_000_000)
            case .image(let data): return .data(data, etag: nil)
            case .status(let status): throw APIError.status(status)
            case .unreachable: throw URLError(.notConnectedToInternet)
            }
        }
    }
}

/// A reader and the stores it reads from, on a device of its own (a
/// temporary directory). Making a second one with the same `device` is the
/// next launch of the app there.
@MainActor
final class PreviewHarness {
    static let size = CGSize(width: 390, height: 844)

    private final class Account { var scope = "" }

    let device: URL
    let server: PreviewServer
    private let account = Account()
    /// Whom the stores work for. Setting it is the switch of an account:
    /// nobody tells the stores.
    var scope: String {
        get { account.scope }
        set { account.scope = newValue }
    }
    let clock = ManualClock()
    let api = StubURLProtocol.api(host: "previews.test")
    let pipeline: ImagePipeline
    let facts: BookFactsStore
    let previews: PreviewStore
    let offline: OfflineStore
    let progress: ReadingProgressStore
    /// White paper: pictures are compared as the server sent them.
    let prefs: ReaderPreferences
    private let suiteName: String
    private(set) var opened: [(ReaderSession, ReaderPagerController)] = []

    static func makeDevice() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("previews-\(UUID().uuidString)", isDirectory: true)
    }

    /// `pipeline`: the shared one for what draws with `RemoteImageView`.
    init(_ server: PreviewServer, device: URL, pipeline shared: ImagePipeline? = nil) {
        self.server = server
        self.device = device
        let account = account
        account.scope = "previews.test|\(device.lastPathComponent)"
        suiteName = "previews-\(UUID().uuidString)"
        prefs = ReaderPreferences(defaults: UserDefaults(suiteName: suiteName)!)
        prefs.paper = .white
        progress = ReadingProgressStore(scopeProvider: { account.scope })
        pipeline = shared ?? ImagePipeline(
            diskRoot: device.appendingPathComponent("images"),
            memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
        pipeline.configure(ImagePipeline.Configuration(
            scope: account.scope, fetch: { url, _ in try await server.fetch(url) }))
        let api = api, clock = clock
        offline = OfflineStore(apiProvider: { nil }, scopeProvider: { account.scope },
                               root: device.appendingPathComponent("offline"))
        facts = BookFactsStore(apiProvider: { api }, scopeProvider: { account.scope },
                               root: device.appendingPathComponent("facts"),
                               // Its own pauses are not what is tested here.
                               sleep: { _ in try await Task.sleep(nanoseconds: 50_000_000) })
        previews = PreviewStore(apiProvider: { api }, scopeProvider: { account.scope }, facts: facts,
                                pipeline: pipeline, sleep: { try await clock.sleep($0) })
    }

    /// Ends the readers and forgets what they left outside `device`.
    func end() {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        pipeline.reset()
        UserDefaults().removePersistentDomain(forName: suiteName)
        for key in [ReadingProgressStore.storageKey(scope: scope),
                    ReadingProgressStore.v1StorageKey(scope: scope)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Opens `path` of a library with the server's chapters, laid out in
    /// portrait. Turns jump, so each step of a test is deterministic.
    /// `isThere`: which of its volumes the shelf has by now, to read on into.
    func openReader(_ path: String, withPreviews: Bool = true, scale: CGFloat = 2,
                    originalImages: Bool = false, external: ExternalDisplayStore? = nil,
                    isThere: ((String) -> Bool)? = nil)
        async throws -> (ReaderSession, ReaderPagerController) {
        let session = makeSession(path, withPreviews: withPreviews, originalImages: originalImages,
                                  external: external, isThere: isThere)
        session.setDisplayScale(scale)
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        await session.load(viewport: Self.size)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: Self.size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    /// Not loaded yet, for who shows it in a `ReaderSessionView`.
    func makeSession(_ path: String, withPreviews: Bool = true, originalImages: Bool = false,
                     external: ExternalDisplayStore? = nil,
                     isThere: ((String) -> Bool)? = nil) -> ReaderSession {
        let tree = tree()
        return ReaderSession(
            path: path,
            deps: .init(api: api, tree: tree, progress: progress, offline: offline,
                        originalImages: originalImages, external: external, pipeline: pipeline,
                        bookFacts: facts, previews: withPreviews ? previews : nil,
                        readingOrder: { path in
                            isThere.map { ReadingOrder(for: path, in: tree, isVisible: $0) }
                        }),
            prefs: prefs)
    }

    /// The library with the server's chapters.
    func tree() -> [TreeNode] {
        var root = TreeNode(name: "", type: "folder", children: [])
        func insert(_ names: ArraySlice<Substring>, pages: Int, into node: inout TreeNode) {
            guard let name = names.first else {
                node.children = (0..<pages).map {
                    TreeNode(name: PreviewServer.name($0), type: "image")
                }
                return
            }
            var children = node.children ?? []
            if !children.contains(where: { $0.name == String(name) }) {
                children.append(TreeNode(name: String(name), type: "folder", children: []))
            }
            let i = children.firstIndex { $0.name == String(name) }!
            insert(names.dropFirst(), pages: pages, into: &children[i])
            node.children = children
        }
        for chapter in server.volumes.flatMap(\.chapters) {
            insert(chapter.leaf.split(separator: "/")[...], pages: chapter.pages, into: &root)
        }
        return root.children ?? []
    }

    /// The page view showing global page `idx`, if laid out.
    func pageView(_ idx: Int, _ session: ReaderSession,
                  _ controller: ReaderPagerController) -> PageImageView? {
        guard let url = session.pageURL(idx) else { return nil }
        return controller.pagerScrollView.subviews
            .compactMap { $0 as? SpreadView }
            .flatMap { $0.subviews.compactMap { $0 as? PageImageView } }
            .first { $0.request?.url == url }
    }

    /// The kept pack of `book`, as the image cache holds it.
    func keptPack(_ book: String) -> ImageDiskCache.Entry? {
        ImageDiskCache(root: pipeline.diskRoot, scope: scope).read(api.bookPreviewsURL(path: book))
    }

    /// Has the device keep the facts of these volumes, as an earlier
    /// reading would have.
    func keepFacts(_ books: String...) async {
        for book in books {
            guard let leaf = server.volumes.first(where: { $0.path == book })?.chapters.first?.leaf
            else { continue }
            facts.open(leaf, onScreen: true)
            let arrived = await eventually { self.facts.facts(for: leaf) != nil }
            XCTAssertTrue(arrived, "no facts for \(book)")
            facts.close(leaf)
        }
    }

    /// The same for the previews of a volume whose facts are kept.
    func keepPack(_ book: String) async {
        guard let leaf = server.volumes.first(where: { $0.path == book })?.chapters.first?.leaf
        else { return }
        previews.open(leaf)
        let arrived = await eventually { self.keptPack(book) != nil }
        XCTAssertTrue(arrived, "no pack for \(book)")
        previews.close(leaf)
    }
}
