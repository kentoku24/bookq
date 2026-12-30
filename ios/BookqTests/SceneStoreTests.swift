import BookqCore
import os
import SwiftUI
import XCTest
@testable import Bookq

/// `SceneStore`: where the picture on a 続きを読む card comes from, what is
/// asked of the server for it, and what the card shows without one.
@MainActor
final class SceneStoreTests: XCTestCase {
    private var root: URL!
    private var window: UIWindow?
    private var borrowsSharedPipeline = false
    private let scope = "scene.test|a@b"
    private let api = StubURLProtocol.api(host: "scene.test")
    private let progressScope = "scene-store.test|anon"

    override func setUp() async throws {
        StubURLProtocol.reset()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scenes-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        if borrowsSharedPipeline {
            await ImagePipeline.shared.clearDiskCache()
            ImagePipeline.shared.reset()
        }
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removeObject(
            forKey: ReadingProgressStore.storageKey(scope: progressScope))
        StubURLProtocol.reset()
    }

    // MARK: - A device

    private static let leaf = "S/1"

    private func node(_ pages: Int) -> TreeNode {
        TreeNode(name: "1", type: "folder",
                 children: (0..<pages).map { TreeNode(name: "\($0 + 1).jpg", type: "image") },
                 thumb: pages > 0 ? "1.jpg" : nil)
    }

    /// One device: its own disk, downloads and memory.
    private struct Device {
        let scenes: SceneStore
        let pipeline: ImagePipeline
        let disk: ImageDiskCache
        let downloads: OfflineFileIndex
    }

    private func device(facts: BookFacts? = nil) -> Device {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let diskRoot = dir.appendingPathComponent("disk", isDirectory: true)
        let downloads = OfflineFileIndex()
        downloads.update(root: dir.appendingPathComponent("downloads", isDirectory: true),
                         leaves: [Self.leaf: []])
        let pipeline = ImagePipeline(diskRoot: diskRoot, memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: nil)
        let api = api, scope = scope
        pipeline.configure(.init(
            scope: scope,
            fetch: { try await api.imageFetch(url: $0, ifNoneMatch: $1) },
            offlineFile: { downloads.candidateFile(for: $0) }))
        return Device(
            scenes: SceneStore(apiProvider: { api },
                               facts: { leaf in facts.flatMap { LeafFacts(leaf: leaf, book: $0) } },
                               scopeProvider: { scope }, pipeline: pipeline),
            pipeline: pipeline, disk: ImageDiskCache(root: diskRoot, scope: scope), downloads: downloads)
    }

    /// Bytes an earlier launch left, long due to be checked again.
    private func keep(_ data: Data, for url: URL, on device: Device) {
        let gate = ImageDiskGeneration()
        XCTAssertTrue(device.disk.write(data, etag: "\"v1\"", validatedAt: .distantPast, for: url,
                                        generation: gate.current, gate: gate))
    }

    private func request(_ device: Device, leaf: String = SceneStoreTests.leaf, page: Int,
                         of pages: Int = 5) -> SceneStore.Request? {
        device.scenes.request(leaf: leaf, page: page, node: node(pages),
                              size: ContinueShelf.cardSize(.compact), scale: 3)
    }

    /// The picture for page `page` (from 0) on a phone's card, nil for the cover.
    private func scene(_ device: Device, leaf: String = SceneStoreTests.leaf, page: Int,
                       of pages: Int = 5) async -> UIImage? {
        let request = request(device, leaf: leaf, page: page, of: pages)
        guard case .scene(let image) = await device.scenes.outcome(for: request) else { return nil }
        return image
    }

    /// Every request gets `body`, but only once the returned switch is on.
    private func silentServer(_ body: Data) -> OSAllocatedUnfairLock<Bool> {
        let answers = OSAllocatedUnfairLock(initialState: false)
        StubURLProtocol.asyncHandler = { _ in
            while !answers.withLock({ $0 }) { try? await Task.sleep(nanoseconds: 5_000_000) }
            return .init(status: 200, body: body)
        }
        return answers
    }

    /// Puts `view` on the screen. A window without the app's scene never
    /// commits SwiftUI's view removals.
    private func show<Content: View>(_ view: Content) throws -> UIHostingController<Content> {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
        return host
    }

    private func look(_ host: UIViewController) -> UIImage {
        let view: UIView = host.view
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }

    /// What is in the middle of the card. Neither: a mix, a grey or white.
    private enum Middle { case red, green, blue, neither }

    private func middle(_ card: UIViewController) -> Middle {
        guard let got = try? pixel(look(card)) else { return .neither }
        if got.r > max(got.g, got.b) + 60 { return .red }
        if got.g > max(got.r, got.b) + 60 { return .green }
        return got.b > max(got.r, got.g) + 60 ? .blue : .neither
    }

    /// The copy of the cover of `leaf` at width `w`.
    private func cover(_ leaf: String = SceneStoreTests.leaf, w: Int = 800) -> URL {
        api.thumbURL(folder: leaf, name: "1.jpg", w: w)
    }

    private var asked: [String] {
        StubURLProtocol.requests.map { rec in
            let url = rec.request.url
            return (url?.path ?? "") + (url?.query.map { "?" + $0 } ?? "")
        }
    }

    // MARK: - Pictures

    /// Bands of one colour, each as many rows as told, between white margins.
    private static func picture(width: Int, margin: Int = 0,
                                _ bands: [(color: UIColor, rows: Int)]) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: width, height: bands.reduce(0) { $0 + $1.rows })
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            var y = 0
            for band in bands {
                band.color.setFill()
                context.fill(CGRect(x: margin, y: y, width: width - 2 * margin, height: band.rows))
                y += band.rows
            }
        }
    }

    private static func plain(_ color: UIColor) -> Data { picture(width: 80, [(color, 120)]) }

    /// Green with dark lines in it, the only band here that has much change.
    private static func lively(_ rows: Int) -> [(color: UIColor, rows: Int)] {
        (0..<rows / 10).map { ($0 % 2 == 0 ? .green : UIColor(red: 0, green: 0.4, blue: 0, alpha: 1), 10) }
    }

    /// Three tiers, red, green and blue; only the green one has lines in it.
    private static let page = picture(width: 600, [(.red, 300)] + lively(300) + [(.blue, 300)])

    private func pixel(_ image: UIImage?, x: Double = 0.5, y: Double = 0.5,
                       line: UInt = #line) throws -> (r: Int, g: Int, b: Int) {
        let picture = try XCTUnwrap(image?.cgImage, "no picture", line: line)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
            bytesPerRow: picture.width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let column = min(Int(x * Double(picture.width)), picture.width - 1)
        let row = min(Int(y * Double(picture.height)), picture.height - 1)
        let at = (row * picture.width + column) * 4
        return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
    }

    private func assertColor(_ image: UIImage?, _ wanted: (r: Bool, g: Bool, b: Bool),
                             x: Double = 0.5, y: Double = 0.5, _ message: String = "",
                             line: UInt = #line) throws {
        let got = try pixel(image, x: x, y: y, line: line)
        for (value, isLit) in [(got.r, wanted.r), (got.g, wanted.g), (got.b, wanted.b)] {
            XCTAssertEqual(value > 80, isLit, "\(got) \(message)", line: line)
        }
    }

    private let red = (r: true, g: false, b: false)
    private let green = (r: false, g: true, b: false)
    private let blue = (r: false, g: false, b: true)

    // MARK: - The card

    func testCardSizeFollowsTheWidthClass() {
        XCTAssertEqual(ContinueShelf.cardSize(.compact), CGSize(width: 260, height: 146.25))
        XCTAssertEqual(ContinueShelf.cardSize(.regular), CGSize(width: 320, height: 180))
        XCTAssertEqual(ContinueShelf.cardSize(nil), CGSize(width: 260, height: 146.25))
    }

    // MARK: - Cutting

    func testTheChangeOfAKnownPicture() throws {
        var bytes = [UInt8](repeating: 0, count: 120 * 4 * 4)
        for y in 2..<4 {
            for x in stride(from: 1, to: 120, by: 2) { bytes[(y * 120 + x) * 4 + 1] = 255 }
        }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let picture = try XCTUnwrap(CGImage(
            width: 120, height: 4, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 480,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let change = SceneStore.change(in: picture)
        XCTAssertEqual(change.count, 4)
        for (got, wanted) in zip(change, [0, 0, 380.4, 252.9]) {
            XCTAssertEqual(got, wanted, accuracy: 0.1, "\(change)")
        }
    }

    /// The facts are used for the file they were measured on, whole or cut
    /// off at its foot, and for no other.
    func testFactsAboutAnotherShapeAreLeftOut() {
        let strip = PageFacts(name: "1.jpg", width: 240, height: 2400, cuts: [0.2, 0.5, 0.8])
        func crop(_ width: Int, _ height: Int) -> (crop: SceneCrop, visible: Double) {
            SceneStore.crop(facts: strip, picture: CGSize(width: width, height: height),
                            opensBook: false)
        }
        XCTAssertEqual(crop(480, 4800).visible, 1)
        XCTAssertEqual(crop(480, 4800).crop,
                       SceneCrop(pageWidth: 240, pageHeight: 2400, cuts: strip.cuts))
        XCTAssertEqual(crop(240, 960).visible, 0.4, accuracy: 0.0001)
        XCTAssertEqual(crop(240, 960).crop,
                       SceneCrop(pageWidth: 240, pageHeight: 2400, cuts: strip.cuts, visible: 0.4))
        XCTAssertEqual(crop(800, 1200).crop, SceneCrop(pageWidth: 800, pageHeight: 1200))
    }

    /// What the server measured reaches the picture: its margins, its tiers.
    func testTheFactsPickTheStrip() async throws {
        // The second tier starts at 0.15 of the page, and the lively band is
        // just as high as the strip, 0.3. Cut evenly, at 0, 0.3 and 0.6, no
        // strip is without red or blue: two have half of the band each.
        let thumb = Self.picture(width: 600, margin: 60,
                                 [(.red, 135)] + Self.lively(270) + [(.blue, 495)])
        StubURLProtocol.handler = { _ in .init(status: 200, body: thumb) }
        func facts(_ version: String) -> BookFacts {
            BookFacts(path: Self.leaf, pages: ["1.jpg", "2.jpg"].map {
                PageFacts(name: $0, version: version, width: 1000, height: 1500,
                          trim: PageMargins(left: 0.1, top: 0, right: 0.1, bottom: 0),
                          cuts: [0.15, 0.55])
            })
        }
        let measured = device(facts: facts("1"))
        let made = await scene(measured, page: 1)
        for (x, y) in [(0.5, 0.02), (0.5, 0.98), (0.01, 0.5), (0.99, 0.5)] {
            try assertColor(made, green, x: x, y: y, "at \(x), \(y)")
        }
        let unmeasured = await scene(device(), page: 1)
        try assertColor(unmeasured, red, y: 0.02)

        // A picture is made anew for a new version of the page.
        let ids = [measured, device(facts: facts("2")), device()].map { request($0, page: 1)?.id }
        XCTAssertEqual(Set(ids).count, 3)
    }

    /// Only the first page of the volume is a cover, not that of a later
    /// chapter.
    func testTheFirstPageOfTheVolumeIsCutAsACover() async throws {
        // A cover's strip is rows 158 to 495, the first tier's 0 to 337.
        let thumb = Self.picture(width: 600, [(.red, 150), (.blue, 355), (.red, 395)])
        StubURLProtocol.handler = { _ in .init(status: 200, body: thumb) }
        let page = PageFacts(name: "1.jpg", width: 600, height: 900, cuts: [0.5])
        let volume = BookFacts(path: "S", parts: [.init(path: "S/1", title: "1", pages: 1),
                                                  .init(path: "S/2", title: "2", pages: 1)],
                               pages: [page, page])
        let measured = device(facts: volume)
        for (name, made) in [("measured", await scene(measured, leaf: "S/1", page: 0)),
                             ("not measured", await scene(device(), page: 0))] {
            try assertColor(made, blue, y: 0.01, name)
            try assertColor(made, blue, y: 0.99, name)
        }
        let secondChapter = await scene(measured, leaf: "S/2", page: 0)
        try assertColor(secondChapter, red, y: 0.01)
        try assertColor(secondChapter, blue, y: 0.99)
    }

    /// `/thumb` shows only the top of a long page: 0.4 of this one.
    func testAStripIsFoundInACutOffThumbnail() async throws {
        // The second tier starts at 0.2 of the page, row 480 of the picture,
        // and its strip is 135 rows high.
        let thumb = Self.picture(width: 240, [(.red, 480)] + Self.lively(80) + [(.blue, 400)])
        StubURLProtocol.handler = { _ in .init(status: 200, body: thumb) }
        let facts = BookFacts(path: Self.leaf, pages: ["1.jpg", "2.jpg"].map {
            PageFacts(name: $0, width: 240, height: 2400, cuts: [0.2, 0.5, 0.8])
        })
        let made = await scene(device(facts: facts), page: 1)
        try assertColor(made, green, y: 0.02)
        try assertColor(made, green, y: 0.5)
        try assertColor(made, blue, y: 0.75)
    }

    // MARK: - Where the page comes from

    func testAPageOnTheDeviceNeedsNoNetwork() async throws {
        let view = api.pageURL(folder: Self.leaf, name: "2.jpg", original: false)
        let image = api.pageURL(folder: Self.leaf, name: "2.jpg", original: true)

        let downloaded = device()
        let file = try XCTUnwrap(downloaded.downloads.candidateFile(for: view))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Self.page.write(to: file)
        let seen = device(), seenOriginal = device()
        keep(Self.page, for: view, on: seen)
        keep(Self.page, for: image, on: seenOriginal)

        for (name, device) in [("downloaded", downloaded), ("/view", seen), ("/image", seenOriginal)] {
            let made = await scene(device, page: 1)
            XCTAssertEqual(made?.cgImage?.width, 780, name)
            XCTAssertEqual(made?.cgImage?.height, 439, name)
            try assertColor(made, green, name)
        }
        await settle()
        XCTAssertEqual(asked, [])
    }

    func testOtherwiseOnlyTheThumbnailIsAsked() async throws {
        let third = Self.plain(.red), fourth = Self.plain(.blue)
        StubURLProtocol.handler = { request in
            .init(status: 200, body: request.url?.path.hasSuffix("/3.jpg") == true ? third : fourth)
        }
        let device = device()
        let one = Task { await scene(device, page: 2) }, other = Task { await scene(device, page: 2) }
        let first = await one.value, same = await other.value
        try assertColor(first, red)
        XCTAssertTrue(first === same, "two cards made the same picture twice")
        let again = await scene(device, page: 2)
        XCTAssertTrue(first === again, "the picture was made again")
        XCTAssertEqual(asked, ["/thumb/S/1/3.jpg?w=800"])

        let next = await scene(device, page: 3)
        try assertColor(next, blue)
        await settle()
        XCTAssertEqual(asked, ["/thumb/S/1/3.jpg?w=800", "/thumb/S/1/4.jpg?w=800"])
    }

    func testWithoutFactsThePictureGivesTheShape() async throws {
        let (crop, visible) = SceneStore.crop(facts: nil, picture: CGSize(width: 800, height: 1200),
                                              opensBook: false)
        XCTAssertEqual(crop, SceneCrop(pageWidth: 1000, pageHeight: 1500))
        XCTAssertEqual(visible, 1)

        // Red as far down as the first strip goes. Green alone counts as
        // change, so there is none.
        let thumb = Self.picture(width: 800, [(.red, 450), (.blue, 750)])
        StubURLProtocol.handler = { _ in .init(status: 200, body: thumb) }
        let made = await scene(device(), page: 1)
        try assertColor(made, red, y: 0.01)
        try assertColor(made, red, y: 0.98)
        XCTAssertEqual(asked, ["/thumb/S/1/2.jpg?w=800"])
    }

    func testFailuresShowTheWholeCover() async throws {
        let notFound = StubURLProtocol.Response(status: 404, body: Data("{}".utf8))
        let noPicture = StubURLProtocol.Response(status: 200, body: Data("not a picture".utf8))
        // Where there is no such page, no other one may stand in for it: the
        // server would have a picture of any.
        let picture = StubURLProtocol.Response(status: 200, body: Self.plain(.red))
        let cases: [(name: String, answer: StubURLProtocol.Response, page: Int, pages: Int,
                     asked: [String])] = [
            ("404", notFound, 1, 3, ["/thumb/S/1/2.jpg?w=800"]),
            ("no picture", noPicture, 1, 3, ["/thumb/S/1/2.jpg?w=800"]),
            ("page 99 of 3", picture, 99, 3, []), ("page 4 of 3", picture, 3, 3, []),
            ("page before the first", picture, -1, 3, []), ("no pages", picture, 0, 0, []),
        ]
        for one in cases {
            StubURLProtocol.requests = []
            let answer = one.answer
            StubURLProtocol.handler = { _ in answer }
            let made = await scene(device(), page: one.page, of: one.pages)
            XCTAssertNil(made, one.name)
            XCTAssertEqual(asked, one.asked, one.name)
        }

        func cover(_ node: TreeNode?, _ widthClass: UserInterfaceSizeClass?, _ scale: CGFloat) -> URL? {
            ContinueShelf.coverURL(Self.leaf, node: node, api: api, widthClass: widthClass, scale: scale)
        }
        XCTAssertEqual(cover(node(3), .compact, 3), api.thumbURL(folder: "S/1", name: "1.jpg", w: 800))
        XCTAssertEqual(cover(node(3), .compact, 2), api.thumbURL(folder: "S/1", name: "1.jpg", w: 400))
        XCTAssertEqual(cover(node(3), .regular, 2), api.thumbURL(folder: "S/1", name: "1.jpg", w: 400))
        XCTAssertNil(cover(node(0), .compact, 3))
        XCTAssertNil(cover(nil, .compact, 3))
    }

    func testOfflineUsesWhatIsOnTheDevice() async throws {
        StubURLProtocol.failWith = .notConnectedToInternet
        let pageOnly = device(), thumbOnly = device()
        keep(Self.plain(.red), for: api.pageURL(folder: Self.leaf, name: "2.jpg", original: false),
             on: pageOnly)
        keep(Self.plain(.blue), for: api.thumbURL(folder: Self.leaf, name: "2.jpg", w: 800),
             on: thumbOnly)
        try assertColor(await scene(pageOnly, page: 1), red)
        try assertColor(await scene(thumbOnly, page: 1), blue)
        let neither = await scene(device(), page: 1)
        XCTAssertNil(neither)
    }

    // MARK: - Waiting for the server

    /// A server that says nothing, not even no: the card shows the copy of
    /// the cover until the page comes.
    func testTheCoverStandsInWhileTheServerIsSilent() async throws {
        let device = device()
        let answers = silentServer(Self.plain(.blue))
        keep(Self.plain(.red), for: cover(), on: device)
        let card = try show(SceneView(scenes: device.scenes, request: request(device, page: 1),
                                      coverURL: cover()))
        let coverIsUp = await eventually(within: 20) { middle(card) == .red }
        XCTAssertTrue(coverIsUp)
        XCTAssertEqual(asked, ["/thumb/S/1/2.jpg?w=800"], "the cover is a copy, not a request")

        answers.withLock { $0 = true }
        let pageIsUp = await eventually(within: 20) { middle(card) == .blue }
        XCTAssertTrue(pageIsUp)
        XCTAssertEqual(asked, ["/thumb/S/1/2.jpg?w=800"])
    }

    /// The copy may have been left by a screen that shows the cover at
    /// another width.
    func testTheCopyOfTheNearestWidthStandsIn() async throws {
        StubURLProtocol.failWith = .notConnectedToInternet
        let red = Self.plain(.red), blue = Self.plain(.blue)
        // On a 3x phone the card's own width is 800, on a 2x one 400.
        let cases: [(own: Int, copies: [Int: Data])] = [
            (800, [800: red, 400: blue, 200: blue]), (800, [400: red, 200: blue]), (800, [200: red]),
            (400, [800: red, 200: blue]), (400, [200: red]), (800, [:]),
        ]
        for (own, copies) in cases {
            let device = device()
            for (width, picture) in copies { keep(picture, for: cover(w: width), on: device) }
            StubURLProtocol.requests = []
            var told: [UIImage?] = []
            let outcome = await device.scenes.outcome(
                for: request(device, page: 1), cover: cover(w: own)) { told.append($0) }
            guard case .cover = outcome else { return XCTFail("a scene out of nothing") }
            let message = "\(own) of \(copies.keys.sorted())"
            XCTAssertEqual(told.count, 1, message)
            if !copies.isEmpty {
                try assertColor(told.first ?? nil, self.red, message)
            } else {
                XCTAssertNil(told.first ?? nil, message)
            }
            XCTAssertEqual(asked, ["/thumb/S/1/2.jpg?w=800"], message)
        }
    }

    /// Nobody waits for the server when the page's `/thumb` is here.
    func testTheCoverDoesNotStandInForACopyOfThePage() async throws {
        let device = device()
        keep(Self.plain(.blue), for: api.thumbURL(folder: Self.leaf, name: "2.jpg", w: 800),
             on: device)
        keep(Self.plain(.red), for: cover(), on: device)
        var told = 0
        let outcome = await device.scenes.outcome(for: request(device, page: 1),
                                                  cover: cover()) { _ in told += 1 }
        guard case .scene(let made) = outcome else { return XCTFail("no scene") }
        try assertColor(made, blue)
        XCTAssertEqual(told, 0)
    }

    /// The page cannot be had after all: the copy that stood in stays, and
    /// makes room only for the cover itself.
    func testTheCopyStaysUntilTheCoverIsHere() async throws {
        let device = device()
        keep(Self.plain(.red), for: cover(w: 400), on: device)
        let answers = OSAllocatedUnfairLock(initialState: (page: false, cover: false))
        StubURLProtocol.asyncHandler = { _ in
            while !answers.withLock({ $0.page }) { try? await Task.sleep(nanoseconds: 5_000_000) }
            return .init(status: 404, body: Data("{}".utf8))
        }
        // `RemoteImageView` loads through the app's own pipeline.
        borrowsSharedPipeline = true
        let blue = Self.plain(.blue), covers = OSAllocatedUnfairLock(initialState: [URL]())
        ImagePipeline.shared.configure(.init(scope: "scene-\(UUID().uuidString)", fetch: { url, _ in
            covers.withLock { $0.append(url) }
            while !answers.withLock({ $0.cover }) { try await Task.sleep(nanoseconds: 5_000_000) }
            return .data(blue, etag: nil)
        }))
        let card = try show(SceneView(scenes: device.scenes, request: request(device, page: 1),
                                      coverURL: cover()))
        let copyIsUp = await eventually(within: 20) { middle(card) == .red }
        XCTAssertTrue(copyIsUp)
        XCTAssertEqual(covers.withLock { $0 }, [], "the server is asked for the page first")

        answers.withLock { $0.page = true }
        let hasFailed = await eventually(within: 20) {
            _ = look(card)
            return covers.withLock { $0 } == [cover()]
        }
        XCTAssertTrue(hasFailed)
        for _ in 0..<5 {
            XCTAssertEqual(middle(card), .red, "the copy went before the cover came")
            await settle(0.05)
        }
        answers.withLock { $0.cover = true }
        let coverIsUp = await eventually(within: 20) { middle(card) == .blue }
        XCTAssertTrue(coverIsUp)
    }

    /// Reading on while the server is silent: the scene of the page before
    /// must not pass for the new one, with a cover to show or without.
    func testTheSceneOfThePageBeforeIsNotKept() async throws {
        let answers = silentServer(Self.plain(.green))
        defer { answers.withLock { $0 = true } }
        for hasCover in [true, false] {
            let device = device()
            keep(Self.plain(.blue), for: api.pageURL(folder: Self.leaf, name: "2.jpg", original: false),
                 on: device)
            if hasCover { keep(Self.plain(.red), for: cover(), on: device) }
            func card(_ page: Int) -> SceneView {
                SceneView(scenes: device.scenes, request: request(device, page: page), coverURL: cover())
            }
            let host = try show(card(1))
            let sceneIsUp = await eventually(within: 20) { middle(host) == .blue }
            XCTAssertTrue(sceneIsUp)
            host.rootView = card(2)
            let isGone = await eventually(within: 20) { middle(host) == (hasCover ? .red : .neither) }
            XCTAssertTrue(isGone, hasCover ? "with a cover" : "without a cover")
        }
    }

    /// The library has another cover for the book now.
    func testTheCopyOfAnEarlierCoverIsNotKept() async throws {
        let answers = silentServer(Self.plain(.blue))
        defer { answers.withLock { $0 = true } }
        let device = device()
        keep(Self.plain(.red), for: cover(), on: device)
        keep(Self.plain(.green), for: cover("S/2"), on: device)
        func card(_ cover: URL?) -> SceneView {
            SceneView(scenes: device.scenes, request: request(device, page: 1), coverURL: cover)
        }
        let host = try show(card(cover()))
        for (next, wanted) in [(cover(), Middle.red), (cover("S/2"), .green), (cover("S/3"), .neither),
                               (cover(), .red), (nil, .neither)] {
            host.rootView = card(next)
            let isUp = await eventually(within: 20) { middle(host) == wanted }
            XCTAssertTrue(isUp, "\(next?.path ?? "no cover") is not \(wanted)")
        }
    }

    /// One of two cards with the same picture goes: the other still gets it.
    func testAPictureIsMadeAsLongAsACardWaits() async throws {
        let answers = silentServer(Self.plain(.blue))
        let device = device()
        let gone = Task { await scene(device, page: 1) }, stays = Task { await scene(device, page: 1) }
        let isAsked = await eventually { asked.count == 1 }
        XCTAssertTrue(isAsked)
        gone.cancel()
        await settle()
        answers.withLock { $0 = true }
        try assertColor(await stays.value, blue)
        XCTAssertEqual(asked, ["/thumb/S/1/2.jpg?w=800"])
    }

    /// The only card goes and comes back, scrolled out of view and in.
    func testAStoppedPictureIsMadeWhenItIsAskedForAgain() async throws {
        let answers = silentServer(Self.plain(.blue))
        let device = device()
        let gone = Task { await scene(device, page: 1) }
        let isAsked = await eventually { asked.count == 1 }
        XCTAssertTrue(isAsked)
        gone.cancel()
        // Comes back only when the work has stopped: the server says nothing.
        let stopped = await gone.value
        XCTAssertNil(stopped)
        let again = Task { await scene(device, page: 1) }
        answers.withLock { $0 = true }
        try assertColor(await again.value, blue)
    }

    // MARK: - Hidden works

    /// A library with the works Secret, hidden and read last, and Shown.
    private struct Shelf {
        let library: LibraryStore
        let visibility: VisibilityStore
        let progress: ReadingProgressStore

        @MainActor var items: [ContinueShelf.Item] {
            ContinueShelf.items(progress: progress, library: library, visibility: visibility,
                                isOnline: true)
        }

        @MainActor func request(_ item: ContinueShelf.Item, _ device: Device) -> SceneStore.Request? {
            device.scenes.request(leaf: item.path, page: item.entry.page,
                                  node: library.node(at: item.path),
                                  size: ContinueShelf.cardSize(.compact), scale: 3)
        }
    }

    private func shelf() async -> Shelf {
        let page = Self.plain(.red)
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes":
            ["Secret", "Shown"].map { name in
                ["name": name, "type": "folder", "children": (1...3).map {
                    ["name": "\($0).jpg", "type": "image"]
                }] as [String: Any]
            }])
        StubURLProtocol.handler = { request in
            request.url?.path == "/api/v1/tree" ? tree : .init(status: 200, body: page)
        }
        let library = LibraryStore(api: api)
        await library.load()
        try? FileManager.default.removeItem(at: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LibraryStore.snapshotFileName(host: "scene.test")))
        let visibility = VisibilityStore(apiProvider: { nil },
                                         cacheDir: root.appendingPathComponent("visibility"))
        visibility.testApply(owner: "o", revision: 1, roots: ["Secret"])
        let progress = ReadingProgressStore(scopeProvider: { [progressScope] in progressScope })
        progress.mergeRemote(path: "Secret", page: 1, total: 3, ts: 2)
        progress.mergeRemote(path: "Shown", page: 1, total: 3, ts: 1)
        return Shelf(library: library, visibility: visibility, progress: progress)
    }

    func testAHiddenWorkHasNoCardAndNoRequest() async throws {
        let shelf = await shelf(), device = device()
        func show() async -> [String] {
            let items = shelf.items
            for item in items {
                _ = await device.scenes.outcome(for: shelf.request(item, device))
            }
            return items.map(\.path)
        }
        let normal = await show()
        XCTAssertEqual(normal, ["Shown"])
        XCTAssertEqual(asked.filter { $0.contains("Secret") }, [])
        XCTAssertEqual(asked.filter { $0.contains("Shown") }, ["/thumb/Shown/2.jpg?w=800"])

        shelf.visibility.showAll = true
        let all = await show()
        XCTAssertEqual(all, ["Secret", "Shown"])
        XCTAssertEqual(asked.filter { $0.contains("Secret") }, ["/thumb/Secret/2.jpg?w=800"])
    }

    /// The cards of a shelf, as SwiftUI adds and removes them.
    private struct Cards: View {
        let shelf: Shelf
        let device: Device
        @ObservedObject var visibility: VisibilityStore

        var body: some View {
            VStack {
                ForEach(shelf.items) { item in
                    SceneView(scenes: device.scenes, request: shelf.request(item, device),
                              coverURL: nil)
                        .frame(width: 260, height: 146.25)
                }
            }
        }
    }

    /// The hidden work's card asked for its picture and waits in line when
    /// 全表示 is turned off: the request must not go out any more.
    func testTurningShowAllOffStopsTheRequestInLine() async throws {
        let shelf = await shelf(), device = device()
        let answers = silentServer(Self.plain(.red))
        StubURLProtocol.requests = []
        let slots = ImagePipeline.networkConcurrency
        for i in 0..<slots {
            let url = api.thumbURL(folder: "Busy", name: "\(i).jpg", w: 400)
            Task { _ = try? await device.pipeline.image(ImageRequest(url: url, target: .original)) }
        }
        let isBusy = await eventually { asked.count == slots }
        XCTAssertTrue(isBusy)

        func lineBecomes(_ names: [String]) async -> Bool {
            let wanted = Set(names.map { api.thumbURL(folder: $0, name: "2.jpg", w: 800) })
            for _ in 0..<500 {
                if Set(await device.pipeline.queuedURLs) == wanted { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }
        shelf.visibility.showAll = true
        _ = try show(Cards(shelf: shelf, device: device, visibility: shelf.visibility))
        let bothWait = await lineBecomes(["Secret", "Shown"])
        XCTAssertTrue(bothWait)
        shelf.visibility.showAll = false
        let onlyShownWaits = await lineBecomes(["Shown"])
        XCTAssertTrue(onlyShownWaits)
        XCTAssertEqual(asked.count, slots, "a slot was free all along")

        answers.withLock { $0 = true }
        let isShownAsked = await eventually { asked.contains("/thumb/Shown/2.jpg?w=800") }
        XCTAssertTrue(isShownAsked, "the card that stays gets its picture")
        await settle()
        XCTAssertEqual(asked.filter { $0.contains("Secret") }, [])
    }
}
