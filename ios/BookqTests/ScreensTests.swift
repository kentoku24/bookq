import BookqCore
import Foundation
import Testing
import UIKit
@testable import Bookq

/// The shelf, the list of volumes and a connected display, as they stand on
/// the screen.
@MainActor
@Suite struct ScreensTests {
    private let host = Host(), server: Parrot, account: Account
    private let one = LibraryPath("潮風/1.zip"), two = LibraryPath("潮風/2.zip")

    init() throws {
        server = try Parrot { [host] in await host.answer($0) }
        account = Account(credentials: Credentials(server: server.url))
    }

    private func volume(_ path: LibraryPath, pages: Int = 3) -> Book {
        Book(path: path, work: "潮風", label: path.raw, parts: [Part(path: path, title: "", pages: pages)],
             pages: (1...pages).map { Page(name: "\($0).jpg", version: "v", width: 800, height: 1200) })
    }

    private func work(_ books: Book..., author: String? = nil) -> Work { work(books, author: author) }

    private func work(_ books: [Book], author: String? = nil) -> Work {
        Work(id: "潮風", title: "潮風", author: author, books: books.map {
            BookSummary(path: $0.path, label: $0.label, pages: $0.pages.count, cover: $0.path.child("1.jpg"), parts: $0.parts)
        })
    }

    private var scene: UIWindowScene {
        get throws { try #require(UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first) }
    }

    /// On screen, in front of everything else.
    private func put(_ c: UIViewController) throws -> UIWindow {
        let w = UIWindow(windowScene: try scene)
        w.rootViewController = c
        w.isHidden = false
        w.layoutIfNeeded()
        return w
    }

    private func find<V: UIView>(_ type: V.Type, in v: UIView) -> [V] {
        v.subviews.flatMap { ($0 as? V).map { [$0] } ?? find(type, in: $0) }
    }

    // MARK: The shelf

    /// The server names a work after its folder and title.
    @Test func twoWorksOfOneNameAreNoReasonToStop() async throws {
        let a = volume(one), b = volume(two)
        host.set([work(a, author: "甲"), work(b, author: "乙")], [a, b])
        await account.library.refresh()
        account.library.record(a.parts[0], page: 1)
        account.library.record(b.parts[0], page: 1)
        #expect(account.library.shelf.reading.count == 2)
        let shelf = ShelfController(account: account), w = try put(shelf)
        defer { w.isHidden = true; account.close() }
        let grid = try #require(find(UICollectionView.self, in: shelf.view).first)
        #expect((0..<grid.numberOfSections).map(grid.numberOfItems) == [1, 1])
    }

    @Test func pullingTheShelfDownLooksForBooksThatWereAdded() async throws {
        let a = volume(one), other = Work(id: "灯台", title: "灯台", books: work(volume(two)).books)
        host.set([work(a)], [a])
        host.add([work(a), other])
        await account.library.refresh()
        let shelf = ShelfController(account: account), w = try put(shelf)
        defer { w.isHidden = true; account.close() }
        let grid = try #require(find(UICollectionView.self, in: shelf.view).first)
        #expect(grid.numberOfItems(inSection: 0) == 1)
        let control = try #require(grid.refreshControl)
        control.beginRefreshing()
        control.sendActions(for: .valueChanged)
        #expect(await until(within: 10) { !control.isRefreshing })
        #expect(server.heard.contains { $0.hasPrefix("POST") && $0.contains("/api/v1/index/refresh") })
        #expect(grid.numberOfItems(inSection: 0) == 2)
    }

    // MARK: Hidden works

    private let night = LibraryPath("夜汽車/1.zip")

    private func hideOne() async {
        let a = volume(one), b = volume(night)
        var sea = work(a), train = work(b)
        sea.roots = [one.root]
        train.id = "夜汽車"
        train.title = "夜汽車"
        train.roots = [night.root]
        host.set([sea, train], [a, b])
        host.hide(night.root)
        await account.library.refresh()
    }

    private func menu(of w: Work) async throws -> [String] {
        let v = VolumesController(work: w, account: account), window = try put(v)
        defer { window.isHidden = true }
        let more = try #require(find(UIButton.self, in: v.view).first { $0.accessibilityLabel == "この作品の操作" })
        #expect(await until(within: 10) { more.menu != nil })
        #expect(more.isHidden == more.menu?.children.isEmpty)
        return more.menu?.children.map(\.title) ?? []
    }

    @Test func nothingTellsOfHiddenWorksUntilTheyAreRevealed() async throws {
        await hideOne()
        let shelf = ShelfController(account: account), w = try put(shelf)
        defer { w.isHidden = true; account.close() }
        let grid = try #require(find(UICollectionView.self, in: shelf.view).first)
        func words(_ v: UIView? = nil) -> [String] {
            grid.layoutIfNeeded()
            return (v ?? shelf.view).subviews.filter { !$0.isHidden }.flatMap { v in [(v as? UILabel)?.text].compactMap { $0 } + words(v) }
        }
        #expect(grid.numberOfItems(inSection: 0) == 1)
        #expect(!words().contains { $0.contains("夜汽車") || $0.contains("非表示") || $0.contains("全表示") })
        let name = try #require(find(NameView.self, in: shelf.view).first)
        #expect(try await menu(of: account.library.works[0]) == [])

        name.onPull?()
        #expect(await until(within: 10) { grid.numberOfItems(inSection: 0) == 2 })
        #expect(await until(within: 10) { words().contains("夜汽車") && words().contains { $0.contains("非表示") } })
        #expect(try await menu(of: account.library.works[0]) == ["棚から隠す"])
        #expect(try await menu(of: account.library.works[1]) == ["棚に戻す"])

        name.onPull?()
        #expect(grid.numberOfItems(inSection: 0) == 1)
        #expect(!words().contains { $0.contains("夜汽車") || $0.contains("非表示") })
    }

    /// The list of its volumes is open while someone hides the work.
    @Test func theVolumesOfAHiddenWorkLeaveTheScreen() async throws {
        await hideOne()
        host.hide()
        await account.library.refresh()
        let shelf = ShelfController(account: account), w = try put(shelf)
        defer { w.isHidden = true; account.close() }
        let volumes = VolumesController(work: try #require(account.library.work(with: night)), account: account)
        shelf.present(volumes, animated: false)
        try #require(await until(within: 5) { volumes.viewIfLoaded?.window != nil && !volumes.isBeingPresented })
        host.hide(one.root)
        await account.library.refresh()
        #expect(shelf.presentedViewController == volumes)
        host.hide(night.root)
        await account.library.refresh()
        #expect(await until(within: 10) { shelf.presentedViewController == nil })
    }

    /// Out of reach of the server, the shelf says that there is something to
    /// read when that is hidden.
    @Test func whatIsHiddenIsNotPromised() async throws {
        await hideOne()
        account.store.addFile("1.jpg", book: night, bytes: 1)
        let shelf = ShelfController(account: account), w = try put(shelf)
        defer { w.isHidden = true; account.close() }
        func says(_ text: String) -> Bool { find(UILabel.self, in: shelf.view).contains { $0.text?.contains(text) == true } }
        host.fail(true)
        await account.library.refresh()
        #expect(await until(within: 10) { says("サーバーにつながりません") })
        try await Task.sleep(for: .milliseconds(300))
        #expect(!says("このまま読めます"))
        account.store.addFile("1.jpg", book: one, bytes: 1)
        shelf.reload()
        #expect(await until(within: 10) { says("このまま読めます") })
    }

    /// Someone hides the book that is being read here.
    @Test func aBookThatIsHiddenLeavesTheScreen() async throws {
        final class Room: ReaderHost {
            var closed = 0
            func readerWantsToClose(_ reader: ReaderController) { closed += 1 }
            func readerWantsToOpen(_ work: Work, _ spot: Spot) {}
            func readerPulled(_ y: CGFloat) {}
            func readerTouched() -> Bool { false }
        }
        await hideOne()
        host.hide()
        await account.library.refresh()
        let book = try #require(account.library.work(with: night)), room = Room()
        let reader = ReaderController(session: ReadingSession(account: account, work: book, spot: Spot(book: night, page: 1)))
        reader.host = room
        let w = try put(reader)
        defer { w.isHidden = true; reader.willClose(); account.close() }
        #expect(account.unfinished?.work == book)
        host.hide(one.root)
        await account.library.refresh()
        #expect(room.closed == 0)
        host.hide(night.root)
        await account.library.refresh()
        #expect(await until(within: 10) { room.closed > 0 })
        // Nor does it come back with the app.
        #expect(account.open?.reading == true && account.unfinished == nil)
    }

    // MARK: The volumes

    /// Notices when it is taken off the screen, as a finger on it would.
    private final class Finger: UIView {
        var isLost = false
        override func willMove(toWindow w: UIWindow?) {
            super.willMove(toWindow: w)
            if window != nil, w == nil { isLost = true }
        }
    }

    @Test func aFingerOnAButtonOutlastsWhatComesInMeanwhile() async throws {
        let a = volume(one), all = [a] + (2...6).map { volume(LibraryPath("潮風/\($0).zip")) }
        host.set([work(all)], all)
        account.store.setKept(one, true)
        await account.library.refresh()
        let volumes = VolumesController(work: work(all), account: account), w = try put(volumes)
        defer { w.isHidden = true; account.close() }
        let table = try #require(find(UITableView.self, in: volumes.view).first)
        func says(_ row: Int, _ words: String) -> Bool {
            table.cellForRow(at: IndexPath(row: row, section: 0)).map { find(UILabel.self, in: $0).contains { $0.text?.contains(words) == true } } == true
        }
        // The list has settled.
        #expect(await until(within: 10) { says(0, "0 / 3") })
        try await Task.sleep(for: .milliseconds(500))
        let cells = (0..<4).compactMap { table.cellForRow(at: IndexPath(row: $0, section: 0)) }
        let fingers = cells.map { c in
            let f = Finger()
            c.contentView.addSubview(f)
            return f
        }
        for (i, page) in LoadedBook(a, trims: false).refs.enumerated() {
            account.store.addFile(page!.name, book: one, bytes: 1)
            account.originals.progress.send()
            #expect(await until(within: 10) { says(0, i < 2 ? "\(i + 1) / 3" : "ダウンロード済み") })
        }
        #expect(fingers.allSatisfy { !$0.isLost && $0.window != nil })
        #expect((0..<4).compactMap { table.cellForRow(at: IndexPath(row: $0, section: 0)) } == cells)
    }

    // MARK: A connected display

    /// The system mirrors the device where the app has no window of its own.
    @Test func aDisplayMirrorsTheDeviceUnlessABookIsOpen() throws {
        let scene = try scene, before = scene.windows
        let screen = ExternalScreen(), display = Display(scene)
        defer { account.close() }
        func own() -> Int { scene.windows.filter { !before.contains($0) }.count }
        screen.connected(display)
        #expect(own() == 0 && !screen.isConnected)
        let reader = ReaderController(session: ReadingSession(account: account, work: work(volume(one)), spot: Spot(book: one, page: 0)))
        var changes = 0
        screen.begin(reader) { changes += 1 }
        #expect(own() == 1 && screen.isConnected && screen.size != nil)
        screen.end(reader)
        #expect(own() == 0 && !screen.isConnected)
        screen.disconnected(display)
    }
}
