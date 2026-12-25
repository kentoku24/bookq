import BookqCore
import Combine
import Metal
import simd
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The walkable shelf: the shaders really compile here, one frame is
/// really drawn off screen, and the view is put into a real window to
/// check where it stands and what a book does when it is opened.
@MainActor
final class ShelfTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
    }

    // MARK: - Numbers

    /// The promise the taps rest on: a point on the plane of the covers
    /// is drawn where the scroll view says it is, wherever the head is.
    func testCoverPlaneStaysPutWhereverTheEyeIs() {
        let rect = ShelfWindow(minX: 2, maxX: 6, minY: -9, maxY: -1)
        for eye in [SIMD3<Float>(4, -5, 8), SIMD3(5.1, -4, 8), SIMD3(3, -6.5, 3)] {
            let m = ShelfMath.window(rect: rect, eye: eye)
            for (p, want) in [(SIMD2<Float>(2, -9), SIMD2<Float>(-1, -1)), (SIMD2(6, -1), SIMD2(1, 1)),
                              (SIMD2(4, -5), SIMD2(0, 0)), (SIMD2(3, -3), SIMD2(-0.5, 0.5))] {
                let q = m * SIMD4(p.x, p.y, 0, 1)
                XCTAssertEqual(q.x / q.w, want.x, accuracy: 1e-4)
                XCTAssertEqual(q.y / q.w, want.y, accuracy: 1e-4)
            }
            // Something nearer than the plane does move, and is in front.
            let near = m * SIMD4(4, -5, 0.5, 1), plane = m * SIMD4(4, -5, 0, 1)
            XCTAssertLessThan(near.z / near.w, plane.z / plane.w)
        }
    }

    func testSpringEndsTheSameAtAnyFrameRate() {
        func run(fps: Float) -> Float {
            var spring = ShelfSpring(0)
            for _ in 0..<Int(fps * 0.25) {
                spring.step(to: 1, dt: 1 / fps, response: 0.32, damping: 0.8)
            }
            return spring.value
        }
        XCTAssertEqual(run(fps: 120), run(fps: 60), accuracy: 0.02)
        XCTAssertEqual(run(fps: 120), run(fps: 20), accuracy: 0.05)
        var spring = ShelfSpring(0)
        for _ in 0..<240 { spring.step(to: 1, dt: 1 / 60, response: 0.32, damping: 0.8) }
        XCTAssertTrue(spring.isResting(at: 1))
    }

    /// Whole bookcases across on every screen, and never a phone on its
    /// side with less than a row to see.
    func testBasePointsFitWholeBookcases() {
        for size in [CGSize(width: 390, height: 700), CGSize(width: 440, height: 800),
                     CGSize(width: 820, height: 1050), CGSize(width: 1366, height: 900),
                     CGSize(width: 750, height: 300)] {
            let u = ShelfHostView.basePoints(for: size)
            XCTAssertGreaterThan(u, 40, "\(size)")
            XCTAssertLessThanOrEqual(ShelfMetrics.rowHeight * u, size.height, "\(size)")
            XCTAssertLessThanOrEqual((ShelfMetrics.bayPitch(columns: 3) + ShelfMetrics.postWidth) * u,
                                     size.width + 0.5, "\(size)")
        }
        XCTAssertEqual(ShelfHostView.basePoints(for: .zero), 0)
    }

    // MARK: - The picture

    private func gpu() async throws -> ShelfGPU {
        let gpu = ShelfGPU.shared
        gpu.prepare()
        let ready = try await waitUntil(timeout: 60) { gpu.state == .ready || gpu.state == .unavailable }
        XCTAssertTrue(ready, "the shaders are still compiling")
        try XCTSkipIf(gpu.failure == "no Metal device", "this machine has no GPU at all")
        XCTAssertEqual(gpu.state, .ready, gpu.failure ?? "")
        return gpu
    }

    private func item(_ n: Int, kind: ShelfItem.Kind = .work, volumes: Int = 0) -> ShelfItem {
        ShelfItem(kind: kind, path: "work \(n)", title: "作品 \(n)", volumes: volumes, pages: 120)
    }

    /// The room behind a small bookcase: a series, a bookcase, works.
    private func inside(_ n: Int) -> ShelfInside {
        let items = (0..<n).map { item(100 + $0, kind: $0 == 0 ? .series : $0 == 1 ? .shelf : .work,
                                       volumes: $0 == 0 ? 6 : 0) }
        return ShelfInside(section: ShelfSection(id: "level", title: "フォルダ", detail: "\(n) 件", items: items),
                           total: n)
    }

    /// One frame of `scene`, `u` pixels per wall unit, as RGBA rows.
    private func picture(_ scene: ShelfScene, gpu: ShelfGPU, width: Int = 480, height: Int = 760) throws -> (Int, Int) -> SIMD3<Float> {
        let pipelines = try XCTUnwrap(gpu.pipelines)
        let renderer = try XCTUnwrap(ShelfRenderer(gpu: gpu))
        renderer.quality.dust = false
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: ShelfGPU.screenFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let out = try XCTUnwrap(pipelines.device.makeTexture(descriptor: d))
        let u = CGFloat(width) / scene.layout.width
        let window = ShelfWindow(minX: 0, maxX: Float(scene.layout.width),
                                 minY: -Float(CGFloat(height) / u), maxY: 0)
        let now: CFTimeInterval = 1000
        scene.lightUp(at: now - 60, from: 0)
        for _ in 0..<2 {
            scene.build(ShelfScene.View(window: window, basePixels: u, pixels: u, titlePixels: u * 0.13,
                                        now: now, dt: 1 / 60))
        }
        let camera = ShelfCamera(
            window: window, eye: ShelfCamera.eye(over: window, floorY: -Float(scene.floorY)))
        XCTAssertTrue(renderer.draw(scene.frame, camera: camera, time: now,
                                    floorY: -Float(scene.floorY), crownY: 0, into: out))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        out.getBytes(&bytes, bytesPerRow: width * 4,
                     from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return { x, y in
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return SIMD3(Float(bytes[i + 2]), Float(bytes[i + 1]), Float(bytes[i])) / 255
        }
    }

    func testBooksAreDrawnWhereTheLayoutPutsThem() async throws {
        let gpu = try await gpu()
        let scene = ShelfScene(textures: ShelfTextures(gpu: try XCTUnwrap(gpu.pipelines)))
        let books = (0..<6).map { item($0) }
        scene.set(sections: [ShelfSection(id: "level", title: "すべて", items: books)], fittingRows: 2)
        let pixel = try picture(scene, gpu: gpu)
        let u = 480 / scene.layout.width
        // A board with no cover yet is painted in the work's own cloth;
        // the dark of the case shows between two books.
        let a = try XCTUnwrap(scene.slot(books[0].id)).cover, b = try XCTUnwrap(scene.slot(books[1].id)).cover
        let onBook = pixel(Int(a.midX * u), Int(a.midY * u))
        let between = pixel(Int((a.maxX + b.x) / 2 * u), Int(a.midY * u))
        XCTAssertGreaterThan(simd_reduce_add(onBook), simd_reduce_add(between) * 1.5,
                             "book \(onBook), gap \(between)")
        // Nothing is blown out or left black over the whole picture.
        var sum: Float = 0
        for y in stride(from: 0, to: 760, by: 20) {
            for x in stride(from: 0, to: 480, by: 20) { sum += simd_reduce_add(pixel(x, y)) / 3 }
        }
        let mean = sum / Float(38 * 24)
        XCTAssertGreaterThan(mean, 0.05)
        XCTAssertLessThan(mean, 0.7)
    }

    /// One row in a tall view, too: the eye used to be under the floor,
    /// which then hid every book.
    func testABookThatCannotBeReadLosesItsColour() async throws {
        let gpu = try await gpu()
        let books = (0..<3).map { item($0) }
        func colour(unavailable: Bool) throws -> SIMD3<Float> {
            let scene = ShelfScene(textures: ShelfTextures(gpu: try XCTUnwrap(gpu.pipelines)))
            scene.lookProvider = { _ in ShelfLook(unavailable: unavailable) }
            scene.set(sections: [ShelfSection(id: "level", title: "", items: books)], fittingRows: 1)
            let pixel = try picture(scene, gpu: gpu)
            let c = try XCTUnwrap(scene.slot(books[0].id)).cover, u = 480 / scene.layout.width
            return pixel(Int(c.midX * u), Int(c.midY * u))
        }
        let lively = try colour(unavailable: false), dead = try colour(unavailable: true)
        XCTAssertLessThan(dead.max(), lively.max())
        XCTAssertLessThan(dead.max() - dead.min(), (lively.max() - lively.min()) * 0.7,
                          "\(lively) → \(dead)")
    }

    /// A folder of folders stands there as the bookcase one finds inside,
    /// with something in it, and the same goes for the folders in that.
    func testAFolderOfFoldersIsABookcaseWithItsBooks() async throws {
        let gpu = try await gpu()
        let scene = ShelfScene(textures: ShelfTextures(gpu: try XCTUnwrap(gpu.pipelines)))
        var asked: [String] = []
        scene.insideProvider = { asked.append($0.path); return self.inside(7) }
        let folder = item(0, kind: .shelf)
        scene.set(sections: [ShelfSection(id: "level", title: "", items: [folder, item(1), item(2)])],
                  fittingRows: 2)
        // From far away one cover stands for all of it …
        _ = try picture(scene, gpu: gpu, width: 300, height: 480)
        XCTAssertEqual(Set(asked), ["work 0"])
        // … closer, its books are where the room's layout, scaled down,
        // has them.
        let near = ShelfScene(textures: ShelfTextures(gpu: try XCTUnwrap(gpu.pipelines)))
        near.insideProvider = scene.insideProvider
        near.set(sections: scene.sections, fittingRows: 2)
        let pixel = try picture(near, gpu: gpu, width: 1000, height: 1500)
        XCTAssertEqual(Set(asked), ["work 0", "work 101"], "itself and the bookcase in it")
        let u = 1000 / scene.layout.width
        let mini = try XCTUnwrap(scene.miniature(folder.id))
        let books = ShelfMiniature.layout(inside(7).section.items.map { ShelfBook(id: $0.id, volumes: $0.volumes) },
                                          count: 7)
        let third = mini.outer(books.slots[2].cover), board = mini.outer(ShelfRect(
            x: books.bays[0].midX, y: books.bays[0].rows[2].base - 0.4, width: 0, height: 0))
        let onBook = pixel(Int(third.midX * u), Int(third.midY * u))
        let empty = pixel(Int(board.x * u), Int(board.y * u))
        XCTAssertGreaterThan(simd_reduce_add(onBook), simd_reduce_add(empty) * 1.5,
                             "book \(onBook), empty shelf \(empty)")
        XCTAssertEqual(scene.insideCount(folder.id), 7)
    }

    /// Whatever the way in, the last picture of the shelf is what the next
    /// room starts with: books of the same size in the same places.
    func testTheWayIntoARoomEndsWhereTheRoomBegins() throws {
        let view = ShelfWindow(minX: 1, maxX: 5.4, minY: -9.6, maxY: -0.2)
        let room = ShelfRect(x: 0, y: -1.2, width: 3.1, height: 3.1 * 9.4 / 4.4)
        let space = ShelfSpace(showing: ShelfWindow(room), in: view)
        func world(_ x: Float, _ y: Float) -> SIMD2<Float> {
            let m = space.model(ShelfMath.translation(SIMD3(x, y, 0)))
            return SIMD2(m.columns.3.x, m.columns.3.y)
        }
        XCTAssertLessThan(simd_distance(world(Float(room.x), -Float(room.y)), SIMD2(1, -0.2)), 1e-4)
        XCTAssertLessThan(simd_distance(world(Float(room.maxX), -Float(room.maxY)), SIMD2(5.4, -9.6)), 1e-4)
        XCTAssertEqual(ShelfSpace.room.mixed(with: space, 0), .room)
        // The walk up to a small bookcase starts and ends exactly there.
        let near = ShelfWindow(minX: 2, maxX: 3, minY: -4, maxY: -4 + 9.4 / 4.4)
        XCTAssertEqual(view.approaching(near, 0), view)
        XCTAssertEqual(view.approaching(near, 1), near)
        let half = view.approaching(near, 0.5)
        XCTAssertEqual(half.width / view.width, near.width / half.width, accuracy: 0.001,
                       "the same factor every moment")
    }

    // MARK: - The view

    private final class Opened {
        var items: [ShelfItem] = []
        var stages: [ShelfStage] = []
    }

    private func state(_ sections: [ShelfSection], model: AppModel, opened: Opened = Opened(),
                       resetToken: String = "",
                       changes: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
                       look: @escaping (ShelfItem) -> ShelfLook = { _ in ShelfLook() }) -> ShelfHostView.State {
        ShelfHostView.State(
            sections: sections, resetToken: resetToken, bottomReserve: 0, memoryLevel: "",
            scope: "test", model: model, look: { look($0) }, coverURL: { _, _ in nil },
            inside: { _ in self.inside(5) }, sheetURL: { _, _, _ in nil },
            open: { opened.items.append($0); opened.stages.append($1) },
            menu: { _ in nil }, onRefresh: {}, changes: changes,
            watch: {}, isOnline: { true })
    }

    private func level(_ n: Int) -> ShelfSection {
        ShelfSection(id: "level", title: "すべての作品", items: (0..<n).map { item($0) })
    }

    private func resume(_ n: Int) -> ShelfSection {
        ShelfSection(id: "resume", title: "続きを読む", items: (0..<n).map { item($0, kind: .resume) })
    }

    private func show(_ host: ShelfHostView) {
        let controller = UIViewController()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        host.frame = controller.view.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(host)
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        self.window = window
    }

    private func start(_ host: ShelfHostView) -> CGPoint {
        CGPoint(x: -host.scroll.adjustedContentInset.left, y: -host.scroll.adjustedContentInset.top)
    }

    private func ids(_ host: ShelfHostView) -> [String] {
        (host.scroll.accessibilityElements ?? []).compactMap {
            ($0 as? UIAccessibilityElement)?.accessibilityIdentifier
        }
    }

    /// The resume row comes a moment after the level at launch, and the
    /// view is made twice while the account settles: neither may count as
    /// having walked somewhere.
    func testStartStaysTheStartUntilSomeoneWalks() async throws {
        let gpu = try await gpu()
        let model = AppModel()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        host.update(state([level(40)], model: model))
        show(host)
        XCTAssertEqual(host.scroll.contentOffset, start(host))
        host.update(state([resume(3), level(40)], model: model))
        XCTAssertEqual(host.scroll.contentOffset, start(host))
        XCTAssertEqual(ids(host).first, "resume:work 0")
        host.dismantle()
        XCTAssertNil(model.browseAnchor(level: ""), "nobody has walked: there is no place to keep")
    }

    func testAPlaceIsKeptWhenARowComesAndWhenTheShelfIsMadeAgain() async throws {
        let gpu = try await gpu()
        let model = AppModel()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        host.update(state([level(60)], model: model))
        show(host)
        host.walkBar.step(1)
        let moved = try await waitUntil { host.scroll.contentOffset.x > 100 && !self.ids(host).contains("tile:work 0") }
        XCTAssertTrue(moved)
        try await Task.sleep(for: .seconds(0.6))   // the walk comes to rest
        let before = ids(host)
        let book = try XCTUnwrap(before.first)
        host.update(state([resume(3), level(60)], model: model))
        XCTAssertTrue(ids(host).contains(book), "\(book) went out of sight: \(ids(host))")
        host.dismantle()

        let again = try XCTUnwrap(ShelfHostView(gpu: gpu))
        again.update(state([resume(3), level(60)], model: model))
        show(again)
        XCTAssertTrue(ids(again).contains(book), "\(book) not in sight again: \(ids(again))")
        // A new filter text starts over.
        again.update(state([level(20)], model: model, resetToken: "作"))
        XCTAssertEqual(again.scroll.contentOffset, start(again))
    }

    /// Opening calls back exactly once, after the book is open; meanwhile
    /// no second book can be taken.
    func testABookOpensOnceAndGoesBack() async throws {
        let gpu = try await gpu()
        let model = AppModel()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        let opened = Opened()
        host.update(state([level(12)], model: model, opened: opened))
        show(host)
        let id = item(0).id
        XCTAssertTrue(host.open(id))
        XCTAssertEqual(opened.items.map(\.path), ["work 0"])
        let stage = try XCTUnwrap(opened.stages.first)
        var presented = 0
        stage.opening(nil) { presented += 1 }
        XCTAssertEqual(presented, 0, "the reader must wait for the book")
        XCTAssertFalse(host.open(item(1).id), "a second book while one is being opened")
        let done = try await waitUntil { presented > 0 }
        XCTAssertTrue(done)
        // Nothing came up (no reader here): the book goes back by itself.
        let free = try await waitUntil(timeout: 5) { host.open(self.item(1).id) }
        XCTAssertTrue(free, "the shelf stayed shut")
        XCTAssertEqual(presented, 1)
        XCTAssertFalse(window?.subviews.contains { $0 is ShelfCurtain } ?? false,
                       "the curtain was left over the window")
    }

    /// Into a series and into a folder of folders: one room further, once,
    /// with what the next room needs to go on from there.
    func testGoingIntoARoomHandsOverThePicture() async throws {
        let gpu = try await gpu()
        for kind in [ShelfItem.Kind.series, .shelf] {
            let model = AppModel()
            let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
            let opened = Opened()
            let folder = item(0, kind: kind, volumes: kind == .series ? 5 : 0)
            host.update(state([ShelfSection(id: "level", title: "", items: [folder, item(1)])],
                              model: model, opened: opened))
            show(host)
            XCTAssertTrue(host.open(folder.id))
            let stage = try XCTUnwrap(opened.stages.first)
            var pushed = 0
            var handoff: ShelfPassage.Handoff?
            stage.opening(nil) {
                pushed += 1
                handoff = ShelfPassage.take()
            }
            XCTAssertEqual(pushed, 0)
            let done = try await waitUntil { pushed > 0 }
            XCTAssertTrue(done, "\(kind)")
            let from = try XCTUnwrap(handoff, "\(kind)")
            XCTAssertEqual(from.spotlight, kind == .series ? .books : .bookcase)
            // The whole view, in the units of a room with five items.
            let u = ShelfHostView.basePoints(for: host.bounds.inset(by: host.safeAreaInsets).size)
            XCTAssertEqual(from.window.width, Float(host.bounds.width / u), accuracy: 0.01)
            XCTAssertNil(window?.subviews.first { $0 is ShelfCurtain }, "no curtain between rooms")
            let back = try await waitUntil(timeout: 5) { host.open(self.item(1).id) }
            XCTAssertTrue(back, "\(kind): the shelf stayed shut")
            XCTAssertEqual(pushed, 1)
        }
    }

    /// Off screen there is nothing to play: straight through.
    func testWithoutAWindowTheReaderComesAtOnce() async throws {
        let gpu = try await gpu()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        host.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let opened = Opened()
        host.update(state([level(3)], model: AppModel(), opened: opened))
        host.layoutIfNeeded()
        XCTAssertTrue(host.open(item(0).id))
        let stage = try XCTUnwrap(opened.stages.first)
        var presented = 0
        stage.opening(nil) { presented += 1 }
        XCTAssertEqual(presented, 1)
        XCTAssertNil(host.stage(of: item(0).id, leadsToRoom: false))
    }

    /// Another tab, Back or a sign-out in the middle of an opening: it is
    /// off, nothing is entered later, and nothing is left over the window.
    func testAnOpeningEndsWithTheScreenItIsPlayedOn() async throws {
        let gpu = try await gpu()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        let opened = Opened()
        host.update(state([level(12)], model: AppModel(), opened: opened))
        show(host)
        let window = try XCTUnwrap(window), parent = try XCTUnwrap(host.superview)
        let before = window.subviews.count
        XCTAssertTrue(host.open(item(0).id))
        var presented = 0
        try XCTUnwrap(opened.stages.first).opening(nil) { presented += 1 }
        XCTAssertGreaterThan(window.subviews.count, before, "the bars are covered meanwhile")
        host.removeFromSuperview()
        XCTAssertEqual(window.subviews.count, before)
        try await Task.sleep(for: .seconds(1.4))
        XCTAssertEqual(presented, 0)
        parent.addSubview(host)
        XCTAssertTrue(host.scroll.isUserInteractionEnabled)
        XCTAssertTrue(host.open(item(1).id), "the shelf is as good as new")
    }

    /// The reader covers the shelf and goes again; whether the shelf hears
    /// of it before it is back in the window or after, the book goes back,
    /// and what changed meanwhile stands there.
    func testComingBackFromTheReaderInEitherOrder() async throws {
        let gpu = try await gpu()
        for reportFirst in [true, false] {
            let model = AppModel()
            let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
            let opened = Opened()
            host.update(state([level(12)], model: model, opened: opened))
            show(host)
            let parent = try XCTUnwrap(host.superview)
            XCTAssertTrue(host.open(item(0).id))
            let stage = try XCTUnwrap(opened.stages.first)
            var presented = 0
            stage.opening(nil) {
                presented += 1
                model.setReaderPresented(true)
            }
            let isUp = try await waitUntil { presented > 0 }
            XCTAssertTrue(isUp)
            host.removeFromSuperview()
            host.update(state([resume(2), level(12)], model: model, opened: opened))
            stage.returning(nil)
            if reportFirst { model.setReaderPresented(false) }
            parent.addSubview(host)
            if !reportFirst { model.setReaderPresented(false) }
            parent.layoutIfNeeded()
            XCTAssertEqual(ids(host).first, "resume:work 0", "report first: \(reportFirst)")
            XCTAssertTrue(host.isMovingBetweenRooms, "the book goes back")
            let rests = try await waitUntil { !host.isMovingBetweenRooms }
            XCTAssertTrue(rests, "report first: \(reportFirst)")
            XCTAssertTrue(host.open(item(1).id), "report first: \(reportFirst)")
            XCTAssertFalse(window?.subviews.contains { $0 is ShelfCurtain } ?? false)
        }
    }

    /// A room further back keeps its way in for when someone walks back,
    /// however often a reader opens and closes in the room in front of it.
    func testARoomBehindStaysEnteredWhileOneReads() async throws {
        let gpu = try await gpu()
        let model = AppModel()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        let opened = Opened()
        let series = item(0, kind: .series, volumes: 5)
        host.update(state([ShelfSection(id: "level", title: "", items: [series, item(1)])],
                          model: model, opened: opened))
        show(host)
        let parent = try XCTUnwrap(host.superview)
        XCTAssertTrue(host.open(series.id))
        var pushed = 0
        try XCTUnwrap(opened.stages.first).opening(nil) { pushed += 1 }
        let isIn = try await waitUntil { pushed > 0 }
        XCTAssertTrue(isIn)
        _ = ShelfPassage.take()
        host.removeFromSuperview()
        model.setReaderPresented(true)
        model.setReaderPresented(false)
        try await Task.sleep(for: .seconds(0.7))
        XCTAssertFalse(host.open(item(1).id), "still inside the series")
        parent.addSubview(host)
        XCTAssertTrue(host.isMovingBetweenRooms, "the volumes go back to the shelf")
        let free = try await waitUntil { !host.isMovingBetweenRooms }
        XCTAssertTrue(free)
    }

    /// The reader may be closed over another tab: the curtain it goes
    /// behind must not stay there.
    func testTheCurtainDoesNotOutlastAReaderClosedElsewhere() async throws {
        let gpu = try await gpu()
        let model = AppModel()
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        let opened = Opened()
        host.update(state([level(12)], model: model, opened: opened))
        show(host)
        XCTAssertTrue(host.open(item(0).id))
        let stage = try XCTUnwrap(opened.stages.first)
        var presented = 0
        stage.opening(nil) {
            presented += 1
            model.setReaderPresented(true)
        }
        let isUp = try await waitUntil { presented > 0 }
        XCTAssertTrue(isUp)
        host.removeFromSuperview()
        stage.returning(nil)
        XCTAssertTrue(window?.subviews.contains { $0 is ShelfCurtain } ?? false)
        model.setReaderPresented(false)
        let gone = try await waitUntil { !(self.window?.subviews.contains { $0 is ShelfCurtain } ?? false) }
        XCTAssertTrue(gone, "the curtain hangs in front of the other tab")
    }

    /// The stores publish every few seconds (the tree is polled). As long
    /// as nothing looks different the shelf stays at rest, and it wakes
    /// when something does.
    func testNothingIsDrawnWhileNothingChanges() async throws {
        let before = ShelfHostView.lingering
        ShelfHostView.lingering = 0.2
        defer { ShelfHostView.lingering = before }
        let gpu = try await gpu()
        let model = AppModel(), changes = PassthroughSubject<Void, Never>()
        var progress: Float = 0
        let host = try XCTUnwrap(ShelfHostView(gpu: gpu))
        let look: (ShelfItem) -> ShelfLook = { _ in ShelfLook(progress: progress) }
        let sections = [ShelfSection(id: "level", title: "", items: [item(0), item(1, kind: .shelf)])]
        func now() -> ShelfHostView.State {
            state(sections, model: model, changes: changes.eraseToAnyPublisher(), look: look)
        }
        host.update(now())
        show(host)
        let rests = try await waitUntil(timeout: 10) { host.isResting }
        XCTAssertTrue(rests, "never came to rest")
        for _ in 0..<5 {
            changes.send()
            host.update(now())   // the level's body ran again
            try await Task.sleep(for: .seconds(0.05))
            XCTAssertTrue(host.isResting, "woken for nothing")
        }
        progress = 0.5
        changes.send()
        let woke = try await waitUntil(timeout: 1) { !host.isResting }
        XCTAssertTrue(woke, "a bookmark moved and nobody drew it")
    }

    // MARK: - The model

    /// Which book goes back on the shelf when the reader closes.
    func testTheBookPutBackIsTheOneThatWasRead() {
        func last(_ newest: (String, Int)?) -> String {
            AppModel.lastRead(opened: "作品/第1巻", at: 100, newest: newest.map { ($0.0, $0.1) },
                              parent: { ServerPath.parent(of: $0) })
        }
        XCTAssertEqual(last(nil), "作品/第1巻")
        XCTAssertEqual(last(("作品/第1巻", 150)), "作品/第1巻")
        XCTAssertEqual(last(("作品/第2巻", 150)), "作品/第2巻", "read on into the next volume")
        XCTAssertEqual(last(("作品/第2巻", 50)), "作品/第1巻", "no page turned: that was an earlier visit")
        XCTAssertEqual(last(("別の作品/第1巻", 150)), "作品/第1巻")
    }

    /// Spellings that only `String` takes for one are two folders.
    func testItemsAreComparedByBytes() {
        let nfc = ShelfItem(kind: .work, path: "が", title: "が"), nfd = ShelfItem(
            kind: .work, path: "か\u{3099}", title: "が")
        XCTAssertEqual(nfc.path, nfd.path)
        XCTAssertNotEqual(nfc, nfd)
        XCTAssertNotEqual(nfc.id, nfd.id)
        XCTAssertEqual(nfc, nfc)
    }

    private func library(_ nodes: [[String: Any]]) async -> LibraryStore {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "nodes": nodes, "generation": 1])
        }
        let s = LibraryStore(api: StubURLProtocol.api(host: "shelf-\(UUID().uuidString.prefix(8)).test"))
        await s.load()
        return s
    }

    private func leaf(_ name: String) -> [String: Any] {
        ["name": name, "type": "folder", "thumb": "p.jpg", "children": [["name": "p.jpg", "type": "image"]]]
    }

    private func folder(_ name: String, _ children: [[String: Any]]) -> [String: Any] {
        ["name": name, "type": "folder", "thumb": "x", "children": children]
    }

    /// The three ways a library is laid out, and what each stands there as
    /// — on the shelf and in the small bookcases on it.
    func testLevelsBecomeBooksSeriesAndBookcases() async {
        let volumes = (1...3).map { leaf("第0\($0)巻") }
        let s = await library([
            folder("作品", volumes), folder("メイン", [folder("サブA", volumes), folder("サブB", volumes)]),
            folder("階層", [folder("グループ", [leaf("猫"), leaf("灯台")]), folder("別", [leaf("塔"), leaf("庭")])]),
            leaf("一冊"),
        ])
        func room(_ path: String) -> [ShelfItem] {
            ShelfLevel.contents(folders: s.levelFolders(path: path), selfTiles: s.selfTiles(path: path),
                                heading: "", isRoot: path.isEmpty, library: s,
                                progress: AppModel().progress).section.items
        }
        XCTAssertEqual(room("").map(\.kind), [.series, .shelf, .shelf, .work])
        XCTAssertEqual(room("").first?.volumes, 3)
        XCTAssertEqual(room("メイン").map(\.kind), [.series, .series])
        XCTAssertEqual(room("階層").map(\.kind), [.shelf, .shelf])
        XCTAssertEqual(room("階層/グループ").map(\.kind), [.work, .work])
        XCTAssertEqual(room("階層/グループ").map(\.path), ["階層/グループ/猫", "階層/グループ/灯台"])
    }

    /// A small bookcase shows what its room would, and that is nothing
    /// hidden. (Normally the folder is not even on the shelf then: hiding
    /// something hides what it is in.)
    func testASmallBookcaseShowsNothingHidden() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "v": 1, "owner": "o", "revision": 1, "hiddenRoots": ["棚/秘密"],
        ]).write(to: dir.appendingPathComponent("o.json"))
        try "o".write(to: dir.appendingPathComponent("last-owner.txt"), atomically: true, encoding: .utf8)
        let s = await library([folder("棚", [leaf("猫"), leaf("秘密"), leaf("灯台")]), leaf("一冊")])
        let visibility = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        s.visibility = visibility
        let progress = AppModel().progress
        func root() -> [ShelfItem] {
            ShelfLevel.contents(folders: s.levelFolders(path: ""), selfTiles: [], heading: "", isRoot: true,
                                library: s, progress: progress).section.items
        }
        XCTAssertEqual(root().map(\.title), ["一冊"])
        let shelf = ShelfItem(kind: .shelf, path: "棚", title: "棚")
        let closed = ShelfLevel.inside(shelf, library: s, progress: progress)
        XCTAssertEqual(closed.section.items.map(\.title), ["猫", "灯台"])
        XCTAssertEqual(closed.total, 2)
        visibility.showAll = true
        XCTAssertEqual(root().map(\.title), ["棚", "一冊"])
        XCTAssertEqual(ShelfLevel.inside(shelf, library: s, progress: progress).total, 3)
    }

    /// The grid has a download button on "read this folder itself"; the
    /// shelf has none, so its menu must offer the same.
    func testAFoldersOwnPagesCanBeDownloadedFromTheMenu() {
        let offline = OfflineStore(apiProvider: { nil }, root: FileManager.default.temporaryDirectory
            .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        func titles() -> [String] {
            BrowseMenu.selfItems(path: "棚", offline: offline, open: { _, _ in }).map(\.title)
        }
        XCTAssertEqual(titles(), ["読む", "最初から読む", "ダウンロード"])
        offline.testPut(OfflineStore.LeafRecord(
            folder: "棚", pageCount: 1, cachedCount: 1, bytes: 1, thumb: "p.jpg", names: ["p.jpg"],
            addedAt: 0, lastReadAt: 0))
        XCTAssertEqual(titles(), ["読む", "最初から読む", "削除"])
        XCTAssertEqual(BrowseMenu.selfItems(path: "棚", open: { _, _ in }).map(\.title), ["読む", "最初から読む"],
                       "the grid keeps its button")
    }

    /// Offline a small bookcase holds what the room does: branches with
    /// nothing on the device are not in it.
    func testASmallBookcaseOfflineShowsWhatIsHere() async {
        let s = await library([folder("棚", [folder("A", [leaf("猫"), leaf("塔")]),
                                             folder("B", [leaf("灯台"), leaf("庭")])])])
        let offline = OfflineStore(apiProvider: { nil }, root: FileManager.default.temporaryDirectory
            .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        s.offline = offline
        s.online = OnlineStatusStore(apiProvider: { nil })
        offline.testPut(OfflineStore.LeafRecord(
            folder: "棚/A/猫", pageCount: 1, cachedCount: 1, bytes: 1, thumb: "p.jpg", names: ["p.jpg"],
            addedAt: 0, lastReadAt: 0))
        let shelf = ShelfItem(kind: .shelf, path: "棚", title: "棚")
        let inside = ShelfLevel.inside(shelf, library: s, progress: AppModel().progress)
        XCTAssertEqual(inside.section.items.map(\.path), ["棚/A"])
        XCTAssertEqual(inside.section.items.map(\.kind), [.shelf])
    }

    /// Offline and not downloaded: the book is told so and never opened.
    func testRefusedWorkNeverLeavesTheShelf() {
        let model = AppModel()
        XCTAssertFalse(model.online.isOnline)
        var refused = 0, opening = 0
        let stage = ShelfStage(opening: { _, _ in opening += 1 }, refused: { refused += 1 },
                               returning: { _ in })
        model.openWork("nowhere", stage: stage)
        XCTAssertEqual(refused, 1)
        XCTAssertEqual(opening, 0)
        XCTAssertNil(model.openReader)
    }

    func testShelfIsOnUnlessSwitchedOff() {
        let key = AppConfig.shelfKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(AppConfig().shelfEnabled)
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertFalse(AppConfig().shelfEnabled)
    }

    // MARK: -

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        return condition()
    }
}
