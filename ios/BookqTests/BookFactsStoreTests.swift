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
        again.close()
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

    /// A leaf absent from the cached normal listing may be a chapter added
    /// after that listing was saved. The lookup revalidates the listing
    /// with its ETag, then resolves and fetches the enlarged volume.
    func testAMissingLeafRevalidatesTheCachedWorksListing() async throws {
        let initialWorks = worksBody(hiddenOnly: false)
        let parts: [[String: Any]] = [
            ["path": "v", "title": "1", "pages": 1],
            ["path": "v2", "title": "2", "pages": 1],
        ]
        let updatedWorks: [String: Any] = ["works": [[
            "id": "w", "title": "W", "folder": "", "roots": ["v"],
            "books": [[
                "path": "v", "label": "1", "kind": "volume", "pages": 2,
                "cover": "", "v": "1", "added": 0, "parts": parts,
            ]],
        ]]]
        let initialFacts = factsBody(complete: true)
        let updatedFacts: [String: Any] = [
            "path": "v", "complete": true, "parts": parts,
            "pages": [
                ["n": "p00.jpg", "v": "1", "w": 400, "h": 6000],
                ["n": "q00.jpg", "v": "1", "w": 400, "h": 6000],
            ],
        ]
        var added = false
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(added ? updatedWorks : initialWorks,
                                            headers: ["ETag": added ? "\"w2\"" : "\"w1\""])
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json(added ? updatedFacts : initialFacts,
                                            headers: ["ETag": added ? "\"f2\"" : "\"f1\""])
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let store = makeStore()
        let first = await store.clue(forLeaf: "v", page: "p00.jpg", shown: true)
        XCTAssertNotNil(first)
        store.close()

        added = true
        StubURLProtocol.requests = []
        let foundAnswer = await store.clue(forLeaf: "v2", page: "q00.jpg",
                                           shown: true)
        let found = try XCTUnwrap(foundAnswer)
        XCTAssertEqual(found.volumePath, "v")
        XCTAssertEqual(found.partPath, "v2")
        XCTAssertEqual(found.index, 1)
        let worksRequest = try XCTUnwrap(StubURLProtocol.last(path: "api/v1/works"))
        XCTAssertEqual(worksRequest.request.value(forHTTPHeaderField: "If-None-Match"), "\"w1\"")
        let bookRequest = try XCTUnwrap(StubURLProtocol.last(path: "api/v1/book"))
        XCTAssertEqual(bookRequest.request.value(forHTTPHeaderField: "If-None-Match"), "\"f1\"")
        store.close()
    }

    /// Complete facts are applied from cache first, but an online open
    /// still revalidates them with the saved ETag. A 304 keeps them; a 200
    /// for replaced image bytes replaces their dimensions and cuts.
    func testCompleteFactsAreRevalidatedAndReplacedOnline() async throws {
        var mode = "initial"
        let works = worksBody(hiddenOnly: false)
        let initialFacts = factsBody(complete: true, width: 400, height: 6000)
        let replacedFacts = factsBody(complete: true, width: 400, height: 4000)
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(works, headers: ["ETag": "\"w1\""])
            }
            if req.url?.path == "/api/v1/book" {
                switch mode {
                case "initial":
                    return StubURLProtocol.json(initialFacts,
                                                headers: ["ETag": "\"f1\""])
                case "same":
                    return StubURLProtocol.json([:], status: 304,
                                                headers: ["ETag": "\"f1\""])
                default:
                    return StubURLProtocol.json(replacedFacts,
                                                headers: ["ETag": "\"f2\""])
                }
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let store = makeStore()
        var changes = 0
        store.onFactsChanged = { _ in changes += 1 }
        let firstAnswer = await store.clue(forLeaf: "v", page: "p00.jpg",
                                           shown: true)
        let first = try XCTUnwrap(firstAnswer)
        XCTAssertEqual(first.page.height, 6000)
        store.close()
        changes = 0

        mode = "same"
        StubURLProtocol.requests = []
        let unchangedAnswer = await store.clue(forLeaf: "v", page: "p00.jpg",
                                               shown: true)
        let unchanged = try XCTUnwrap(unchangedAnswer)
        XCTAssertEqual(unchanged.page.height, 6000)
        XCTAssertEqual(changes, 0, "a 304 is not a facts change")
        let revalidation = try XCTUnwrap(StubURLProtocol.last(path: "api/v1/book"))
        XCTAssertEqual(revalidation.request.value(forHTTPHeaderField: "If-None-Match"), "\"f1\"")
        store.close()

        mode = "replaced"
        StubURLProtocol.requests = []
        let replacedAnswer = await store.clue(forLeaf: "v", page: "p00.jpg",
                                              shown: true)
        let replaced = try XCTUnwrap(replacedAnswer)
        XCTAssertEqual(replaced.page.height, 4000)
        XCTAssertEqual(changes, 1, "the replacement was not published")
        let replacement = try XCTUnwrap(StubURLProtocol.last(path: "api/v1/book"))
        XCTAssertEqual(replacement.request.value(forHTTPHeaderField: "If-None-Match"), "\"f1\"")
        store.close()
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
        store.close()

        // Offline, revalidating the normal list must not throw away the
        // hidden-list resolution already on the device. The cached complete
        // facts answer after their one freshness check fails.
        StubURLProtocol.failWith = .notConnectedToInternet
        StubURLProtocol.requests = []
        let offlineSecret = await store.clue(forLeaf: "Secret/1", page: "p00.jpg",
                                             shown: true)
        XCTAssertNotNil(offlineSecret)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 1)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)
        StubURLProtocol.failWith = nil
        store.close()
    }
}
