import BookqCore
import XCTest
@testable import Bookq

@MainActor
final class BookFactsStoreTests: XCTestCase {
    private let scopeA = "facts.test|a@example.com"
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var sleeps: [Double] = []
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []
    private var autoSleep = true

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "BookFactsStoreTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        sleeps = []
        sleepWaiters = []
        autoSleep = true
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        StubURLProtocol.reset()
    }

    private func sleep(_ seconds: Double) async {
        sleeps.append(seconds)
        if autoSleep { return }
        await withCheckedContinuation { sleepWaiters.append($0) }
    }

    private func releaseSleeps() {
        let waiters = sleepWaiters
        sleepWaiters = []
        for w in waiters { w.resume() }
    }

    private func worksBody(hiddenOnly: Bool, secret: Bool = false) -> [String: Any] {
        var works: [[String: Any]] = [
            ["id": "w", "title": "W", "folder": "", "roots": ["v"],
             "books": [["path": "v", "label": "1", "kind": "volume", "pages": 3,
                        "cover": "", "v": "1", "added": 0]]],
        ]
        if secret && hiddenOnly {
            works.append(["id": "s", "title": "S", "folder": "", "roots": ["Secret"],
                          "books": [["path": "Secret/1", "label": "1", "kind": "volume",
                                     "pages": 2, "cover": "", "v": "1", "added": 0]]])
        }
        return ["works": works]
    }

    private func factsBody(complete: Bool, width: Int = 400, height: Int = 6000) -> [String: Any] {
        ["path": "v", "complete": complete,
         "parts": [["path": "v", "title": "1", "pages": 1]],
         "pages": [["n": "p00.jpg", "v": "1", "w": width, "h": height]]]
    }

    private func makeStore(scope: String? = nil,
                           showAll: @escaping () -> Bool = { false }) -> BookFactsStore {
        BookFactsStore(apiProvider: { StubURLProtocol.api() },
                       scopeProvider: { scope ?? self.scopeA },
                       showAll: showAll,
                       defaults: defaults,
                       sleep: { [weak self] s in await self?.sleep(s) })
    }

    private func waitUntil(_ timeout: TimeInterval = 5,
                           _ condition: () async -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if await condition() { return }
        XCTFail("condition not met", file: file, line: line)
    }

    func testKeptFactsAnswerWithoutANetwork() async throws {
        let works = worksBody(hiddenOnly: false)
        let facts = factsBody(complete: true)
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(works)
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json(facts)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let store = makeStore()
        let c0 = await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        let clue = try XCTUnwrap(c0)
        XCTAssertEqual(clue.page.width, 400)
        XCTAssertEqual(clue.index, 0)
        store.close()

        StubURLProtocol.failWith = .notConnectedToInternet
        StubURLProtocol.requests = []
        let again = makeStore()
        let c1 = await again.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        let kept = try XCTUnwrap(c1)
        XCTAssertEqual(kept, clue)
        StubURLProtocol.requests = []
        let fromCache = try XCTUnwrap(again.cachedClue(forLeaf: "v", page: "p00.jpg"))
        XCTAssertEqual(fromCache, clue)
        XCTAssertNil(again.cachedClue(forLeaf: "nope", page: "p00.jpg"))
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 0)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testFactsStayWithTheirAccount() async throws {
        let works = worksBody(hiddenOnly: false)
        let facts = factsBody(complete: true)
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(works)
            }
            return StubURLProtocol.json(facts)
        }
        let a = makeStore(scope: scopeA)
        let resA = await a.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(resA)
        a.close()

        StubURLProtocol.failWith = .notConnectedToInternet
        let b = makeStore(scope: "facts.test|b@example.com")
        let resB = await b.cachedClue(forLeaf: "v", page: "p00.jpg")
        XCTAssertNil(resB)
    }

    func testIncompleteFactsAreAskedForUntilComplete() async throws {
        let works = worksBody(hiddenOnly: false)
        let incomplete = factsBody(complete: false)
        let complete = factsBody(complete: true)
        var bookCalls = 0
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(works)
            }
            if req.url?.path == "/api/v1/book" {
                bookCalls += 1
                return StubURLProtocol.json(bookCalls >= 3 ? complete : incomplete)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        // Shown volume: 3 requests, wait=25000 on the 2nd and 3rd only.
        let shown = makeStore()
        let resShown = await shown.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(resShown)
        await shown.waitForPolling()
        let bookReqs = StubURLProtocol.requests.filter { $0.request.url?.path == "/api/v1/book" }
        XCTAssertEqual(bookReqs.count, 3)
        func waitValue(_ r: StubURLProtocol.Rec) -> String? {
            URLComponents(url: r.request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "wait" }?.value
        }
        XCTAssertNil(waitValue(bookReqs[0]))
        XCTAssertEqual(waitValue(bookReqs[1]), "25000")
        XCTAssertEqual(waitValue(bookReqs[2]), "25000")
        XCTAssertTrue(sleeps.isEmpty, "a shown volume keeps asking at once")
        shown.close()

        // Unshown volume: same answers, 2 s between requests, no wait param.
        StubURLProtocol.requests = []
        bookCalls = 0
        sleeps = []
        let other = makeStore(scope: "facts.test|unshown@example.com")
        let resOther = await other.clue(forLeaf: "v", page: "p00.jpg", shown: false)
        XCTAssertNotNil(resOther)
        await other.waitForPolling()
        let unshownReqs = StubURLProtocol.requests.filter { $0.request.url?.path == "/api/v1/book" }
        XCTAssertEqual(unshownReqs.count, 3)
        XCTAssertEqual(sleeps, [2, 2])
        XCTAssertTrue(unshownReqs.allSatisfy { waitValue($0) == nil })
    }

    func testLessIsNeverKeptOverMore() async throws {
        let works = worksBody(hiddenOnly: false)
        let facts = factsBody(complete: true, width: 400, height: 6000)
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(works)
            }
            return StubURLProtocol.json(facts)
        }
        let store = makeStore()
        let r1 = await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(r1)
        let complete = try XCTUnwrap(store.cachedFacts(forVolume: "v"))
        XCTAssertTrue(complete.complete)
        // The same pages arrive with complete=false and no dimensions: the
        // kept complete facts must not be replaced by the lesser answer.
        let lesser = BookFacts(path: "v", complete: false,
                               parts: complete.parts,
                               pages: [PageFacts(name: "p00.jpg", version: "1")])
        store.putBook("v", facts: lesser, etag: nil)
        let kept = try XCTUnwrap(store.cachedFacts(forVolume: "v"))
        XCTAssertTrue(kept.complete)
        XCTAssertEqual(kept.pages[0].width, 400)
        XCTAssertEqual(kept.pages[0].height, 6000)
    }

    func testAMissingBookIsNotAskedForAgain() async throws {
        // 404: ask once, stop; closing and reopening asks once more.
        let worksJSON = worksBody(hiddenOnly: false)
        let factsJSON = factsBody(complete: true)
        var bookStatus = 404
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(worksJSON)
            }
            if req.url?.path == "/api/v1/book" {
                if bookStatus == 404 { return StubURLProtocol.json([:], status: 404) }
                return StubURLProtocol.json(factsJSON)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let store = makeStore()
        let missing = await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNil(missing)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)
        await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1, "404 is not asked again until reopen")
        store.close()
        bookStatus = 200
        StubURLProtocol.requests = []
        let r1 = await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(r1)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)

        // 503: retries at 1 s and 3 s; closing stops them.
        StubURLProtocol.reset()
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(worksJSON)
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json([:], status: 503)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        autoSleep = false
        let retry = makeStore(scope: "facts.test|retry503@example.com")
        let task = Task { await retry.clue(forLeaf: "v", page: "p00.jpg", shown: true) }
        await waitUntil { StubURLProtocol.hits(path: "api/v1/book") == 1 }
        await waitUntil { self.sleeps == [1] }
        releaseSleeps()
        await waitUntil { StubURLProtocol.hits(path: "api/v1/book") == 2 }
        await waitUntil { self.sleeps == [1, 2] }
        releaseSleeps()
        await waitUntil { StubURLProtocol.hits(path: "api/v1/book") == 3 }
        await waitUntil { self.sleeps == [1, 2, 4] }
        retry.close()
        releaseSleeps()
        _ = await task.value
        sleeps = []
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 3, "closed book stopped retrying")

        // /api/v1/works 503 then 200: retried after 1 s, one book request, clue.
        StubURLProtocol.reset()
        autoSleep = true
        var worksCalls = 0
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                worksCalls += 1
                if worksCalls == 1 { return StubURLProtocol.json([:], status: 503) }
                return StubURLProtocol.json(worksJSON)
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json(factsJSON)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        sleeps = []
        let recovered = makeStore(scope: "facts.test|works503@example.com")
        let clue = await recovered.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(clue)
        XCTAssertEqual(sleeps, [1])
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)
    }

    func testAHiddenVolumeIsFoundOnlyWhileAllAreShown() async throws {
        var showAll = false
        let normalWorks = worksBody(hiddenOnly: false, secret: true)
        let hiddenWorks = worksBody(hiddenOnly: true, secret: true)
        var secretFacts = factsBody(complete: true)
        secretFacts["path"] = "Secret/1"
        secretFacts["parts"] = [["path": "Secret/1", "title": "1", "pages": 1]]
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                let hidden = req.url?.query?.contains("hidden=only") == true
                return StubURLProtocol.json(hidden ? hiddenWorks : normalWorks)
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json(secretFacts)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let store = makeStore(showAll: { showAll })
        let hiddenRes = await store.clue(forLeaf: "Secret/1", page: "p00.jpg", shown: true)
        XCTAssertNil(hiddenRes)
        let hiddenHits = StubURLProtocol.requests.filter { req in
            req.request.url?.path == "/api/v1/works"
                && URLComponents(url: req.request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.contains { $0.name == "hidden" && $0.value == "only" } == true
        }.count
        XCTAssertEqual(hiddenHits, 0, "normal mode never asks for hidden works")
        store.close()
        StubURLProtocol.requests = []
        showAll = true
        let secret = await store.clue(forLeaf: "Secret/1", page: "p00.jpg", shown: true)
        XCTAssertNotNil(secret)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)
        let hiddenNow = StubURLProtocol.requests.filter { req in
            req.request.url?.path == "/api/v1/works"
                && URLComponents(url: req.request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.contains { $0.name == "hidden" && $0.value == "only" } == true
        }.count
        XCTAssertEqual(hiddenNow, 1)
    }
}
