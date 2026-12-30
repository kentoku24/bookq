import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The server's end of every line a pair opens. It greets each one with
/// HELLO, takes every SET_ACTIVITY, keeps what it hears, and says nothing else
/// but what the test tells it to.
@MainActor
final class PairExchange {
    /// What the lines heard, in the order it was sent.
    private let log = Log()
    /// Every line that was asked for, refused ones included.
    private(set) var lines: [Line] = []
    /// Lines asked for from now on fail at once.
    var isDown = false
    /// Lines opened with this sign-in are turned down, as with an expired one.
    var refusedToken: String?
    /// On the next line that opens, the first frame of this type does not get
    /// out.
    var losesNext: String?
    private var revision = 0
    private var answered: [String: Int] = [:]

    func open() -> PairTransporting {
        let line = Line(index: lines.count, log: log, isDown: isDown,
                        refusedToken: refusedToken, lost: losesNext)
        losesNext = nil
        lines.append(line)
        return line
    }

    // MARK: Hearing

    struct Heard {
        var line: Int
        var text: String
        /// "CLOSED" once this device hung up.
        var type: String
        var frame: [String: Any]
        var payload: [String: Any] { frame["payload"] as? [String: Any] ?? [:] }
    }

    var heard: [Heard] {
        log.entries.map { entry in
            let frame = (try? JSONSerialization.jsonObject(with: Data(entry.text.utf8)))
                as? [String: Any] ?? [:]
            return Heard(line: entry.line, text: entry.text,
                         type: frame["type"] as? String ?? entry.text, frame: frame)
        }
    }

    func heard(_ types: String...) -> [Heard] { heard.filter { types.contains($0.type) } }

    /// The states of every SET_ACTIVITY, in order.
    var activities: [String] {
        heard("SET_ACTIVITY").compactMap { $0.payload["state"] as? String }
    }

    /// The folders of every OPEN_WORK, in order.
    var opened: [String] { heard("OPEN_WORK").compactMap { $0.payload["folder"] as? String } }

    /// The next request of this kind that was not answered yet.
    func next(_ type: String, file: StaticString = #filePath,
              line: UInt = #line) async throws -> Heard {
        let n = answered[type, default: 0]
        guard await eventually({ self.heard(type).count > n }) else {
            XCTFail("no \(type)", file: file, line: line)
            throw URLError(.timedOut)
        }
        answered[type] = n + 1
        return heard(type)[n]
    }

    // MARK: Speaking

    func say(_ frame: [String: Any]) async {
        await lines.last?.say(Self.wire(frame))
    }

    func accept(_ request: Heard, _ data: [String: Any] = [:]) async {
        await lines[request.line].say(Self.wire([
            "type": "ACK", "requestId": request.frame["requestId"]!,
            "request": request.type, "data": data]))
    }

    func refuse(_ request: Heard, _ reason: String) async {
        await lines[request.line].say(Self.wire([
            "type": "REJECT", "requestId": request.frame["requestId"]!,
            "request": request.type, "reason": reason]))
    }

    /// The line breaks; the other side was not told.
    func cut() async { await lines.last?.cut() }

    private static func wire(_ frame: [String: Any]) -> String {
        let frame = frame.merging(["v": 1]) { own, _ in own }
        return String(decoding: try! JSONSerialization.data(withJSONObject: frame),
                      as: UTF8.self)
    }

    // MARK: What a server says

    nonisolated static func seat(_ role: PairRole) -> [String: Any] {
        ["sessionId": "s1", "memberId": role == .leader ? "m1" : "m2",
         "role": role.rawValue, "resumeToken": "token-of-\(role.rawValue)"]
    }

    /// Pages p1.png to p4.png of `folder`, two to a spread: s0 and s1.
    struct Book {
        var folder = "作品A/第1話"
        var epoch = 1
        var offset = 0
    }

    func state(_ phase: PairPhase, _ book: Book? = Book(), spread: String = "s0",
               side: PairSide = .right, leader: String = "active",
               follower: String? = "active") async {
        revision += 1
        var presence = ["m1": ["role": "leader", "status": leader, "name": "iPhone",
                               "ready": true] as [String: Any]]
        if let follower {
            presence["m2"] = ["role": "follower", "status": follower, "name": "iPad",
                              "ready": true]
        }
        await say(["type": "STATE", "sessionId": "s1", "revision": revision,
                   "workEpoch": book?.epoch ?? 0, "manifestVersion": book?.epoch ?? 0,
                   "phase": phase.rawValue, "offset": book?.offset ?? 0,
                   "spreadId": book == nil ? NSNull() : spread,
                   "leaderSide": side.rawValue, "presence": presence,
                   "dataPlane": "server-ws"])
    }

    /// The server made this many STATEs while the device had no line.
    func goOnUnheard(states: Int) { revision += states }

    func table(_ book: Book) async {
        let pages = (1...4).map { ["folder": book.folder, "name": "p\($0).png"] }
        var manifest: [String: Any] = [
            "v": 1, "folder": book.folder, "offset": book.offset,
            "initial": ["spreadId": "s0"],
            "chapters": [["name": book.folder, "folder": book.folder, "pages": pages]],
            "pageRefs": pages,
            "spreadTable": [
                ["id": "s0", "chapterFolder": book.folder, "right": pages[0], "left": pages[1]],
                ["id": "s1", "chapterFolder": book.folder, "right": pages[2], "left": pages[3]],
            ],
        ]
        let digest = CanonicalJSON.manifestDigest(manifest)
        manifest["digest"] = digest
        await say(["type": "MANIFEST", "kind": "manifest-chunk", "sessionId": "s1",
                   "workEpoch": book.epoch, "manifestVersion": book.epoch,
                   "digest": digest!, "index": 0, "count": 1,
                   "data": String(decoding: try! JSONSerialization.data(withJSONObject: manifest),
                                  as: UTF8.self)])
    }

    // MARK: -

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(line: Int, text: String)] = []
        var entries: [(line: Int, text: String)] { lock.withLock { all } }
        func add(_ text: String, line: Int) { lock.withLock { all.append((line, text)) } }
    }

    actor Line: PairTransporting {
        private let index: Int
        private let log: Log
        private let isDown: Bool
        private let refusedToken: String?
        private var events: AsyncStream<PairSocket.Event>.Continuation?
        private var isClosed = false
        private(set) var token: String?
        private var takesActivity = true
        private var lost: String?
        private var held: String?
        private var holding: [CheckedContinuation<Void, Never>] = []

        init(index: Int, log: Log, isDown: Bool, refusedToken: String?, lost: String?) {
            self.index = index
            self.log = log
            self.isDown = isDown
            self.refusedToken = refusedToken
            self.lost = lost
        }

        func connect(url: URL, token: String?) -> AsyncStream<PairSocket.Event> {
            let (stream, events) = AsyncStream.makeStream(of: PairSocket.Event.self)
            self.token = token
            self.events = events
            if isDown {
                events.yield(.failed("down"))
            } else if token != nil, token == refusedToken {
                events.yield(.closed(code: PairSocket.signInExpired, reason: "403"))
            } else {
                events.yield(.open)
                events.yield(.frame(#"{"v":1,"type":"HELLO"}"#))
            }
            return stream
        }

        func send(_ text: String) async throws {
            let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                as? [String: Any]
            let type = frame?["type"] as? String
            if type != nil, type == held {
                await withCheckedContinuation { holding.append($0) }
            }
            guard !isClosed, !isDown else { throw URLError(.networkConnectionLost) }
            if type != nil, type == lost {
                lost = nil
                throw URLError(.networkConnectionLost)
            }
            log.add(text, line: index)
            if type == "SET_ACTIVITY", takesActivity, let id = frame?["requestId"] as? String {
                say(#"{"v":1,"type":"ACK","request":"SET_ACTIVITY","requestId":"\#(id)"}"#)
            }
        }

        /// From now on the test answers SET_ACTIVITY itself (`accept`).
        func leaveActivityToTheTest() { takesActivity = false }

        /// Frames of this type stay on their way until `letGo`.
        func hold(_ type: String) { held = type }

        var isHolding: Bool { !holding.isEmpty }

        func letGo() {
            held = nil
            for one in holding { one.resume() }
            holding = []
        }

        func closeSocket() {
            guard !isClosed else { return }
            isClosed = true
            if !isDown { log.add("CLOSED", line: index) }
            events?.finish()
        }

        func say(_ text: String) { events?.yield(.frame(text)) }
        func cut() { events?.yield(.failed("cut")) }
    }
}

/// The app in a pair whose other end is a `PairExchange`: its own server
/// name, a clock that stands still, and stubbed HTTP.
@MainActor
final class PairBench {
    let exchange = PairExchange()
    let clock = ManualClock()
    let sleep = DeviceSleep()
    private(set) var model: AppModel
    var pair: PairStore { model.pair }
    let server = "https://pair-\(UUID().uuidString.lowercased()).test"
    private(set) var role: PairRole = .leader
    private var window: UIWindow?

    /// Time that went by while the device slept: nobody was woken for it.
    final class DeviceSleep { var seconds: TimeInterval = 0 }

    /// Signed in and online, and past the first answer about hidden works
    /// (`stubHTTP`) unless `knowsHidden` is false.
    static func open(knowsHidden: Bool = true,
                     device: (any DeviceState)? = nil) async -> PairBench {
        let bench = PairBench(device)
        if knowsHidden { await bench.model.visibility.refresh() }
        return bench
    }

    private init(_ device: (any DeviceState)?) {
        model = Self.app(exchange, clock, sleep, device: device)
        model.config.serverURLString = server
        signIn("a@x.jp")
        model.online.reportSuccess()
    }

    private static func app(_ exchange: PairExchange, _ clock: ManualClock,
                            _ sleep: DeviceSleep, device: (any DeviceState)? = nil,
                            isOnScreen: Bool = true) -> AppModel {
        // An address kept from before would boot the app at once.
        UserDefaults.standard.removeObject(forKey: "serverURL")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return AppModel(
            network: cfg,
            auth: AuthManager(session: StubURLProtocol.session()),
            pairTransport: { exchange.open() },
            clock: PairClock(now: { clock.now + sleep.seconds },
                             sleep: { try await clock.sleep($0) }),
            device: device,
            isOnScreen: isOnScreen)
    }

    /// The app is ended — from the app switcher, or by a crash while it is on
    /// screen — and started again, up to the end of its first `boot()`. Only
    /// what it had saved by then is left.
    func relaunch(afterACrash: Bool = false, isOnScreen: Bool = true) async {
        if !afterACrash { model.appPhaseChanged(.background) }
        await settle(0.05)
        let key = pair.savedMemberKey, seat = UserDefaults.standard.data(forKey: key)
        model.library?.stopPolling()
        pair.setAside()
        UserDefaults.standard.set(seat, forKey: key)

        model = Self.app(exchange, clock, sleep, isOnScreen: isOnScreen)
        model.config.serverURLString = server
        seedSignIn("a@x.jp")
        model.configureAPI()
        await model.boot()
    }

    func signIn(_ email: String) {
        seedSignIn(email)
        model.didLogin()
    }

    private func seedSignIn(_ email: String) {
        model.auth.testSeed(TokenPair(.init(
            access_token: Self.token(email), token_type: "Bearer",
            expires_in: 3600, refresh_token: "r")), origin: URL(string: server))
    }

    /// `serial` tells one sign-in of the same person from the next.
    nonisolated static func token(_ email: String, serial: Int = 1) -> String {
        let b64 = { (s: String) in
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let claims = #"{"sub":"\#(email)","name":"\#(email)","exp":9999999999}"#
        return "\(b64("{}")).\(b64(claims)).sig\(serial)"
    }

    /// Ends what the test left running and removes what it stored.
    func tearDown() {
        window?.isHidden = true
        window = nil
        model.library?.stopPolling()
        pair.disconnect()
        // A renewed sign-in is kept in the Keychain.
        model.auth.logout()
        let host = URL(string: server)!.host!
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.contains(host) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
    }

    // MARK: Stubbed HTTP

    /// `hidden` answers the visibility GET (nil: 500), `page` a page image.
    static func stubHTTP(hidden: [String]? = [], page: Int = 200) {
        let png = pagePNG
        StubURLProtocol.handler = { request in
            answer(request, hidden: hidden, page: page, png: png)
        }
    }

    nonisolated static func answer(_ request: URLRequest, hidden: [String]?, page: Int,
                                   png: Data) -> StubURLProtocol.Response {
        let path = request.url?.path ?? ""
        if path == "/api/v1/folder-visibility" {
            guard let hidden else { return .init(status: 500, body: Data()) }
            return StubURLProtocol.json(
                ["owner": "a@x.jp", "revision": 2, "hiddenRoots": hidden])
        }
        if path == "/api/v1/images" {
            let folder = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "folder" }?.value ?? ""
            return StubURLProtocol.json(
                ["folder": folder, "images": ["p1.png", "p2.png", "p3.png", "p4.png"]])
        }
        if path == "/api/v1/version" {
            return StubURLProtocol.json(["version": "test", "api": "v1"])
        }
        if isPageImage(path) { return .init(status: page, body: page == 200 ? png : Data()) }
        return .init(status: 404, body: Data())
    }

    nonisolated static func isPageImage(_ path: String) -> Bool {
        ["/view/", "/image/", "/thumb/"].contains { path.hasPrefix($0) }
    }

    static var pageImageRequests: Int {
        StubURLProtocol.requests.filter { isPageImage($0.request.url?.path ?? "") }.count
    }

    static var pagePNG: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).pngData {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
    }

    // MARK: Time

    /// Time goes by in small steps, and everyone gets to act in between.
    func pass(_ seconds: TimeInterval) async {
        let end = clock.now + seconds
        while clock.now < end - 0.000_1 {
            clock.advance(by: min(0.5, end - clock.now))
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        await settle(0.02)
    }

    /// The server shows that the line stands.
    func ping() async {
        await exchange.say(["type": "PING", "seq": 1])
        await settle(0.01)
    }

    /// Time goes by on a line that stands.
    func passOnLine(_ seconds: TimeInterval) async {
        var left = seconds
        while left > 0.000_1 {
            await ping()
            await pass(min(left, 10))
            left -= 10
        }
    }

    // MARK: Pairing

    /// Which side the leader reads, so that this device holds p1.png.
    var side: PairSide { role == .leader ? .right : .left }

    /// In a pair, with no work open yet.
    func enterPair(as role: PairRole) async throws {
        self.role = role
        let pair = pair
        let entry = Task { @MainActor in
            role == .leader ? try await pair.create() : try await pair.join(code: "123456")
        }
        await exchange.accept(try await exchange.next(role == .leader ? "CREATE" : "JOIN"),
                              PairExchange.seat(role))
        try await entry.value
    }

    /// Both read `book` on its first spread; this device holds p1.png.
    func startReading(as role: PairRole, _ book: PairExchange.Book = .init(),
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        try await enterPair(as: role)
        await share(book)
        let isReading = await eventually {
            self.pair.phase == .reading && self.pair.projection?.ref?.name == "p1.png"
        }
        XCTAssertTrue(isReading, "not reading", file: file, line: line)
    }

    func share(_ book: PairExchange.Book) async {
        await exchange.table(book)
        await exchange.state(.reading, book, side: side)
    }

    /// The server takes the seat back on the newest line and says where
    /// the pair is.
    func acceptResume(_ phase: PairPhase = .reading, _ book: PairExchange.Book = .init(),
                      spread: String = "s0") async throws {
        await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(role))
        await exchange.state(phase, book, spread: spread, side: side)
        await exchange.table(book)
    }

    /// The line breaks, and the app has noticed.
    func cut(file: StaticString = #filePath, line: UInt = #line) async {
        await exchange.cut()
        let isCut = await eventually { self.pair.isReconnecting }
        XCTAssertTrue(isCut, "still connected", file: file, line: line)
    }

    var savedSeat: PairStore.Member? {
        let host = URL(string: server)!.host!
        return UserDefaults.standard.data(forKey: PairStore.storageKey(scope: "\(host)|a@x.jp"))
            .flatMap { try? JSONDecoder().decode(PairStore.Member.self, from: $0) }
    }

    // MARK: Moving the book

    /// Every way to move the shared book, once each.
    func tryEveryMove() {
        pair.turn(delta: 1, crossChapter: true, fromChapter: nil)
        pair.goto(page: PairPageRef(folder: "作品A/第1話", name: "p3.png"))
        pair.setOffset(1)
        pair.swapSides()
    }

    var moves: [String] {
        exchange.heard("TURN", "GOTO", "SET_OFFSET", "SWAP_SIDES").map(\.type)
    }

    // MARK: On screen

    /// The shared reader in a window of the host app, that of `vigil`.
    @discardableResult
    func show(under vigil: Vigil? = nil) -> UIWindow {
        let view = PairedReaderView()
            .environment(vigil)
            .environmentObject(model)
            .environmentObject(model.pair)
            .environmentObject(model.visibility)
            .environmentObject(model.online)
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        self.window = window
        return window
    }

    /// Whether the (red) page image is drawn in the middle of the window.
    var pageIsVisible: Bool {
        guard let window else { return false }
        let middle = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
        return pixels(in: middle).contains { $0[0] > 150 && $0[1] < 100 && $0[2] < 100 }
    }

    /// Whether the window shows buttons or the page count: something white
    /// where the reader has them, above and below the page and the sentences.
    /// (In a unit test SwiftUI's texts are not in the accessibility tree.)
    var chromeIsVisible: Bool {
        guard let window else { return false }
        let (top, rest) = window.bounds.divided(atDistance: 160, from: .minYEdge)
        let (bottom, _) = rest.divided(atDistance: 160, from: .maxYEdge)
        return [top, bottom].contains { part in
            pixels(in: part).contains { $0.prefix(3).allSatisfy { $0 > 150 } }
        }
    }

    /// Whether a view of this kind is in the window.
    func has(_ kind: UIView.Type) -> Bool {
        func find(_ view: UIView) -> Bool { view.isKind(of: kind) || view.subviews.contains(where: find) }
        return window.map(find) ?? false
    }

    /// Red, green, blue and alpha of every point drawn in `part`.
    private func pixels(in part: CGRect) -> [ArraySlice<UInt8>] {
        guard let window else { return [] }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let drawn = UIGraphicsImageRenderer(size: part.size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -part.minX, dy: -part.minY),
                                 afterScreenUpdates: true)
        }
        let width = Int(part.width), height = Int(part.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let image = drawn.cgImage,
              let context = CGContext(data: &bytes, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: bytes.count, by: 4).map { bytes[$0..<$0 + 4] }
    }
}
