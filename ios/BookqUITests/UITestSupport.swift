import XCTest

/// Starts the app against a test-mode server.
///
/// The server's address comes from the test runner's environment, so that the
/// app always talks to the one `ios-ui-test.sh` has checked. Nothing here may
/// ever point at a real library: `-uitestReset` starts from an empty device,
/// and the tests read, mark and hide things.
@MainActor
enum UITestSupport {
    static func setting(_ key: String) -> String? {
        let v = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return v?.isEmpty == false ? v : nil
    }

    static let serverURL = setting("BOOKQ_UI_TEST_SERVER_URL") ?? "http://127.0.0.1:8080"

    /// Looks like a token; a test-mode server takes any. The app reads the
    /// address out of it.
    static let token: String = {
        func part(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return part(#"{"alg":"none"}"#) + "." + part(#"{"sub":"ui-test@bookq.local","exp":4102444800}"#) + ".x"
    }()

    static func launch(_ app: XCUIApplication, reset: Bool = true, _ more: [String] = []) {
        app.launchArguments = ["-serverURL", serverURL, "-testToken", token] + (reset ? ["-uitestReset"] : []) + more
        app.launch()
    }
}

@MainActor
extension XCUIApplication {
    /// Tap at a fraction of the width, half way down.
    func tap(at x: CGFloat, _ y: CGFloat = 0.45) {
        coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
    }

    var page: XCUIElement { descendants(matching: .any)["page"].firstMatch }

    /// "3ページ、全44ページ" → 3. Of two pages, the one read first.
    var pageNumber: Int? {
        (page.value as? String).flatMap { Int($0.prefix { $0.isNumber }) }
    }

    func waitForPage(_ n: Int, timeout: TimeInterval = 5) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while pageNumber != n {
            if Date() > until { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }
}
