import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// `SceneStore`: where the picture on a 続きを読む card comes from, what is
/// asked of the server for it, and what the card shows without one.
@MainActor
final class SceneStoreTests: XCTestCase {
    private var root: URL!
    private let scope = "scene.test|a@b"
    private let api = StubURLProtocol.api(host: "scene.test")
    private let progressScope = "scene-store.test|anon"

    override func setUp() async throws {
        StubURLProtocol.reset()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scenes-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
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
            disk: ImageDiskCache(root: diskRoot, scope: scope), downloads: downloads)
    }

    /// Bytes an earlier launch left, long due to be checked again.
    private func keep(_ data: Data, for url: URL, on device: Device) {
        let gate = ImageDiskGeneration()
        XCTAssertTrue(device.disk.write(data, etag: "\"v1\"", validatedAt: .distantPast, for: url,
                                        generation: gate.current, gate: gate))
    }

    /// The picture for page `page` (from 0) on a phone's card, nil for the cover.
    private func scene(_ device: Device, page: Int, of pages: Int = 5) async -> UIImage? {
        let request = device.scenes.request(leaf: Self.leaf, page: page, node: node(pages),
                                            size: ContinueShelf.cardSize(.compact), scale: 3)
        guard case .scene(let image) = await device.scenes.outcome(for: request) else { return nil }
        return image
    }

    private var asked: [String] {
        StubURLProtocol.requests.map { rec in
            let url = rec.request.url
            return (url?.path ?? "") + (url?.query.map { "?" + $0 } ?? "")
        }
    }

    // MARK: - Pictures

    /// Bands of one colour, each as many rows as told.
    private static func picture(width: Int, _ bands: [(color: UIColor, rows: Int)]) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: width, height: bands.reduce(0) { $0 + $1.rows })
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            var y = 0
            for band in bands {
                band.color.setFill()
                context.fill(CGRect(x: 0, y: y, width: width, height: band.rows))
                y += band.rows
            }
        }
    }

    private static func plain(_ color: UIColor) -> Data { picture(width: 80, [(color, 120)]) }

    /// Three tiers, red, green and blue; only the green one has lines in it.
    private static let page = picture(
        width: 600,
        [(.red, 300)] + (0..<30).map { ($0 % 2 == 0 ? .green : UIColor(red: 0, green: 0.4, blue: 0, alpha: 1), 10) }
            + [(.blue, 300)])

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
                             y: Double = 0.5, _ message: String = "",
                             line: UInt = #line) throws {
        let got = try pixel(image, y: y, line: line)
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
        let cases: [(name: String, answer: StubURLProtocol.Response, page: Int, pages: Int)] = [
            ("404", notFound, 1, 3), ("no picture", noPicture, 1, 3),
            ("page 99 of 3", noPicture, 99, 3), ("no pages", noPicture, 0, 0),
        ]
        for one in cases {
            let answer = one.answer
            StubURLProtocol.handler = { _ in answer }
            let made = await scene(device(), page: one.page, of: one.pages)
            XCTAssertNil(made, one.name)
        }
        let before = device().scenes.request(leaf: Self.leaf, page: -1, node: node(3),
                                             size: ContinueShelf.cardSize(nil), scale: 3)
        XCTAssertNil(before, "a page before the first")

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

    // MARK: - Hidden works

    func testAHiddenWorkHasNoCardAndNoRequest() async throws {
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
        defer {
            try? FileManager.default.removeItem(at: FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(LibraryStore.snapshotFileName(host: "scene.test")))
        }
        let visibility = VisibilityStore(apiProvider: { nil },
                                         cacheDir: root.appendingPathComponent("visibility"))
        visibility.testApply(owner: "o", revision: 1, roots: ["Secret"])
        let progress = ReadingProgressStore(scopeProvider: { [progressScope] in progressScope })
        progress.mergeRemote(path: "Secret", page: 1, total: 3, ts: 2)
        progress.mergeRemote(path: "Shown", page: 1, total: 3, ts: 1)
        let device = device()

        func show() async -> [String] {
            let items = ContinueShelf.items(progress: progress, library: library,
                                            visibility: visibility, isOnline: true)
            for item in items {
                _ = await device.scenes.outcome(for: device.scenes.request(
                    leaf: item.path, page: item.entry.page, node: library.node(at: item.path),
                    size: ContinueShelf.cardSize(.compact), scale: 3))
            }
            return items.map(\.path)
        }
        let normal = await show()
        XCTAssertEqual(normal, ["Shown"])
        XCTAssertEqual(asked.filter { $0.contains("Secret") }, [])
        XCTAssertEqual(asked.filter { $0.contains("Shown") }, ["/thumb/Shown/2.jpg?w=800"])

        visibility.showAll = true
        let all = await show()
        XCTAssertEqual(all, ["Secret", "Shown"])
        XCTAssertEqual(asked.filter { $0.contains("Secret") }, ["/thumb/Secret/2.jpg?w=800"])
    }
}
