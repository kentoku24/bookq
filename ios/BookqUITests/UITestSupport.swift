import Accelerate
import XCTest

/// Shared launch configuration for the Bookq UI tests.
///
/// The app under test is pointed at a TEST_MODE bookq server through the
/// `-serverURL` / `-testToken` launch arguments `AppModel` reads
/// (`injectedServerURL` / `injectedTestToken`, DEBUG-only). TEST_MODE
/// servers accept any Bearer token, but the access JWT's `sub` claim is
/// decoded client-side to build `AuthUser` — so the token only needs a
/// decodable payload, never a valid signature.
enum UITestSupport {
    /// TEST_MODE server base URL. Overridable through the test runner's
    /// environment — ios-ui-test.sh injects BOOKQ_UI_TEST_SERVER_URL into
    /// the xctestrun so the app always matches the URL it health-gated.
    /// The default is IPv4 loopback, not localhost: on hosts where
    /// localhost resolves to ::1 a foreign service can hold :8080.
    static let serverURL: String = {
        let env = ProcessInfo.processInfo.environment["BOOKQ_UI_TEST_SERVER_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty == false) ? env! : "http://127.0.0.1:8080"
    }()

    /// Unsigned JWT-shaped token (`header.payload.sig`): the payload
    /// carries the `sub`/`name` claims `AuthManager.user(fromAccessToken:)`
    /// decodes. Signature is never checked client- or server-side here.
    static let testToken: String = {
        func b64url(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(#"{"alg":"none","typ":"JWT"}"#)
        let payload = b64url(
            #"{"sub":"ui-test@bookq.local","name":"UI Test","exp":4102444800}"#)
        return "\(header).\(payload).sig"
    }()

    /// Runs the whole suite with pages that turn as paper (the feature flag
    /// `ReaderPreferences.paperPageTurn`), which is off by default:
    /// `TEST_RUNNER_BOOKQ_UI_TEST_PAPER=1 xcodebuild test …`.
    static let paperByDefault =
        ProcessInfo.processInfo.environment["BOOKQ_UI_TEST_PAPER"] == "1"

    /// Launch the app pre-configured for the TEST_MODE fixture server.
    /// `extraArguments` follow the standard ones (`-perfMonitor`).
    ///
    /// Every test method starts from clean persisted state — positions,
    /// pair-sync and layout prefs would otherwise leak between tests
    /// sharing one app install. `reset: false` launches the app once more
    /// inside a test with what the launch before left on the device.
    @MainActor
    static func launch(_ app: XCUIApplication, reset: Bool = true,
                       extraArguments: [String] = [], paper: Bool = paperByDefault) {
        app.launchArguments = [
            "-serverURL", serverURL,
            "-testToken", testToken,
            // Its fade can leave XCTest waiting before every tap.
            "-uitestNoStatusBarFade",
        ] + (reset ? ["-uitestReset"] : [])
            + (paper ? ["-bookq.reader.paperPageTurn", "<true/>"] : []) + extraArguments
        app.launch()
    }
}

/// What the display shows, whatever the app says about it.
enum Display {
    /// How bright the screen is on average, over all its pixels, 0…1.
    @MainActor
    static func luminance(file: StaticString = #filePath, line: UInt = #line) throws -> Double {
        let picture = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage, file: file, line: line)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue), file: file, line: line)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        var buffer = vImage_Buffer(data: context.data, height: vImagePixelCount(picture.height),
                                   width: vImagePixelCount(picture.width),
                                   rowBytes: context.bytesPerRow)
        var counts = [vImagePixelCount](repeating: 0, count: 256)
        XCTAssertEqual(vImageHistogramCalculation_Planar8(&buffer, &counts, vImage_Flags(kvImageNoFlags)),
                       kvImageNoError, file: file, line: line)
        let sum = counts.enumerated().reduce(0.0) { $0 + Double($1.offset) * Double($1.element) }
        return sum / Double(picture.width * picture.height) / 255
    }

    /// Waits until the screen is at most half as bright as `before`.
    @MainActor
    static func waitForDark(comparedTo before: Double, within seconds: TimeInterval,
                            _ message: String, file: StaticString = #filePath,
                            line: UInt = #line) throws {
        try wait(until: { $0 <= before / 2 }, before, within: seconds, message, file, line)
    }

    /// Waits until it is brighter than that again.
    @MainActor
    static func waitForLight(comparedTo before: Double, within seconds: TimeInterval,
                             _ message: String, file: StaticString = #filePath,
                             line: UInt = #line) throws {
        try wait(until: { $0 > before / 2 }, before, within: seconds, message, file, line)
    }

    @MainActor
    private static func wait(until isSo: (Double) -> Bool, _ before: Double,
                             within seconds: TimeInterval, _ message: String,
                             _ file: StaticString, _ line: UInt) throws {
        let end = Date().addingTimeInterval(seconds)
        var now = try luminance(file: file, line: line)
        while !isSo(now) {
            guard Date() < end else {
                return XCTFail("\(message): \(now), \(before) before", file: file, line: line)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            now = try luminance(file: file, line: line)
        }
    }
}

/// The TEST_MODE server, seen from another device of the same reader.
enum Server {
    private static func ask(_ method: String, _ path: String, _ query: [URLQueryItem] = [],
                            _ body: Data? = nil,
                            headers: [String: String] = [:]) async throws -> Data {
        var comps = URLComponents(string: UITestSupport.serverURL)!
        // Nothing here may ever write to a real library.
        precondition(comps.host == "127.0.0.1" || comps.host == "localhost")
        comps.path = path
        comps.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: comps.url!)
        request.httpMethod = method
        request.setValue("Bearer \(UITestSupport.testToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        let (data, answer) = try await URLSession.shared.data(for: request)
        guard (200..<300).contains((answer as? HTTPURLResponse)?.statusCode ?? 0) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private static var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// As if nobody had read anything yet. Unlike a DELETE of the
    /// positions it leaves no tombstones, which would turn down a
    /// position written with an earlier time.
    static func forget() async throws {
        _ = try await ask("DELETE", "/api/v1/test-positions-reset")
    }

    /// Another device read `folder` up to `page` (counted from 0) just now.
    static func put(_ folder: String, page: Int, of total: Int) async throws {
        _ = try await ask("PUT", "/api/v1/reading-positions",
                          [URLQueryItem(name: "folder", value: folder)],
                          JSONEncoder().encode(["page": page, "total": total, "ts": nowMs]))
    }

    /// True once the server has this page of `folder` (counted from 0).
    static func waits(_ folder: String, for page: Int, seconds: Double = 40) async throws -> Bool {
        struct Positions: Decodable {
            struct Position: Decodable { var folder: String?; var page: Int }
            var positions: [Position]
        }
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            let all = try JSONDecoder().decode(
                Positions.self, from: await ask("GET", "/api/v1/reading-positions"))
            if all.positions.contains(where: { $0.folder == folder && $0.page == page }) { return true }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    private struct Visibility: Decodable { var owner: String; var hiddenRoots: [String] }

    private static func visibility() async throws -> Visibility {
        try JSONDecoder().decode(Visibility.self, from: await ask("GET", "/api/v1/folder-visibility"))
    }

    /// The folders nobody sees now: there is one list for the whole server.
    static func hiddenFolders() async throws -> [String] { try await visibility().hiddenRoots }

    /// Another device hides the top-level `folder`, or shows it again.
    static func hide(_ folder: String, _ hidden: Bool = true) async throws {
        struct Change: Encodable { var root: String; var hidden: Bool }
        _ = try await ask("PUT", "/api/v1/folder-visibility", [],
                          JSONEncoder().encode(Change(root: folder, hidden: hidden)),
                          headers: ["X-Bookq-Visibility-Owner": try await visibility().owner])
    }

    // MARK: Notes (bookmarks and the like, `/api/v1/reader-state`)

    /// Takes back whatever the reader noted. Neither `-uitestReset` nor
    /// `forget` does: the server keeps every note, a removed one too.
    static func forgetNotes() async throws {
        let notes = try await notes().compactMap { note -> [String: Any]? in
            guard let key = note["key"], let ts = note["ts"] as? Int else { return nil }
            return ["key": key, "value": NSNull(), "ts": ts + 1]
        }
        if !notes.isEmpty { try await put(notes: notes) }
    }

    /// Another device bookmarked `pages` ("Series/vol1/p00.jpg") just now, or
    /// removed their bookmarks. In one request: whoever hears of one of them
    /// has heard of all.
    static func setBookmark(_ on: Bool, _ pages: String...) async throws {
        try await put(notes: pages.map {
            ["key": "mark/" + $0, "value": on ? [String: Any]() : NSNull(), "ts": nowMs]
        })
    }

    /// True once the server has a bookmark on `page`.
    static func waitsForBookmark(_ page: String, seconds: Double = 40) async throws -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if try await notes().contains(where: {
                $0["key"] as? String == "mark/" + page && $0["value"] is [String: Any]
            }) { return true }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    private static func notes() async throws -> [[String: Any]] {
        let answer = try await ask("GET", "/api/v1/reader-state", [URLQueryItem(name: "since", value: "0")])
        let state = try JSONSerialization.jsonObject(with: answer) as? [String: Any]
        guard let items = state?["items"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
        return items
    }

    private static func put(notes: [[String: Any]]) async throws {
        _ = try await ask("PUT", "/api/v1/reader-state", [],
                          JSONSerialization.data(withJSONObject: ["items": notes]))
    }
}

extension XCUIApplication {
    /// Type into a text input only after the software keyboard proves the
    /// tap actually focused it, then validate what landed. `.searchable`
    /// on iOS 27 can otherwise accept a tap visually while XCUITest sees
    /// no keyboard focus; typeText then fails before its own retry ever
    /// taps the field again (#621). Validation also turns a silently
    /// dropped character into a retry instead of a downstream 30s timeout.
    func typeTextReliably(_ text: String, into element: XCUIElement,
                          file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            focusTextInput(element, file: file, line: line)
            element.typeText(text)
            if waitForTextInputValue(element, text, timeout: 2) { return }
            clearTextInput(element, file: file, line: line)
        }
        attachUIState()
        XCTFail("text input never accepted '\(text)' "
                    + "(current value: '\(textInputValue(of: element))')",
                file: file, line: line)
    }

    /// Select a main tab by its title. The tab bar item is the reliable
    /// handle; a plain label match would also hit other controls that
    /// share the word (every idle download button is "ダウンロード").
    func tapTab(_ title: String,
                file: StaticString = #filePath, line: UInt = #line) {
        let item = tabBars.buttons[title].firstMatch
        if item.waitForExistence(timeout: 10) {
            item.tap()
            return
        }
        // Sidebar presentation (regular width): the tab is a cell or a
        // button outside any tab bar, never one of the tile controls.
        let fallback = descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND NOT (identifier BEGINSWITH 'offlineBtn:')",
            title)).firstMatch
        assertExists(fallback, within: 10, "tab '\(title)' not found",
                     file: file, line: line)
        fallback.tap()
    }

    /// Pop one level of the navigation stack. Back-button labels vary by
    /// OS styling (previous title, "戻る", "Back", chevron-only), so try
    /// the known handles first and fall back to the edge-swipe gesture,
    /// which every style supports.
    func tapNavigationBack() {
        let bar = navigationBars.firstMatch
        for key in ["BackButton", "bookq", "戻る", "Back"] {
            let button = bar.buttons[key].firstMatch
            if button.exists, button.isHittable {
                button.tap()
                return
            }
        }
        let start = coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let end = coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Clear a text input and verify the empty state. SearchField exposes
    /// the placeholder as `value` while empty, so a bare string comparison
    /// cannot tell empty from the prompt text.
    func clearTextInput(_ element: XCUIElement,
                        file: StaticString = #filePath, line: UInt = #line) {
        if textInputValue(of: element).isEmpty { return }
        for label in ["テキストを消去", "Clear text"] {
            for button in [element.buttons[label], buttons[label]] {
                guard button.exists, button.isHittable else { continue }
                button.tap()
                if waitForTextInputValue(element, "", timeout: 1.5) { return }
            }
        }

        focusTextInput(element, file: file, line: line)
        let delete = keyboards.keys["delete"]
        let count = textInputValue(of: element).count
        if delete.exists {
            for _ in 0..<max(count + 1, 8) {
                if textInputValue(of: element).isEmpty { break }
                delete.tap()
            }
        }
        if waitForTextInputValue(element, "", timeout: 1.5) { return }
        attachUIState()
        XCTFail("text input did not clear "
                    + "(current value: '\(textInputValue(of: element))')",
                file: file, line: line)
    }

    /// Tap until this field owns keyboard input. Hardware-keyboard mode is
    /// disabled by ios-ui-test.sh; without both the software keyboard and
    /// target-specific focus, typing is not attempted because XCTest cannot
    /// reliably direct text into the field.
    private func focusTextInput(_ element: XCUIElement,
                                file: StaticString = #filePath,
                                line: UInt = #line) {
        for _ in 0..<3 {
            // Always tap the target: an already-visible keyboard can belong
            // to another input. Then require both target-specific keyboard
            // focus and the software keyboard before typeText is allowed to
            // run. XCUIElement.hasFocus is the focus-engine state and stays
            // false for this iOS search field even while it is the keyboard
            // first responder; the XCTest snapshot marks keyboard focus in
            // debugDescription instead.
            element.tap()
            if waitForKeyboardFocus(element, timeout: 2) { return }
        }
        attachUIState()
        XCTFail("text input never gained keyboard focus",
                file: file, line: line)
    }

    private func waitForKeyboardFocus(_ element: XCUIElement,
                                      timeout: TimeInterval) -> Bool {
        let keyboard = keyboards.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if keyboard.exists, reportsKeyboardFocus(element) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        // One read can outlast the whole timeout on a loaded runner: read
        // once more rather than fail on a read that started too early.
        return keyboard.exists && reportsKeyboardFocus(element)
    }

    /// XCTest does not expose keyboard focus in XCUIElementAttributes.
    /// Treat the private property as a positive-only signal when this Xcode
    /// provides it, then fall back to the snapshot rendering. The fallback
    /// was verified against the iOS 27 search field while its public
    /// hasFocus property remained false.
    private func reportsKeyboardFocus(_ element: XCUIElement) -> Bool {
        // Double parentheses: a private selector, deliberately not
        // checked against declared Objective-C methods.
        let selector = Selector(("hasKeyboardFocus"))
        if element.responds(to: selector),
           let focused = element.value(forKey: "hasKeyboardFocus") as? Bool,
           focused {
            return true
        }
        return element.debugDescription.contains("Keyboard Focused")
    }

    private func textInputValue(of element: XCUIElement) -> String {
        let value = element.value as? String ?? ""
        if let placeholder = element.placeholderValue, value == placeholder {
            return ""
        }
        return value
    }

    private func waitForTextInputValue(_ element: XCUIElement,
                                       _ expected: String,
                                       timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if textInputValue(of: element) == expected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return textInputValue(of: element) == expected
    }

    /// Wait until the element `identifier` in `query` is labelled `label`.
    /// The label is part of the element's predicate, so the wait goes
    /// through `waitForExistence`, which reads once more at its deadline.
    /// An `XCTNSPredicateExpectation` on the element stops at the
    /// deadline instead: on a loaded runner one read can take 30 s, and a
    /// read that started before the state arrived failed the wait.
    func assertLabel(_ identifier: String, in query: XCUIElementQuery, equals label: String,
                     within timeout: TimeInterval, _ message: @autoclosure () -> String = "",
                     file: StaticString = #filePath, line: UInt = #line) {
        let match = query.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", identifier, label)).firstMatch
        assertExists(match, within: timeout, message(), file: file, line: line)
    }

    /// Wait for `element` to appear; on timeout attach a screenshot and
    /// the full accessibility tree to the test activity, then fail. A
    /// bare "did not appear" cannot distinguish cover-stuck / login /
    /// empty-level on a CI runner — the attachments land in the
    /// .xcresult that ios-ui-test.sh uploads, so the next flake is
    /// diagnosable instead of a dead timeout.
    func assertExists(_ element: XCUIElement, within timeout: TimeInterval,
                      _ message: @autoclosure () -> String = "",
                      file: StaticString = #filePath, line: UInt = #line) {
        if element.waitForExistence(timeout: timeout) { return }
        attachUIState()
        XCTFail(message().isEmpty
                    ? "\(element) did not appear within \(timeout)s"
                    : message(),
                file: file, line: line)
    }

    /// Same check in reverse — an element that must go away (a dismissed
    /// cover, a withdrawn control) staying visible is a different bug
    /// than the next screen being late.
    func assertGone(_ element: XCUIElement, within timeout: TimeInterval,
                    _ message: @autoclosure () -> String = "",
                    file: StaticString = #filePath, line: UInt = #line) {
        if element.waitForNonExistence(timeout: timeout) { return }
        attachUIState()
        XCTFail(message().isEmpty
                    ? "\(element) still present after \(timeout)s"
                    : message(),
                file: file, line: line)
    }

    /// A screenshot and the accessibility tree, for a wait that failed.
    func attachUIState() {
        XCTContext.runActivity(named: "UI state at timeout") { activity in
            activity.add(XCTAttachment(screenshot: screenshot()))
            activity.add(XCTAttachment(string: debugDescription))
        }
    }
}
