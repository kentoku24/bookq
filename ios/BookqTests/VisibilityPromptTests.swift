import SwiftUI
import XCTest
@testable import Bookq

/// What is asked before a folder is hidden or shown again, and what is said
/// when the change could not be made. `VisibilityPrompt.shown` is the alert
/// word for word.
@MainActor
final class VisibilityPromptTests: XCTestCase {
    nonisolated private static let visibility = "/api/v1/folder-visibility"
    private static let everybody =
        "このサーバーを使う全員の棚から消えます。全表示モードでいつでも戻せます。"
    private static let unsure = "一緒に変わる作品を確かめられませんでした。"
    private static let tryAgain = "サーバーにつながっているときに、もう一度お試しください。"

    private var dir: URL!
    private var clock: ManualClock!
    private var store: VisibilityStore!
    private var prompt: VisibilityPrompt!

    override func setUp() async throws {
        StubURLProtocol.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        // A store that lives on reads its list again, from the next test's stub.
        (prompt, store) = (nil, nil)
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    /// A 全表示モード with `hidden` applied. The server answers with `works`
    /// about the works, with `puts` about the n-th change and, when it is
    /// `reachable`, with the list the last change left. The first change is
    /// answered once `answers` is open.
    private func begin(hidden: [String] = [], reachable: Bool = true,
                       puts: [StubURLProtocol.Response] = [], answers: AsyncGate? = nil,
                       works: @escaping @Sendable (URLRequest) async -> StubURLProtocol.Response) {
        StubURLProtocol.reset()
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == Self.visibility else { return await works(req) }
            guard reachable else { return .init(status: 500, body: Data()) }
            let sent = Self.puts.count
            if req.httpMethod == "PUT" {
                if sent == 1 { await answers?.wait() }
                return puts.indices.contains(sent - 1) ? puts[sent - 1] : .init(status: 500, body: Data())
            }
            return puts.prefix(sent).last { $0.status == 200 } ?? Self.snapshot(rev: 1, hidden)
        }
        let api = StubURLProtocol.api()
        let clock = ManualClock()
        // Its own folder: the list the one before kept is not its to start from.
        let store = VisibilityStore(apiProvider: { api },
                                    cacheDir: dir.appendingPathComponent(UUID().uuidString))
        store.testApply(owner: "o1", revision: 1, roots: hidden)
        store.showAll = true
        prompt = VisibilityPrompt(visibility: store, apiProvider: { api },
                                  sleep: { try await clock.sleep($0) })
        (self.clock, self.store) = (clock, store)
    }

    nonisolated private static func works(_ works: [(title: String, roots: [String])]) -> StubURLProtocol.Response {
        StubURLProtocol.json(["works": works.enumerated().map { i, work in
            ["id": "w\(i)", "title": work.title, "folder": "", "roots": work.roots,
             "books": [] as [Any]] as [String: Any]
        }])
    }

    nonisolated private static func snapshot(rev: Int, _ roots: [String]) -> StubURLProtocol.Response {
        StubURLProtocol.json(["owner": "o1", "revision": rev, "hiddenRoots": roots])
    }

    nonisolated private static var puts: [StubURLProtocol.Rec] {
        StubURLProtocol.requests.filter { $0.request.httpMethod == "PUT" }
    }

    /// Taps the eye of `path` and waits for the alert.
    private func ask(_ path: String, hides: Bool, file: StaticString = #filePath,
                     line: UInt = #line) async throws -> VisibilityPrompt.Dialog {
        prompt.ask(path, hides: hides)
        return try await alert(file: file, line: line)
    }

    private func alert(file: StaticString = #filePath,
                       line: UInt = #line) async throws -> VisibilityPrompt.Dialog {
        let came = await eventually { self.prompt.shown != nil }
        XCTAssertTrue(came, "no alert", file: file, line: line)
        return try XCTUnwrap(prompt.shown, file: file, line: line)
    }

    /// Taps the button that makes the change: the alert closes with it.
    private func confirm(file: StaticString = #filePath, line: UInt = #line) throws {
        let shown = try XCTUnwrap(prompt.shown, file: file, line: line)
        prompt.confirm(try XCTUnwrap(shown.change, file: file, line: line))
        prompt.close(shown)
    }

    // MARK: - The question

    func testHidingSaysWhatGoesAlong() async throws {
        let gone = [("A", ["作者"]), ("B", ["作者"])]
        begin { req in
            XCTAssertNil(req.url?.query, "hiding asks for the works on the shelf")
            return Self.works(gone + [("D", ["作者", "G"]), ("elsewhere", ["G"])])
        }
        var alert = try await ask("作者", hides: true)
        XCTAssertEqual(alert.title, "「作者」を棚から隠しますか？")
        XCTAssertEqual(alert.message,
                       "同じフォルダにある「A」「B」も一緒に隠れます。「D」は一部の巻が隠れます。"
                           + "このサーバーを使う全員の棚から消えます。全表示モードでいつでも戻せます。")
        XCTAssertEqual(alert.dismiss, "やめる")
        XCTAssertEqual(alert.confirm, "隠す")
        prompt.close(alert)

        begin { _ in
            Self.works(gone + ["D", "E", "F", "H"].map { ($0, ["作者", "G"]) })
        }
        alert = try await ask("作者", hides: true)
        XCTAssertEqual(alert.message,
                       "同じフォルダにある「A」「B」も一緒に隠れます。"
                           + "「D」「E」「F」ほか 1 作品は一部の巻が隠れます。" + Self.everybody)

        // Nothing goes along. A flattened folder is named as its tile is.
        begin { _ in Self.works([("vol1", ["Series/vol1"])]) }
        alert = try await ask("Series/vol1", hides: true)
        XCTAssertEqual(alert.title, "「vol1」を棚から隠しますか？")
        XCTAssertEqual(alert.message, Self.everybody)
        await settle(0.1)
        XCTAssertTrue(Self.puts.isEmpty)
    }

    func testShowingSaysWhatComesBack() async throws {
        begin(hidden: ["F"]) { req in
            XCTAssertEqual(req.url?.query, "hidden=only", "showing asks for the hidden works")
            return Self.works([("A", ["F"]), ("B", ["F"])])
        }
        var alert = try await ask("F", hides: false)
        XCTAssertEqual(alert.title, "「F」を棚に戻しますか？")
        XCTAssertEqual(alert.message, "同じフォルダにある「A」「B」も一緒に戻ります。"
            + "このサーバーを使う全員の棚に出ます。")
        XCTAssertEqual(alert.dismiss, "やめる")
        XCTAssertEqual(alert.confirm, "戻す")
        prompt.close(alert)

        begin(hidden: ["F"]) { _ in Self.works([("A", ["F"])]) }
        alert = try await ask("F", hides: false)
        XCTAssertEqual(alert.message, "このサーバーを使う全員の棚に出ます。")
        await settle(0.1)
        XCTAssertTrue(Self.puts.isEmpty)
    }

    func testWithoutTheListItStillAsks() async throws {
        let never = AsyncGate()
        begin { _ in
            await never.wait()
            return Self.works([("A", ["F"]), ("B", ["F"])])
        }
        prompt.ask("F", hides: true)
        let waits = await eventually { self.clock.sleeping == 1 }
        XCTAssertTrue(waits)
        clock.advance(by: 2.9)
        await settle(0.1)
        XCTAssertNil(prompt.shown, "asked before the 3 seconds were over")
        clock.advance(by: 0.1)
        var alert = try await alert()
        XCTAssertEqual(alert.title, "「F」を棚から隠しますか？")
        XCTAssertEqual(alert.message, Self.unsure + Self.everybody)
        // The list coming in late changes nothing.
        never.resume()
        await settle(0.1)
        XCTAssertEqual(prompt.shown, alert)
        prompt.close(alert)
        XCTAssertNil(prompt.shown)

        begin { _ in .init(status: 500, body: Data()) }
        alert = try await ask("F", hides: true)
        XCTAssertEqual(alert.message, Self.unsure + Self.everybody)
        XCTAssertEqual(clock.now, 0, "a refusal is not waited out")
        prompt.close(alert)

        begin(hidden: ["F"]) { _ in .init(status: 500, body: Data()) }
        alert = try await ask("F", hides: false)
        XCTAssertEqual(alert.message, Self.unsure + "このサーバーを使う全員の棚に出ます。")
    }

    // MARK: - The answer

    func testCancelSendsNothing() async throws {
        begin(hidden: ["G"]) { _ in Self.works([]) }
        let alert = try await ask("F", hides: true)
        prompt.close(alert)
        await settle()
        XCTAssertNil(prompt.shown)
        XCTAssertEqual(Self.puts.count, 0)
        XCTAssertEqual(store.hiddenRoots, ["G"])
        XCTAssertFalse(store.saving)
    }

    func testAFailureIsToldAndTheNextStillGoes() async throws {
        let refused = StubURLProtocol.Response(status: 500, body: Data())
        let answers = AsyncGate()
        begin(puts: [refused, Self.snapshot(rev: 2, ["B"])], answers: answers) { _ in Self.works([]) }
        _ = try await ask("A", hides: true)
        try confirm()
        _ = try await ask("B", hides: true)
        try confirm()
        XCTAssertNil(prompt.shown)
        answers.resume()
        var alert = try await alert()
        XCTAssertEqual(alert.title, "隠せませんでした")
        XCTAssertEqual(alert.message, "サーバーにつながっているときに、もう一度お試しください。")
        XCTAssertNil(alert.change)
        XCTAssertEqual(alert.dismiss, "OK")
        XCTAssertNil(alert.confirm)
        let sent = await eventually { self.store.isHidden("B") }
        XCTAssertTrue(sent, "the next change was not made")
        XCTAssertFalse(store.isHidden("A"))
        XCTAssertEqual(Self.puts.count, 2)
        XCTAssertNil(store.statusText)
        prompt.close(alert)
        XCTAssertNil(prompt.shown, "told once")

        // Showing again.
        begin(hidden: ["A"], puts: [refused]) { _ in Self.works([]) }
        _ = try await ask("A", hides: false)
        try confirm()
        alert = try await self.alert()
        XCTAssertEqual(alert.title, "棚に戻せませんでした")
        XCTAssertEqual(alert.message, Self.tryAgain)
        XCTAssertTrue(store.isHidden("A"))
        XCTAssertNil(store.statusText)

        // The server is not there: the kept list is all there is.
        begin(hidden: ["G"], reachable: false) { _ in .init(status: 500, body: Data()) }
        await store.refresh()
        XCTAssertTrue(store.readOnly)
        _ = try await ask("A", hides: true)
        try confirm()
        alert = try await self.alert()
        XCTAssertEqual(alert.title, "隠せませんでした")
        XCTAssertEqual(alert.message, Self.tryAgain)
        XCTAssertEqual(Self.puts.count, 0)
        XCTAssertEqual(store.hiddenRoots, ["G"])
        XCTAssertEqual(store.statusText, "オフライン（変更不可）")
    }

    /// The alerts on screen, over the reader too: one that follows another at
    /// once replaces it, also when it reads the same.
    func testAnAlertThatFollowsAnotherComesUp() async throws {
        struct Screen: View {
            let prompt: VisibilityPrompt
            @State var reads = true
            var body: some View {
                Color.clear
                    .fullScreenCover(isPresented: $reads) { Color.black }
                    .background(VisibilityAlert(prompt: prompt))
            }
        }
        let refused = StubURLProtocol.Response(status: 500, body: Data())
        begin(puts: [refused, refused]) { _ in Self.works([]) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(prompt: prompt))
        window.isHidden = false
        defer { window.isHidden = true }

        func onScreen() -> [UIAlertController] {
            scene.windows.filter { !$0.isHidden }.compactMap {
                $0.rootViewController?.presentedViewController as? UIAlertController
            }
        }
        /// The one alert that is up, once it is another than `last`.
        func next(after last: UIAlertController? = nil, line: UInt = #line) async throws -> UIAlertController {
            let came = await eventually { onScreen().count == 1 && onScreen().first !== last }
            XCTAssertTrue(came, "\(onScreen().map { $0.title ?? "-" })", line: line)
            return try XCTUnwrap(onScreen().first, line: line)
        }

        let covered = await eventually {
            window.rootViewController?.presentedViewController?.isBeingPresented == false
        }
        XCTAssertTrue(covered)
        _ = try await ask("A", hides: true)
        let question = try await next()
        XCTAssertEqual(question.title, "「A」を棚から隠しますか？")
        XCTAssertEqual(question.message, Self.everybody)
        XCTAssertEqual(question.actions.map(\.title), ["やめる", "隠す"])
        try confirm()
        prompt.confirm(.init(path: "B", hides: true))

        let first = try await next(after: question)
        XCTAssertEqual(first.title, "隠せませんでした")
        XCTAssertEqual(first.message, Self.tryAgain)
        XCTAssertEqual(first.actions.map(\.title), ["OK"])
        let both = await eventually { Self.puts.count == 2 && !self.store.saving }
        XCTAssertTrue(both)
        await settle(0.1)
        XCTAssertTrue(onScreen().first === first, "the second refusal waits for the first to be read")
        prompt.close(try XCTUnwrap(prompt.shown))

        let second = try await next(after: first)
        XCTAssertEqual(second.title, "隠せませんでした")
        prompt.close(try XCTUnwrap(prompt.shown))
        let gone = await eventually { onScreen().isEmpty }
        XCTAssertTrue(gone)
        XCTAssertNotNil(window.rootViewController?.presentedViewController, "the reader went with it")
    }

    /// The keys are the alert's while one is up, and go back to where they
    /// were in the very turn the last one closes: nothing that is still
    /// fading, or never does in the background, keeps them.
    func testTheKeysAreTheAlertsAndGoBack() async throws {
        final class Reader: UIViewController {
            let field = UITextField()
            override var canBecomeFirstResponder: Bool { true }
        }
        let refused = StubURLProtocol.Response(status: 500, body: Data())
        begin(hidden: ["C"], puts: [refused, refused]) { _ in Self.works([]) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let theApps = scene.keyWindow
        let window = UIWindow(windowScene: scene), reader = Reader()
        window.rootViewController = reader
        reader.view.addSubview(reader.field)
        reader.view.addSubview(VisibilityAlert.Anchor(prompt))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            theApps?.makeKey()
        }

        /// The title of the alert the keys go to.
        func keyAlert() -> String? {
            (scene.keyWindow?.rootViewController?.presentedViewController as? UIAlertController)?.title
        }

        XCTAssertTrue(reader.becomeFirstResponder())
        _ = try await ask("A", hides: true)
        XCTAssertEqual(keyAlert(), "「A」を棚から隠しますか？")
        try confirm()
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(reader.isFirstResponder)

        // Two refusals: from one to the other they stay with the alerts.
        prompt.confirm(.init(path: "B", hides: true))
        _ = try await alert()
        let both = await eventually { Self.puts.count == 2 && !self.store.saving }
        XCTAssertTrue(both)
        await settle(0.1)
        XCTAssertEqual(keyAlert(), "隠せませんでした")
        prompt.close(try XCTUnwrap(prompt.shown))
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(keyAlert(), "隠せませんでした")
        prompt.close(try XCTUnwrap(prompt.shown))
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(reader.isFirstResponder)

        // A field's keyboard goes while the question is up. This one is
        // taken back, not answered.
        XCTAssertTrue(reader.field.becomeFirstResponder())
        _ = try await ask("C", hides: false)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(reader.field.isFirstResponder)
        store.showAll = false
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(reader.field.isFirstResponder)
        await settle(0.6)
        XCTAssertTrue(window.isKeyWindow, "the alert took them again while it went")
        XCTAssertTrue(reader.field.isFirstResponder)
    }

    /// A question would name what is hidden: it does not outlive 全表示モード,
    /// neither on screen nor while it is being put together.
    func testLeavingShowAllTakesTheQuestionBack() async throws {
        let slow = AsyncGate()
        begin(hidden: ["F"]) { _ in
            if StubURLProtocol.hits(path: "api/v1/works") == 2 { await slow.wait() }
            return Self.works([])
        }
        _ = try await ask("F", hides: false)
        store.showAll = false
        XCTAssertNil(prompt.shown)
        prompt.ask("F", hides: false)
        await settle(0.1)
        XCTAssertNil(prompt.shown, "asked in 通常モード")
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 1)

        store.showAll = true
        prompt.ask("F", hides: false)
        let asked = await eventually { StubURLProtocol.hits(path: "api/v1/works") == 2 }
        XCTAssertTrue(asked)
        store.showAll = false
        slow.resume()
        await settle(0.1)
        XCTAssertNil(prompt.shown)
    }
}
