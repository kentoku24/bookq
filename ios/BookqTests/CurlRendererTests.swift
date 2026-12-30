import BookqCore
import ImageIO
import Metal
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Bookq

/// The picture of the turning pages, read back from the GPU: a page at rest
/// is its bitmap to the pixel, a sheet at either end of its way looks like
/// the page lying open there — the hand-over to and from the strip depends
/// on it — and in between the right things are on top of each other.
@MainActor
final class CurlRendererTests: XCTestCase {
    nonisolated private static let screen = CGSize(width: 300, height: 480)
    nonisolated private static let scale: CGFloat = 2
    private var renderer: CurlRenderer!

    override func setUp() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no GPU on this machine")
        renderer = CurlRenderer(pipelines: try XCTUnwrap(CurlPipelines.shared,
                                                         "the shaders do not build"))
    }

    // MARK: - Helpers

    /// A picture as rows of B, G, R, A.
    private struct Pixels {
        var width: Int
        var height: Int
        var bytes: [UInt8]

        func colour(_ x: CGFloat, _ y: CGFloat) -> [Int] {
            let i = (Int(y * scale) * width + Int(x * scale)) * 4
            return [Int(bytes[i + 2]), Int(bytes[i + 1]), Int(bytes[i])]
        }

        /// Share of the pixels that differ by more than `tolerance` levels.
        func difference(from other: Pixels, tolerance: Int) -> Double {
            guard bytes.count == other.bytes.count else { return 1 }
            guard bytes != other.bytes else { return 0 }
            var count = 0
            bytes.withUnsafeBufferPointer { a in
                other.bytes.withUnsafeBufferPointer { b in
                    for i in stride(from: 0, to: a.count, by: 4) {
                        let far = max(abs(Int(a[i]) - Int(b[i])), abs(Int(a[i + 1]) - Int(b[i + 1])),
                                      abs(Int(a[i + 2]) - Int(b[i + 2])))
                        if far > tolerance { count += 1 }
                    }
                }
            }
            return Double(count) / Double(width * height)
        }
    }

    /// Lines and dots with hard edges in a page of one colour, so a shifted
    /// or resampled page shows.
    private static func page(_ colour: UIColor, width: Int, height: Int) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            colour.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            for y in stride(from: 10, to: height, by: 14) {
                for x in stride(from: 10, to: width, by: 14) {
                    context.fill(CGRect(x: x, y: y, width: 3, height: 5))
                }
            }
        }.cgImage!
    }

    private func texture(_ image: CGImage) throws -> any MTLTexture {
        try XCTUnwrap(CurlTexture.make(from: image, queue: renderer.pipelines.queue))
    }

    private func render(_ scene: CurlScene) throws -> Pixels {
        let device = renderer.pipelines.device
        let width = Int(scene.size.width * Self.scale), height = Int(scene.size.height * Self.scale)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: CurlPipelines.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .private
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let buffer = try XCTUnwrap(device.makeBuffer(length: width * height * 4,
                                                     options: .storageModeShared))
        let commands = try XCTUnwrap(renderer.pipelines.queue.makeCommandBuffer())
        renderer.draw(scene, into: target, with: commands)
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: width * 4,
                  destinationBytesPerImage: width * height * 4)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)
        let bytes = buffer.contents().bindMemory(to: UInt8.self, capacity: buffer.length)
        return Pixels(width: width, height: height,
                      bytes: Array(UnsafeBufferPointer(start: bytes, count: buffer.length)))
    }

    private func spread(_ pages: [Int], _ direction: ReadingDirection, size: CGSize)
        -> LeafLayout.Spread {
        let placement = SpreadPlacement(pages.map { _ in .init(aspectRatio: 0.7, cut: nil) },
                                        direction: direction, gap: 1 / Self.scale, in: size)
        return .init(pages: pages, frames: SpreadView.frames(
            of: placement.aligned(toScale: Self.scale), in: CGRect(origin: .zero, size: size),
            scale: Self.scale))
    }

    /// One sheet from `low` to `high`, `turned` of its way over.
    private func turning(_ low: [Int], _ high: [Int], turned: Double, hold: Double = 0.7,
                         direction: ReadingDirection, size: CGSize,
                         background: CurlColour = .black,
                         print: (Int) -> CurlScene.Print) throws -> CurlScene {
        let layout = try XCTUnwrap(LeafLayout(
            from: spread(low, direction, size: size), to: spread(high, direction, size: size),
            direction: direction, screenWidth: size.width, gap: 1 / Self.scale))
        var book = CurlBook(count: 9, at: 3)
        let leaf = try XCTUnwrap(book.grab(forward: true, hold: hold))
        XCTAssertEqual(leaf.low, 3)
        book.drag(turned: turned, hold: hold, lean: 0)
        return CurlScene(run: [(layout, book.leaves[0])], size: size, direction: direction,
                         background: background, print: print)
    }

    private func resting(_ pages: [Int], direction: ReadingDirection, size: CGSize,
                         background: CurlColour = .black,
                         print: (Int) -> CurlScene.Print) -> CurlScene {
        let spread = spread(pages, direction, size: size)
        return CurlScene(resting: zip(spread.pages, spread.frames).map {
            CurlScene.Page(frame: $1, shown: $1, print: print($0))
        }, size: size, direction: direction, background: background)
    }

    // MARK: - At rest

    func testPageAtRestIsItsBitmap() throws {
        // A bitmap of exactly the page's size on screen, on whole pixels.
        let image = Self.page(UIColor(red: 0.9, green: 0.5, blue: 0.2, alpha: 1), width: 500, height: 700)
        let frame = CGRect(x: 20, y: 40, width: 250, height: 350)
        let shown = try render(CurlScene(
            resting: [.init(frame: frame, shown: frame, print: .picture(texture(image)))],
            size: Self.screen, direction: .rightToLeft, background: .black))

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 600, height: 960, bitsPerComponent: 8, bytesPerRow: 2400,
            space: CurlTexture.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 960))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 40, y: 960 - 80 - 700, width: 500, height: 700))
        let bytes = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: 2400 * 960)
        let expected = Pixels(width: 600, height: 960,
                              bytes: Array(UnsafeBufferPointer(start: bytes, count: 2400 * 960)))
        XCTAssertEqual(shown.difference(from: expected, tolerance: 1), 0)
    }

    func testLetterboxedBitmapKeepsItsShape() throws {
        // A page laid out before its real shape was known.
        let image = Self.page(.white, width: 400, height: 200)
        let frame = CGRect(x: 0, y: 0, width: 300, height: 480)
        let shown = try render(CurlScene(
            resting: [.init(frame: frame, shown: frame, print: .picture(texture(image)))],
            size: Self.screen, direction: .rightToLeft, background: .black))
        XCTAssertEqual(shown.colour(150, 100), [0, 0, 0], "above the bitmap")
        XCTAssertEqual(shown.colour(150, 171), [255, 255, 255])
        XCTAssertEqual(shown.colour(150, 400), [0, 0, 0], "below the bitmap")
    }

    /// A bitmap of the whole page in a frame that leaves its margins out, and
    /// one without margins in a frame that has them.
    func testBitmapOfAnotherPartOfThePageLiesWhereItBelongs() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Red, green and blue from left to right, the upper half of each dark.
        let image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 480), format: format).image {
            for (i, colour) in [UIColor.red, .green, .blue].enumerated() {
                colour.setFill()
                $0.fill(CGRect(x: 100 * i, y: 0, width: 100, height: 480))
            }
            UIColor.black.withAlphaComponent(0.5).setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 300, height: 240))
        }
        let frame = CGRect(origin: .zero, size: Self.screen)
        func show(_ crop: PageCrop, in wanted: PageCrop) throws -> Pixels {
            let picture = PageImageView.picture(
                image, showing: crop, of: .page,
                for: .exact(width: 600, height: 960, crop: wanted), in: Self.screen)
            let texture = try XCTUnwrap(CurlTexture.make(
                from: try XCTUnwrap(picture.image.cgImage), place: picture.place, shape: picture.shape,
                queue: renderer.pipelines.queue))
            return try render(CurlScene(resting: [.init(frame: frame, shown: frame,
                                                        print: .picture(texture))],
                                        size: Self.screen, direction: .rightToLeft,
                                        background: CurlColour(red: 1, green: 1, blue: 1)))
        }
        let middle = PageCrop(x: 1.0 / 3, y: 1.0 / 3, width: 1.0 / 3, height: 1.0 / 3)
        let cut = try show(.whole, in: middle)
        for x in [5.0, 150, 295] {
            let upper = cut.colour(x, 100), lower = cut.colour(x, 400)
            XCTAssertGreaterThan(lower[1], lower[0] + 60, "only the middle, green: \(lower)")
            XCTAssertGreaterThan(lower[1], upper[1] + 60, "the right way up: \(upper) \(lower)")
        }
        let small = try show(middle, in: .whole)
        XCTAssertEqual(small.colour(50, 240), [255, 255, 255], "nothing is known of the margin")
        XCTAssertEqual(small.colour(150, 100), [255, 255, 255])
        XCTAssertGreaterThan(small.colour(110, 300)[0], small.colour(110, 300)[2] + 60)
        XCTAssertGreaterThan(small.colour(190, 300)[2], small.colour(190, 300)[0] + 60)

        let same = PageImageView.picture(image, showing: middle, of: .page,
                                         for: .exact(width: 600, height: 960, crop: middle),
                                         in: Self.screen)
        XCTAssertNil(same.place, "made for the frame")
    }

    /// What the strip stretches and what it fits is the same on paper.
    func testShapeThatIsNearlyTheFrames() throws {
        func picture(_ height: CGFloat, _ kind: PageImageView.Kind) -> CurlPicture {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: height)).image { _ in }
            return PageImageView.picture(image, showing: .whole, of: kind,
                                         for: .exact(width: 600, height: 900, crop: .whole),
                                         in: CGSize(width: 200, height: 300))
        }
        let all = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertNil(picture(302, .page).place)
        XCTAssertNil(picture(302, .preview).place)
        XCTAssertNil(picture(305, .page).place, "fitted")
        let stretched = picture(305, .preview)
        XCTAssertEqual(stretched.place, all, "stretched")
        let texture = try XCTUnwrap(CurlTexture.make(
            from: try XCTUnwrap(stretched.image.cgImage), place: stretched.place,
            shape: stretched.shape, queue: renderer.pipelines.queue))
        XCTAssertEqual(Double(texture.width) / Double(texture.height), 2.0 / 3, accuracy: 0.002)
        XCTAssertNil(picture(330, .preview).place, "of another shape: fitted")
    }

    /// A new frame outdates a page's texture until one is made for it; a new
    /// bitmap alone does not hold up a turn.
    func testTextureOfAnotherFrameIsMadeAnewAtOnce() throws {
        func image() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { _ in }
        }
        let store = CurlTextureStore(queue: renderer.pipelines.queue)
        let first = image(), part = CGRect(x: -0.1, y: 0, width: 1.2, height: 1)
        XCTAssertTrue(store.isMissing(1))
        store.prepareNow(page: 1, picture: CurlPicture(image: first))
        XCTAssertFalse(store.isMissing(1))
        let old = try XCTUnwrap(store.texture(ofPage: 1))
        store.prepareNow(page: 1, picture: CurlPicture(image: image()))
        XCTAssertTrue(store.texture(ofPage: 1) === old)

        store.frameChanged(page: 1, picture: CurlPicture(image: first))
        XCTAssertFalse(store.isMissing(1), "nothing of it has changed")
        store.frameChanged(page: 1, picture: CurlPicture(image: first, place: part))
        XCTAssertTrue(store.isMissing(1))
        store.prepareNow(page: 1, picture: CurlPicture(image: first, place: part))
        XCTAssertFalse(store.isMissing(1))
        XCTAssertFalse(store.texture(ofPage: 1) === old)
        store.drop(1)
        XCTAssertTrue(store.isMissing(1))
        XCTAssertNil(store.texture(ofPage: 1))
    }

    /// At night a sheet's blank back must not be the brightest thing.
    func testBlankPaperFollowsTheTone() {
        XCTAssertEqual(CurlColour.paper(.white), .paper)
        let night = CurlColour.paper(.night)
        XCTAssertLessThan(max(night.red, night.green, night.blue), 0.55)
        XCTAssertGreaterThan(night.red, night.blue)
    }

    // MARK: - Both ends of a turn

    /// At the ends of its way a sheet looks as the page at rest does: this
    /// is what hides the change between the overlay and the strip.
    func testTurnBeginsAndEndsWithThePagesAtRest() throws {
        let colours: [UIColor] = [.white, .systemYellow, .systemTeal, .systemPink]
        let textures = try colours.map { try texture(Self.page($0, width: 420, height: 600)) }
        let print = { (page: Int) in CurlScene.Print.picture(textures[page]) }
        let tall = CGSize(width: 150, height: 240), wide = CGSize(width: 240, height: 150)
        let cases: [(low: [Int], high: [Int], size: CGSize)] = [
            ([0], [1], tall), ([0, 1], [2, 3], wide), ([0], [1, 2], wide), ([0, 1], [2], wide),
        ]
        for direction in ReadingDirection.allCases {
            for background in [CurlColour.black, CurlColour(red: 1, green: 1, blue: 1)] {
                for (low, high, size) in cases {
                    for (turned, hold, pages) in [(0.0, 0.7, low), (0.004, 0.2, low), (1, 0.7, high),
                                                  (0.996, 0.0, high), (0.996, 0.7, high),
                                                  (0.996, 1.0, high)] {
                        let moving = try render(try turning(low, high, turned: turned, hold: hold,
                                                            direction: direction, size: size,
                                                            background: background, print: print))
                        let still = try render(resting(pages, direction: direction, size: size,
                                                       background: background, print: print))
                        let label = "\(direction) \(low)→\(high) at \(turned) held at \(hold)"
                        if turned == 0 || turned == 1 {
                            // Not a level apart but for the last bits of the
                            // level of detail.
                            XCTAssertLessThan(moving.difference(from: still, tolerance: 6), 0.001, label)
                        } else {
                            // Next to the ends the paper is within a tenth
                            // of a pixel of its place, which hard edges show.
                            XCTAssertLessThan(moving.difference(from: still, tolerance: 32), 0.008, label)
                        }
                    }
                }
            }
        }
    }

    // MARK: - On the way

    func testSheetInTheAirShowsItsBackOverBothPages() throws {
        let textures = try [UIColor.red, .green, .blue, .yellow]
            .map { try texture(Self.page($0, width: 420, height: 600)) }
        let size = CGSize(width: 480, height: 300)
        for direction in ReadingDirection.allCases {
            let shown = try render(try turning([0, 1], [2, 3], turned: 0.62, direction: direction,
                                               size: size) { .picture(textures[$0]) })
            // Mirrored for the other direction: measured from the side the
            // sheet leaves.
            func colour(_ x: CGFloat, _ y: CGFloat) -> [Int] {
                shown.colour(direction == .rightToLeft ? x : 480 - x, y)
            }
            let uncovered = colour(40, 290), covered = colour(430, 290), back = colour(240, 160)
            XCTAssertGreaterThan(min(uncovered[0], uncovered[1]), uncovered[2] + 60,
                                 "the next spread's far page comes up: \(uncovered)")
            XCTAssertGreaterThan(covered[0], covered[1] + 60, "the page read is still there: \(covered)")
            XCTAssertGreaterThan(back[2], back[0] + 60, "over the middle, the sheet's back: \(back)")
        }
    }

    func testLooseSheetIsBlankPaperOnTheBack() throws {
        let textures = try [UIColor.red, .green].map { try texture(Self.page($0, width: 420, height: 600)) }
        let shown = try render(try turning([0], [1], turned: 0.5, direction: .rightToLeft,
                                           size: Self.screen) { .picture(textures[$0]) })
        let next = shown.colour(20, 440), paper = shown.colour(230, 300)
        XCTAssertGreaterThan(next[1], next[0] + 60, "the next page: \(next)")
        XCTAssertGreaterThan(paper.min()!, 150, "paper, a little shaded: \(paper)")
        XCTAssertLessThan(paper.max()! - paper.min()!, 40, "hardly any of the front's red: \(paper)")
    }

    func testRollThrowsAShadowOnThePageThatComesUp() throws {
        let white = CurlScene.Print.colour(CurlColour(red: 1, green: 1, blue: 1))
        let shown = try render(try turning([0], [1], turned: 0.45, direction: .rightToLeft,
                                           size: Self.screen) { _ in white })
        let row: CGFloat = 200
        let far = shown.colour(2, row)[0]
        // Darkest next to the roll, lighter all the way to the edge.
        let near = stride(from: 2, to: 200, by: 2).map { shown.colour(CGFloat($0), row)[0] }.min()!
        XCTAssertLessThan(near, far - 40)
        XCTAssertGreaterThan(far, 215)
    }

    /// Shadows have no edges of their own: on white pages before a white
    /// background nothing but the paper itself may draw a line. (They did,
    /// where the lifted part of a leaning sheet ends.)
    func testShadowsAreSoftAllOver() throws {
        let white = CurlColour(red: 1, green: 1, blue: 1)
        for hold in [0.0, 0.2, 0.39, 0.5, 0.75, 1] {
            for turned in [0.1, 0.2, 0.35, 0.5, 0.7] {
                let scene = try turning([0], [1], turned: turned, hold: hold, direction: .rightToLeft,
                                        size: Self.screen, background: white) { _ in .colour(white) }
                let shown = try render(scene)
                // Left of all of the sheet there is only the page that comes
                // up, and what is around it.
                let pose = scene.leaves[0].pose
                let reach = pose.fold.strip(of: pose.sheet).map { pose.fold.place($0).x }.max() ?? 0
                for x in stride(from: 1.0, to: scene.spine - 1.08 * reach - 2, by: 3) {
                    var last = shown.colour(x, 0)[0]
                    for y in stride(from: 0.5, to: Self.screen.height, by: 0.5) {
                        let next = shown.colour(x, y)[0]
                        XCTAssertLessThan(abs(next - last), 7,
                                          "a line at \(x), \(y): turned \(turned), held at \(hold)")
                        last = next
                    }
                }
            }
        }
    }

    /// A page that has not loaded yet turns as the frame the strip shows.
    func testPageWithoutABitmapHasTheFrameColour() throws {
        let frame = CurlColour(red: 0.2, green: 0.2, blue: 0.2)
        let still = try render(resting([0], direction: .rightToLeft, size: Self.screen) { _ in
            .colour(frame)
        })
        XCTAssertEqual(still.colour(150, 240), [51, 51, 51])
        XCTAssertEqual(still.colour(150, 5), [0, 0, 0])
    }

    // MARK: - Textures

    /// Bars of these levels as a JPEG in `space`, through the app's decoder.
    private func bars(_ levels: [CGFloat], space: CGColorSpace) throws -> UIImage {
        let isGrey = space.model == .monochrome
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40 * levels.count, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: isGrey ? CGImageAlphaInfo.none.rawValue
                : CGImageAlphaInfo.noneSkipLast.rawValue))
        for (i, level) in levels.enumerated() {
            // Colours any screen can show: a snapshot of the strip is cut to
            // the sRGB ones.
            let parts = isGrey ? [level, 1] : [level * 0.9, level * 0.85, level * 0.8, 1]
            context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: parts)))
            context.fill(CGRect(x: 40 * i, y: 0, width: 40, height: 60))
        }
        let data = NSMutableData()
        let file = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try XCTUnwrap(context.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return try ImageDecoder.decode(data as Data, target: .original, onSourceSize: { _ in }).image
    }

    /// The strip shows a page through Core Animation, the overlay through
    /// its own textures. Were a grey scan — most manga is — a shade lighter
    /// in one of them, every page would flash as a turn begins and ends.
    func testScansHaveTheToneTheStripShows() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        let levels: [CGFloat] = [0, 0.1, 0.25, 0.4, 0.5, 0.65, 0.8, 0.92, 1]
        let spaces = [CGColorSpace.genericGrayGamma2_2, CGColorSpace.linearGray, CGColorSpace.sRGB,
                      CGColorSpace.displayP3].compactMap { CGColorSpace(name: $0) }
            + [CGColorSpaceCreateDeviceGray(), CGColorSpaceCreateDeviceRGB()]
        for space in spaces {
            let image = try bars(levels, space: space)
            let size = CGSize(width: image.size.width / 2, height: image.size.height / 2)
            let frame = CGRect(origin: .zero, size: size)

            let view = UIImageView(image: image)
            view.frame = frame
            window.addSubview(view)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.preferredRange = .extended
            let strip = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                XCTAssertTrue(view.drawHierarchy(in: frame, afterScreenUpdates: true))
            }
            view.removeFromSuperview()
            let context = try XCTUnwrap(CGContext(
                data: nil, width: Int(image.size.width), height: Int(image.size.height),
                bitsPerComponent: 8, bytesPerRow: Int(image.size.width) * 4,
                space: CurlTexture.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue))
            context.draw(try XCTUnwrap(strip.cgImage),
                         in: CGRect(origin: .zero, size: image.size))
            let bytes = try XCTUnwrap(context.data)
                .bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
            let shown = Pixels(width: context.width, height: context.height,
                               bytes: Array(UnsafeBufferPointer(
                                start: bytes, count: context.bytesPerRow * context.height)))

            let page = try texture(try XCTUnwrap(image.cgImage))
            let drawn = try render(CurlScene(
                resting: [.init(frame: frame, shown: frame, print: .picture(page))],
                size: size, direction: .rightToLeft, background: .black))
            for i in levels.indices {
                let x = CGFloat(i) * 20 + 10
                let a = shown.colour(x, 15), b = drawn.colour(x, 15)
                for c in 0..<3 {
                    XCTAssertEqual(a[c], b[c], accuracy: 2,
                                   "level \(levels[i]) in \(space.name as String? ?? "device"): "
                                       + "strip \(a), overlay \(b)")
                }
            }
        }
    }

    func testTexturesKeepTheirColours() throws {
        // sRGB pages are in Display P3 on the overlay, as Core Animation
        // shows them: same colour, other numbers.
        let image = Self.page(UIColor(red: 1, green: 0, blue: 0, alpha: 1), width: 60, height: 90)
        let frame = CGRect(x: 0, y: 0, width: 30, height: 45)
        let shown = try render(CurlScene(
            resting: [.init(frame: frame, shown: frame, print: .picture(texture(image)))],
            size: CGSize(width: 30, height: 45), direction: .rightToLeft, background: .black))
        let red = shown.colour(1, 1)
        XCTAssertEqual(red[0], 234, accuracy: 2)
        XCTAssertEqual(red[1], 51, accuracy: 2)
        XCTAssertEqual(red[2], 35, accuracy: 2)
    }
}
