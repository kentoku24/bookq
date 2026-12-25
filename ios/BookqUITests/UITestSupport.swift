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

    static func launch(_ app: XCUIApplication, reset: Bool = true, server: String = serverURL, _ more: [String] = []) {
        app.launchArguments = ["-serverURL", server, "-testToken", token] + (reset ? ["-uitestReset"] : []) + more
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

/// The test-mode server, seen from another device.
enum Server {
    private static func ask(_ method: String, _ path: String, _ query: [URLQueryItem], _ body: [String: Int]? = nil,
                            at server: String? = nil) async throws -> Data {
        let usual = await UITestSupport.serverURL
        var c = URLComponents(string: server ?? usual)!
        // Nothing here may ever write to a real library.
        precondition(c.host == "127.0.0.1" || c.host == "localhost")
        c.path = path
        c.queryItems = query.isEmpty ? nil : query
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try body.map { try JSONEncoder().encode($0) }
        let (d, answer) = try await URLSession.shared.data(for: r)
        guard (answer as? HTTPURLResponse)?.statusCode ?? 0 < 300 else { throw URLError(.badServerResponse) }
        return d
    }

    /// As if nobody had read anything yet.
    static func forget(at server: String? = nil) async throws {
        _ = try await ask("DELETE", "/api/v1/test-positions-reset", [], at: server)
    }

    static func put(_ part: String, page: Int, of total: Int) async throws {
        _ = try await ask("PUT", "/api/v1/reading-positions", [URLQueryItem(name: "folder", value: part)],
                          ["page": page, "total": total, "ts": Int(Date().timeIntervalSince1970 * 1000)])
    }

    /// True once the server has this page (counted from 0).
    static func waits(_ part: String, for page: Int, seconds: Double = 40) async throws -> Bool {
        struct All: Decodable {
            struct One: Decodable { var folder: String?; var page: Int }
            var positions: [One]
        }
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            let all = try JSONDecoder().decode(All.self, from: await ask("GET", "/api/v1/reading-positions", []))
            if all.positions.contains(where: { $0.folder == part && $0.page == page }) { return true }
            try await Task.sleep(for: .milliseconds(300))
        }
        return false
    }
}
