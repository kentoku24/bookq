import XCTest

/// Pair reading between the app and a second device that this test plays
/// (`OtherDevice`), through the real TEST_MODE server.
@MainActor
final class PairUITests: XCTestCase {
    private var app: XCUIApplication!
    private var other: OtherDevice?

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // Seats and hidden works live on the server: they must not outlast
        // the test, also when it fails.
        addTeardownBlock { [self] in
            MainActor.assumeIsolated { putThingsBack() }
        }
    }

    private func putThingsBack() {
        if let other { _ = try? fromServer("leave the pair") { await other.leave() } }
        _ = try? fromServer("show Other") { try await Self.setHidden("Other", false) }
    }

    // MARK: The other device

    private func otherDevice(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                             _ act: @escaping @Sendable (OtherDevice) async throws -> Void) throws {
        let other = try XCTUnwrap(other, file: file, line: line)
        do {
            try fromServer(what, file: file, line: line) { try await act(other) }
        } catch {
            app.attachUIState()
            throw error
        }
    }

    private func spread() throws -> String? {
        let other = try XCTUnwrap(other)
        return try fromServer("the other's spread") { await other.spread }
    }

    /// Hides or shows a top-level folder for the reader of both devices.
    private nonisolated static func setHidden(_ root: String, _ hidden: Bool) async throws {
        struct Snapshot: Decodable { var owner: String }
        func ask(_ method: String, owner: String? = nil, body: Data? = nil) async throws -> Data {
            var parts = URLComponents(string: UITestSupport.serverURL)!
            precondition(parts.host == "127.0.0.1" || parts.host == "localhost")
            parts.path = "/api/v1/folder-visibility"
            var request = URLRequest(url: parts.url!)
            request.httpMethod = method
            request.setValue("Bearer \(UITestSupport.testToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(owner, forHTTPHeaderField: "X-Bookq-Visibility-Owner")
            request.httpBody = body
            let (data, answer) = try await URLSession.shared.data(for: request)
            guard (answer as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            return data
        }
        let owner = try JSONDecoder().decode(Snapshot.self, from: await ask("GET")).owner
        struct Change: Encodable { var root: String; var hidden: Bool }
        _ = try await ask("PUT", owner: owner,
                          body: JSONEncoder().encode(Change(root: root, hidden: hidden)))
    }

    // MARK: The app

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func tap(atX x: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
    }

    private func openPairSheet() {
        let button = app.buttons["pairBtn"].firstMatch
        app.assertExists(app.buttons["tile:Series"], within: 60)
        let enabled = app.buttons.matching(NSPredicate(
            format: "identifier == 'pairBtn' AND enabled == true")).firstMatch
        app.assertExists(enabled, within: 30, "the pair button stayed disabled")
        button.tap()
    }

    /// The sheet goes by itself once the shared reader comes up, whose own
    /// button has the same name.
    private func closePairSheet() {
        let close = app.buttons.matching(NSPredicate(
            format: "label == '閉じる' AND identifier != 'pairClose'")).firstMatch
        if close.waitForExistence(timeout: 5) { close.tap() }
    }

    /// The app issues a code, the other device enters it, and the app is
    /// back on the shelf to pick a work.
    private func startPairAsLeader() throws {
        UITestSupport.launch(app)
        openPairSheet()
        app.buttons["コードを発行する"].firstMatch.tap()
        let code = app.staticTexts.matching(NSPredicate(
            format: "identifier == 'pairCode' AND label MATCHES %@", "[0-9]{6}")).firstMatch
        app.assertExists(code, within: 20, "no code was issued")
        let digits = code.label
        other = try fromServer("enter the code") { try await OtherDevice.joining(digits) }
        try otherDevice("both are in") { try await $0.reaches("selecting") }
        closePairSheet()
        closePairedReader()
    }

    private func openVol1() {
        app.assertExists(app.buttons["tile:Series"], within: 30)
        app.buttons["tile:Series"].tap()
        app.assertExists(app.buttons["tile:Series/vol1"], within: 30)
        app.buttons["tile:Series/vol1"].tap()
    }

    /// The paired reader's place reads "`page` / n".
    private func expectPage(_ page: Int, within seconds: TimeInterval = 20,
                            file: StaticString = #filePath, line: UInt = #line) {
        let match = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'pairPage' AND value BEGINSWITH %@", "\(page) / ")).firstMatch
        app.assertExists(match, within: seconds, "the pair never came to page \(page)",
                         file: file, line: line)
    }

    private func closePairedReader(file: StaticString = #filePath, line: UInt = #line) {
        app.assertExists(element("pairClose"), within: 20, file: file, line: line)
        element("pairClose").tap()
        app.assertGone(element("pairClose"), within: 10, file: file, line: line)
    }

    // MARK: -

    func testTwoDevicesTurnCloseAndComeBack() throws {
        try startPairAsLeader()
        openVol1()
        expectPage(1)
        try otherDevice("read vol1") { try await $0.reaches("reading") }
        let first = try spread()

        tap(atX: 0.1)
        expectPage(2)
        try otherDevice("follow the turn") { try await $0.leaves(first) }
        try otherDevice("turn back") { await $0.turn(-1) }
        expectPage(1)

        closePairedReader()
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'pairBanner' AND label CONTAINS %@",
            "ペア中: 次の作品を選ぶか、ここから戻る")).firstMatch
        app.assertExists(row, within: 20, "the shelf's pair row does not lead back")
        row.tap()
        expectPage(1)
    }

    func testThePairOutlivesTheOtherLineAndARelaunch() throws {
        try startPairAsLeader()
        openVol1()
        expectPage(1)
        try otherDevice("read vol1") { try await $0.reaches("reading") }
        let first = try spread()
        tap(atX: 0.1)
        expectPage(2)
        try otherDevice("follow the turn") { try await $0.leaves(first) }

        // Only the other device loses its line.
        try otherDevice("lose the line") { await $0.cut() }
        RunLoop.current.run(until: Date().addingTimeInterval(10))
        expectPage(2, within: 5)
        try otherDevice("come back") {
            try await $0.resume()
            try await $0.reaches("reading")
            await $0.turn(-1)
        }
        expectPage(1)

        // The leader leaves the app, and comes back.
        XCUIDevice.shared.press(.home)
        try otherDevice("the leader is away") { try await $0.reaches("paused") }
        app.activate()
        expectPage(1)
        try otherDevice("the leader reads on") { try await $0.reaches("reading") }

        app.terminate()
        UITestSupport.launch(app, reset: false)
        expectPage(1, within: 30)
        try otherDevice("the leader is back") { try await $0.reaches("reading") }
        let before = try spread()
        tap(atX: 0.1)
        expectPage(2)
        try otherDevice("follow again") { try await $0.leaves(before) }
    }

    func testAFollowerGoesDarkAndReadsAlone() throws {
        try fromServer("hide Other") { try await Self.setHidden("Other", true) }
        UITestSupport.launch(app)
        let device = try fromServer("issue a code") { try await OtherDevice.issuingACode() }
        other = device
        let code = try XCTUnwrap(try fromServer("the code") { await device.code })
        openPairSheet()
        app.typeTextReliably(code, into: app.textFields["6桁のコード"].firstMatch)
        // The sheet moves up with the keyboard: a tap may land beside it.
        let join = app.buttons["参加する"].firstMatch
        for _ in 0..<3 where join.exists {
            join.tap()
            _ = join.waitForNonExistence(timeout: 5)
        }
        try otherDevice("both are in") { try await $0.reaches("selecting") }
        closePairSheet()

        try otherDevice("share vol1") {
            await $0.share("Series/vol1", page: "p00.jpg")
            try await $0.reaches("reading")
        }
        expectPage(1)

        try otherDevice("lose the line") { await $0.cut() }
        app.assertExists(element("pairBlackout"), within: 20, "the screen did not go dark")
        func assertDark(line: UInt = #line) {
            XCTAssertTrue(element("pairBlackout").exists, line: line)
            XCTAssertFalse(element("pairPage").exists, line: line)
            XCTAssertFalse(element("pairClose").exists, line: line)
        }
        assertDark()
        tap(atX: 0.1)
        tap(atX: 0.5)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        assertDark()

        try otherDevice("come back") {
            try await $0.resume()
            try await $0.reaches("reading")
        }
        expectPage(1)

        // A work that is hidden here.
        try otherDevice("share Other") {
            let epoch = await $0.workEpoch
            await $0.share("Other", page: "p00.jpg")
            try await $0.opensAnother(than: epoch)
        }
        app.assertExists(app.staticTexts["この端末では開けない作品です"].firstMatch, within: 20)
        let named = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Other' OR value CONTAINS 'Other'"))
        XCTAssertEqual(named.count, 0, "the hidden work's name is on screen")

        closePairedReader()
        let epoch = try fromServer("the shared work") { await device.workEpoch }
        openVol1()
        app.assertExists(app.staticTexts.matching(NSPredicate(
            format: "identifier == 'readerCounter' AND label == '1 / 3'")).firstMatch, within: 30,
                         "the follower's own reader did not open")
        let after = try fromServer("the shared work") { await device.workEpoch }
        XCTAssertEqual(after, epoch, "the other device's work changed")
    }
}
